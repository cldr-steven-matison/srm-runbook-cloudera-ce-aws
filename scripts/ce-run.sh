#!/usr/bin/env bash
# The one way to launch the playbooks. Checks the license, the config, the navigator, Docker, AWS and
# that no run is in progress, then starts ansible-navigator detached in tmux, so the run outlives the
# terminal or agent that started it.
#   bash scripts/ce-run.sh --check                          # the checks only, read-only
#   bash scripts/ce-run.sh                                  # infrastructure services cms ozone-nifi-cluster
#   bash scripts/ce-run.sh cms ozone-nifi-cluster           # resume: the failed playbook and every one after it
#   bash scripts/ce-run.sh pause | resume                   # stop or start the instances
set -euo pipefail
. "$(dirname "$0")/env.sh"
cd "$CE_REPO"
check=0; [ "${1:-}" = "--check" ] && { check=1; shift; }
books=("$@"); [ ${#books[@]} -eq 0 ] && books=(infrastructure services cms ozone-nifi-cluster)
fail() { echo "PREFLIGHT FAILED: $*" >&2; exit 1; }
[ -f "$CDP_LICENSE_FILE" ] && head -1 "$CDP_LICENSE_FILE" | grep -q 'BEGIN PGP SIGNED MESSAGE' || fail "$CDP_LICENSE_FILE missing or not the PGP-signed Cloudera license; never create another"
[ -f "$CFG" ] || fail "no $CE_REPO/$CFG: README, One-time setup"
grep -qE '^[a-z_]+: *"CHANGEME"' "$CFG" && fail "$CFG still has CHANGEME values"
grep -qE '^common_password: *"[[:alnum:]]{8,}"' "$CFG" || fail "common_password must be 8+ letters and digits only"
grep -q '^cloudera_manager_repo_username:' "$CFG" && grep -q '^cloudera_manager_repo_password:' "$CFG" || fail "$CFG lacks the repo credentials: python3 $HERE/license-creds.py, and put its two lines in $CFG"
# archive.cloudera.com refuses an expired license with a 403, which the hosts hit at the cms playbook.
lic_end=$(python3 -c 'import json,sys; t=open(sys.argv[1]).read(); j=json.loads(t[t.index("{"):t.index("}")+1]); print(min(j.get("expirationDate","9999-12-31"), j.get("deactivationDate","9999-12-31")))' "$CDP_LICENSE_FILE") || fail "cannot read the license JSON in $CDP_LICENSE_FILE"
[[ "$(date -u +%F)" > "$lic_end" ]] && fail "the license expired on $lic_end: put the renewed license in $CDP_LICENSE_FILE, then replace the two cloudera_manager_repo_* lines in $CFG with the output of python3 $HERE/license-creds.py"
# group_vars/all.yml sets cloudera_manager_release to "{{ cloudera_manager_version }}", so read the version.
ver() { sed -n "s/^$1: *\"\{0,1\}\([0-9][0-9.]*\).*/\1/p" "$2" 2>/dev/null | head -1; }
rel=$(ver cloudera_manager_release "$CFG"); [ -n "$rel" ] || rel=$(ver cloudera_manager_version "$CFG")
[ -n "$rel" ] || rel=$(ver cloudera_manager_release group_vars/all.yml); [ -n "$rel" ] || rel=$(ver cloudera_manager_version group_vars/all.yml)
[ -n "$rel" ] || fail "cannot read cloudera_manager_version from $CFG or group_vars/all.yml"
repo="https://archive.cloudera.com/p/cm7/$rel/redhat9/yum/repodata/repomd.xml"
ru=$(sed -n 's/^cloudera_manager_repo_username: *"\(.*\)"/\1/p' "$CFG"); rp=$(sed -n 's/^cloudera_manager_repo_password: *"\(.*\)"/\1/p' "$CFG")
# The credentials go to curl on stdin, never on the command line. -L: the archive redirects a release
# (7.13.2) to its newest build path, and dnf on the hosts follows the same redirect.
code=$(printf 'user = "%s:%s"\n' "$ru" "$rp" | curl -s -L -K - -o /dev/null -w '%{http_code}' --max-time 30 "$repo")
[ "$code" = 200 ] || fail "the Cloudera Manager repo answered $code, not 200: $repo (403: the license or the repo credentials in $CFG are not accepted; 401: no credentials)"
[ -f playbooks/ozone-nifi-cluster.yml ] && [ -f patches/RedHat-pre.yml ] && [ -f patches/jdk_facts.py ] || fail "$CE_REPO is not the fork's main: it lacks playbooks/ozone-nifi-cluster.yml or patches/: git -C $CE_REPO switch main"
[ -f "$ANSIBLE_NAVIGATOR_CONFIG" ] || fail "no navigator settings at $ANSIBLE_NAVIGATOR_CONFIG"
# A clone behind GitHub runs old code and an old card, so both must match their branch on GitHub.
git -C "$CE_REPO" fetch -q origin 2>/dev/null || fail "git fetch failed in $CE_REPO"
[ -z "$(git -C "$CE_REPO" status --porcelain --untracked-files=no)" ] || fail "$CE_REPO has uncommitted changes"
[ "$(git -C "$CE_REPO" rev-parse HEAD)" = "$(git -C "$CE_REPO" rev-parse origin/main)" ] || fail "$CE_REPO does not match origin/main: git -C $CE_REPO pull --ff-only"
RB="$(cd "$HERE/.." && pwd)"; rbnote=
if up=$(git -C "$RB" rev-parse --abbrev-ref '@{u}' 2>/dev/null); then
  git -C "$RB" fetch -q origin 2>/dev/null || fail "git fetch failed in $RB"
  [ -z "$(git -C "$RB" status --porcelain --untracked-files=no)" ] || fail "$RB has uncommitted changes"
  [ "$(git -C "$RB" rev-parse HEAD)" = "$(git -C "$RB" rev-parse '@{u}')" ] || fail "$RB does not match $up: git -C $RB pull --ff-only"
else rbnote=" (note: $RB has no upstream yet, so its match with GitHub was not checked)"; fi
for b in "${books[@]}"; do [ -f "playbooks/$b.yml" ] || fail "playbooks/$b.yml not found"; done
# services installs PostgreSQL 14 from PGDG. When PGDG lists its newest server RPM but answers 404 for
# it, the run stops about 70 minutes in. Fetching the first KB here finds that at minute zero.
pg=; case " ${books[*]} " in *" services "*)
  pgdg=https://download.postgresql.org/pub/repos/yum/14/redhat/rhel-9-x86_64
  pm=$(curl -s --max-time 30 "$pgdg/repodata/repomd.xml" | grep -o 'repodata/[^"]*-primary\.xml\.gz' || true)
  [ -n "$pm" ] || fail "cannot read the PGDG repo metadata: $pgdg/repodata/repomd.xml"
  rpm=$(curl -s --max-time 60 "$pgdg/$pm" | gunzip | grep -o 'postgresql14-server-[^"]*\.x86_64\.rpm' | sort -V | tail -1 || true)
  [ -n "$rpm" ] || fail "no postgresql14-server in the PGDG metadata: $pgdg/$pm"
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 60 -r 0-1023 "$pgdg/$rpm")
  [[ $code = 20[06] ]] || fail "PGDG answered $code for $rpm, so the services playbook cannot install PostgreSQL: wait until it answers 200, then retry (README, When it stops)"
  pg=", PGDG 200" ;;
esac
[ -x "$VENV/bin/ansible-navigator" ] || fail "no $VENV: README, One-time setup"
docker info >/dev/null 2>&1 || fail "Docker is not running: start Docker Desktop"
tmux has-session -t "$SESSION" 2>/dev/null && fail "tmux session $SESSION exists: a run is in progress (scripts/ce-status.sh); one run at a time"
pgrep -f 'ansible-navigator run playbooks/[a-z]' >/dev/null && fail "a run is already in progress: $(pgrep -lf 'ansible-navigator run' | head -1 | cut -c1-120)"
[ -n "$(docker ps -q --filter name=ansible_runner_)" ] && fail "a runner container is still up: $(docker ps --format '{{.Names}}' --filter name=ansible_runner_)"
aws sts get-caller-identity --profile "$PROFILE" --output text --query Arn >/dev/null 2>&1 || fail "AWS creds: run  aws sso login --profile $PROFILE  then retry"
if [ $check -eq 1 ]; then echo "preflight ok: license (to $lic_end), CM repo 200$pg, clones match GitHub, config, navigator, creds, no run in progress; playbooks: ${books[*]}$rbnote"; exit 0; fi
args=(); for b in "${books[@]}"; do args+=("playbooks/$b.yml"); done
mkdir -p runs
LOG="runs/$(date -u +%Y%m%dT%H%M)-${books[0]}.log"
# The tmux server keeps the environment it started with, so the run's needs go in by env. The execution
# environment reads AWS env vars, not --profile; stale ones are dropped so the export reads the SSO session.
tmux new-session -d -s "$SESSION" env CE_REPO="$CE_REPO" CDP_LICENSE_FILE="$CDP_LICENSE_FILE" ANSIBLE_NAVIGATOR_CONFIG="$ANSIBLE_NAVIGATOR_CONFIG" PATH="$VENV/bin:$PATH" \
  LOG="$LOG" CFG="$CFG" PROFILE="$PROFILE" BOOKS="${args[*]}" bash -c '
  cd "$CE_REPO" || exit 1
  eval "$(env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN aws configure export-credentials --format env --profile "$PROFILE")"
  C=; command -v caffeinate >/dev/null && C="caffeinate -dims"
  $C ansible-navigator run $BOOKS -e @"$CFG" -m stdout > "$LOG" 2>&1; rc=$?
  A=$(ls -td runs/artifacts/*/ 2>/dev/null | head -1)
  echo "RUN END $(date -u "+%Y-%m-%d %H:%M:%S") UTC: navigator rc=$rc, ${A:-no artifact} status=$(cat "${A}status" 2>/dev/null)" >> "$LOG"'
echo "launched: ansible-navigator run ${args[*]} -e @$CFG  (tmux session $SESSION)"
echo "log:      $CE_REPO/$LOG   (buffered until the run ends; the live view is scripts/ce-status.sh)"
echo "wait:     bash scripts/ce-wait.sh"
