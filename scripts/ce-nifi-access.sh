#!/usr/bin/env bash
# After the deploy: let the FreeIPA admin user use the NiFi and NiFi Registry UIs, and prove it.
#   1. Knox service config knoxsso_redirect_whitelist_regex: the template ships it locked to
#      *pvc.cloudera-labs.com, so every browser login through KnoxSSO answers 400. It is widened to the
#      cluster's own domains, and Knox is restarted (about 45 seconds; CM itself stays up).
#   2. Ranger: the NiFi and NiFi Registry policies name user and group nifi only. admin is added to every
#      policy of both services, plus four NiFi process-group policies (READ and WRITE).
#   3. Check: NiFi current-user and NiFi Registry access answer 200 for admin through Knox.
# Idempotent: a value already set and a grant already made are left alone, and Knox restarts only when
# its config changed or is stale. The common_password is read from the config and never printed.
#   bash scripts/ce-nifi-access.sh
set -uo pipefail
. "$(dirname "$0")/env.sh"
cd "$CE_REPO" || exit 1
fail() { echo "NIFI ACCESS FAILED: $*" >&2; exit 1; }
[ -f "$CFG" ] || fail "no $CE_REPO/$CFG"
PW=$(sed -n 's/^common_password: *"\(.*\)"/\1/p' "$CFG"); [ -n "$PW" ] || fail "no common_password in $CFG"
gw=$(jq -r '.outputs.gateways.value[0].public_ip // empty' tf_cluster_aws/terraform.tfstate 2>/dev/null)
[ -n "$gw" ] || fail "no gateway in terraform state: the infrastructure is not up"
SSHCFG="$CE_REPO/$PREFIX-ssh.config"; [ -f "$SSHCFG" ] || fail "no $SSHCFG"
CM="https://cm.$gw.nip.io"
KNOX="https://knox.$gw.nip.io/gateway/cdp-proxy-api"
CLUSTER=ozone-base-cluster
RE='^https?:\/\/(.*pvc\.cloudera-labs\.com|.*\.cldr\.internal|.*\.nip\.io)(?::[0-9]+)?(?:\/.*)?$'
# The credentials go to curl on stdin, never on the command line.
api() { printf 'user = "admin:%s"\n' "$PW" | curl -ks -K - --max-time 60 "$@"; }
V=$(api -f "$CM/api/version") || fail "CM $CM does not answer: is your public IP still in the prefix list? (README, When it stops)"
S="$CM/api/$V/clusters/$CLUSTER/services/knox"

echo "== 1. Knox: knoxsso_redirect_whitelist_regex"
cur=$(api "$S/config?view=full" | jq -r '.items[]? | select(.name == "knoxsso_redirect_whitelist_regex") | .value // empty')
stale=$(api "$S" | jq -r '.configStalenessStatus // "UNKNOWN"')
restart=0
if [ "$cur" = "$RE" ]; then echo "already set (config $stale)"; else
  body=$(jq -n --arg v "$RE" '{items:[{name:"knoxsso_redirect_whitelist_regex",value:$v}]}')
  api -X PUT -H 'Content-Type: application/json' -d "$body" "$S/config" | jq -e '.items[]? | select(.name == "knoxsso_redirect_whitelist_regex")' >/dev/null || fail "the PUT to $S/config was not accepted"
  echo "set"; restart=1
fi
[ "$stale" != FRESH ] && restart=1
if [ $restart = 1 ]; then
  id=$(api -X POST "$S/commands/restart" | jq -r '.id // empty'); [ -n "$id" ] || fail "Knox restart was not accepted"
  for _ in $(seq 40); do
    sleep 10
    st=$(api "$CM/api/$V/commands/$id" | jq -r 'if .active then "active" elif .success then "ok" else "failed" end')
    [ "$st" = active ] || break
  done
  [ "$st" = ok ] || fail "Knox restart ended $st: see CM, Commands"
  echo "Knox restarted"
else echo "no restart needed"; fi

echo "== 2. Ranger: admin on the NiFi and NiFi Registry policies"
# The password and the host go in on stdin, ahead of the script, so neither shows in a process list.
{ printf '%s\n%s\n' "$PW" "$PREFIX-sdx-01.cldr.internal"; cat <<'PY'
import json, os, urllib.request, ssl, base64
R = 'https://' + os.environ['RHOST'] + ':6182/service/public/v2/api'
ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
auth = 'Basic ' + base64.b64encode(('admin:' + os.environ['PW']).encode()).decode()
def call(method, path, body=None):
    req = urllib.request.Request(R + path, data=json.dumps(body).encode() if body is not None else None, method=method,
        headers={'Authorization': auth, 'Content-Type': 'application/json', 'Accept': 'application/json'})
    with urllib.request.urlopen(req, context=ctx) as r: return json.loads(r.read() or b'null')
for svc in ('ozone_base_cluster_nifi', 'ozone_base_cluster_nifiregistry'):
    for p in call('GET', '/service/%s/policy' % svc):
        changed = False
        for item in p['policyItems']:
            if 'admin' not in item.get('users', []): item.setdefault('users', []).append('admin'); changed = True
        if changed: call('PUT', '/policy/%d' % p['id'], p)
        print(svc, p['name'], '-> admin granted', sorted({a['type'] for i in p['policyItems'] for a in i['accesses']}), '(updated)' if changed else '(already)')
existing = {p['name'] for p in call('GET', '/service/ozone_base_cluster_nifi/policy')}
for name, res in (('admin process groups', '/process-groups/*'), ('admin data', '/data/process-groups/*'),
                  ('admin provenance data', '/provenance-data/process-groups/*'), ('admin operation', '/operation/process-groups/*')):
    if name in existing: print(name, res, '-> exists'); continue
    call('POST', '/policy', {'service': 'ozone_base_cluster_nifi', 'name': name, 'isEnabled': True,
        'resources': {'nifi-resource': {'values': [res], 'isExcludes': False, 'isRecursive': False}},
        'policyItems': [{'users': ['admin'], 'accesses': [{'type': 'READ', 'isAllowed': True}, {'type': 'WRITE', 'isAllowed': True}], 'delegateAdmin': False}]})
    print(name, res, '-> created')
PY
} | ssh -F "$SSHCFG" -o LogLevel=ERROR -o BatchMode=yes jump 'IFS= read -r PW; IFS= read -r RHOST; export PW RHOST; python3 -c "$(cat)"' || fail "the Ranger grant failed: is the cluster up and Ranger answering on $PREFIX-sdx-01:6182?"

echo "== 3. Check through Knox (the Ranger plugins re-poll every 30 seconds)"
ok=0
for _ in $(seq 24); do
  n=$(api -o /dev/null -w '%{http_code}' "$KNOX/nifi-app/nifi-api/flow/current-user")
  r=$(api -o /dev/null -w '%{http_code}' "$KNOX/nifi-registry-app/nifi-registry-api/access")
  [ "$n" = 200 ] && [ "$r" = 200 ] && { ok=1; break; }
  sleep 15
done
echo "NiFi current-user $n, NiFi Registry access $r"
[ $ok = 1 ] || fail "admin does not get 200 from NiFi and NiFi Registry through Knox after 6 minutes: README, When it stops"
echo "nifi access ok: NiFi current-user 200, NiFi Registry access 200, the Knox SSO whitelist covers *.nip.io and *.cldr.internal"
