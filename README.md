# Cloudera Base CE on AWS from a Mac: Ozone with NiFi and NiFi Registry

I want a Cloudera Base cluster I can stand up from my laptop, demo with NiFi already in it and tear down
the same day. [`cloudera-labs/cloudera-ce-aws`](https://github.com/cloudera-labs/cloudera-ce-aws) does
the work with one config file and one `ansible-navigator run` of four playbooks. This repo is everything
around that command: a config template, a launcher with a preflight, a status view, the one post-deploy
step that makes the NiFi UI usable, and a teardown that checks nothing is left billing. It also has a
step card, so Claude Code, or a local model running under Claude Code, can drive the run while you
approve each launch.

It is the sibling of [`srm-runbook-cloudera-ce-ecs-aws`](https://github.com/cldr-steven-matison/srm-runbook-cloudera-ce-ecs-aws),
which builds the same Base cluster plus ECS and an AI Workbench. This one stops at Base and adds NiFi.

## Built on

The playbooks run from a fork, [`cldr-steven-matison/cloudera-ce-aws`](https://github.com/cldr-steven-matison/cloudera-ce-aws),
`main` at commit `2d4f617`. It is a fork of the upstream
[`cloudera-labs/cloudera-ce-aws`](https://github.com/cloudera-labs/cloudera-ce-aws) with these additions:

- `playbooks/ozone-nifi-cluster.yml`, a copy of `ozone-cluster.yml` with NiFi and NiFi Registry grafted
  in. Each difference carries a `# NIFI GRAFT` marker. The cluster keeps the name `ozone-base-cluster`.
- `patches/jdk_facts.py` and `patches/RedHat-pre.yml`, mounted over two files in the execution
  environment. The first accepts the four-part OpenJDK version the AMI ships. The second replaces the
  Caddy role's COPR install, which RHEL 9 hosts without a Red Hat subscription cannot reach.
- r5a instance types in `tf_cluster_aws/hosts_base.tf`. The stock `t3a.xlarge` workers carry about 19 GB
  of default JVM heap once NiFi is on them and wedge within a couple of hours.
- `ansible.cfg`, which turns off SSH host key checking and turns on pipelining.

The execution environment is `ghcr.io/cloudera-labs/cloudera-ce-aws:1.0.0`, pinned in
[`ansible-navigator.yml`](ansible-navigator.yml) by its manifest-list digest, so it runs natively on
Apple silicon and on Intel. That file is the fork's own with the license path and the clone path taken
from the environment, so nothing in it is specific to one machine.

This runbook has not yet had a full run of its own. The playbooks, the patches and the fixes it wraps have run
end to end; the scripts, the card and the post-deploy step in this repo are the new part.

## What it builds and what it costs

11 EC2 instances in `us-east-2`. The instance types are hardcoded in `tf_cluster_aws/hosts_*.tf`.

| Group | Type | Count |
|---|---|---|
| gateway (Caddy, SSH jump host) | t3a.medium | 1 |
| services (FreeIPA, PostgreSQL) | t3a.large | 1 |
| manager (Cloudera Manager) | r5a.xlarge | 1 |
| SDX (Ranger, Knox, Atlas, Hive Metastore) | r5a.xlarge | 1 |
| Base masters | r5a.xlarge | 3 |
| Base workers | r5a.2xlarge | 4 |

That is 56 vCPU, about 3 TB of EBS, a NAT gateway and the gateway's Elastic IP: roughly $3.5 an hour.
Paused, the EBS, the NAT gateway and the Elastic IP keep billing. Expect about 3 hours 15 minutes of
playbooks and a few minutes for the post-deploy step and the teardown.

The cluster is Cloudera Manager 7.13.2 on Runtime 7.3.2 with Cloudera Flow Management 4.10 (NiFi 2.3).
The services are Ozone, HDFS, ZooKeeper, Kafka, YARN, Tez, Hive and Hive on Tez (the Iceberg tables
live there), HBase, Solr, Atlas, Ranger, Knox, NiFi and NiFi Registry. Schema Registry and Streams
Messaging Manager are not installed; only their database prerequisite runs.

## What you need

| Item | Value |
|---|---|
| Accounts | an AWS account you can deploy into, and a Cloudera license |
| Tools | `aws` CLI v2, `jq`, `tmux`, `curl`, `perl`, `git`, `python3`, `uv`, `ssh`, Docker Desktop |
| Fork clone | `~/Documents/GitHub/cloudera-ce-aws`, branch `main`, at `2d4f617` or later |
| This repo | `~/Documents/GitHub/srm-runbook-cloudera-ce-aws` |
| Navigator | `~/.venvs/cdp-navigator`, Python 3.12, `ansible-navigator` |
| License | `~/license.txt`, the PGP-signed Cloudera license |
| AWS | an SSO profile, `cldr-se` here. The launcher exports its role credentials into the execution environment, which does not read `--profile` |

Every path and name above is set in one file, [`scripts/env.sh`](scripts/env.sh). Change them there to
match your machine and AWS profile. `CE_REPO` can also be set in the environment for one command.

## One-time setup

```bash
git clone https://github.com/cldr-steven-matison/cloudera-ce-aws.git ~/Documents/GitHub/cloudera-ce-aws
git clone https://github.com/cldr-steven-matison/srm-runbook-cloudera-ce-aws.git ~/Documents/GitHub/srm-runbook-cloudera-ce-aws
uv python install 3.12
uv venv ~/.venvs/cdp-navigator --python 3.12
uv pip install --python ~/.venvs/cdp-navigator/bin/python ansible-navigator
docker pull ghcr.io/cloudera-labs/cloudera-ce-aws@sha256:ddd6b4d66d1be37468d68c44f58af507907a1838a8820b68c2bc6b0bad64417d
cd ~/Documents/GitHub/cloudera-ce-aws
cp ~/Documents/GitHub/srm-runbook-cloudera-ce-aws/config.example.yml config-srm-ce.yml
chmod 600 config-srm-ce.yml
echo config-srm-ce.yml >> .git/info/exclude
sed -i '' '/^cloudera_manager_repo_/d' config-srm-ce.yml
python3 ~/Documents/GitHub/srm-runbook-cloudera-ce-aws/scripts/license-creds.py >> config-srm-ce.yml
```

The `sed` line is for macOS; on Linux drop the `''`. Then fill the two `CHANGEME` values in
`config-srm-ce.yml` by hand. `common_password` is letters and digits only, because Cloudera Manager,
FreeIPA and PostgreSQL receive it inside basic-auth URLs. The two lines `license-creds.py` appends are
the archive.cloudera.com repo credentials; with them set, `cms.yml` never derives them per host, which
is where a one-host license lookup failure comes from (below).

## Run it

Before the first command, start Docker Desktop, put the Mac on AC power with the lid open, and keep the
VPN **in one state for the whole run**, connected or not. The security group admits one `/32`, your public
IP at apply time. Switching the VPN, or a VPN reconnect that lands on a new egress, changes that IP and
locks you out.

```bash
cd ~/Documents/GitHub/srm-runbook-cloudera-ce-aws
aws sso login --profile cldr-se
bash scripts/ce-run.sh --check      # preflight ok, or PREFLIGHT FAILED: <what> and the fix
bash scripts/ce-run.sh              # the four playbooks; about $3.5/h from here
bash scripts/ce-wait.sh             # waits up to 9 minutes, then prints the status
```

`ce-run.sh` returns at once. The run lives in tmux session `srmce` and survives the terminal that
started it. Repeat `ce-wait.sh` (or `ce-status.sh`, which does not wait) until the log line reads:

```text
RUN END <UTC time>: navigator rc=0, runs/artifacts/<id>/ status=successful
```

The preflight checks the license and its expiry, the config values, that archive.cloudera.com answers
200 for the Cloudera Manager repo with your credentials, that PGDG serves the PostgreSQL 14 server
RPM, that the fork clone matches `origin/main` and this repo matches its upstream, that the patches and
the cluster playbook exist, Docker, AWS and that no run is in progress.

The status shows the newest artifact's last play, task and fatal line, any failed or unreachable host,
the cluster and its services, any parcel in flight, and how many NiFi nodes are connected.

A resume is the failed playbook and every one after it, for example
`bash scripts/ce-run.sh cms ozone-nifi-cluster`. The playbooks are idempotent. Every resume goes
through `ce-run.sh`, because it passes `-e @config-srm-ce.yml`; a playbook started without it stops at
`'common_password' is undefined`.

## NiFi access

Right after the deploy `admin` cannot use NiFi. Two defaults in the template block it, and
`ce-nifi-access.sh` fixes both:

```bash
bash scripts/ce-nifi-access.sh
```

- The NiFi and NiFi Registry Ranger policies name the user and group `nifi` only, so `admin` gets
  `403 Unable to view the user interface`. The script adds `admin` to every policy of
  `ozone_base_cluster_nifi` and `ozone_base_cluster_nifiregistry`, plus four NiFi process-group
  policies (READ and WRITE). It reaches Ranger through the SSH jump, since Ranger is only inside the VPC.
- The KnoxSSO redirect whitelist ships locked to `pvc.cloudera-labs.com`, so every browser login through
  Knox answers `400 Bad Request`. The script sets `knoxsso_redirect_whitelist_regex` on the Knox service
  to also match `*.cldr.internal` and `*.nip.io`, then restarts Knox. The restart takes about 45 seconds
  and only blips the Knox-fronted UIs.

It ends by asking Knox for the NiFi `current-user` and the NiFi Registry `access` endpoints as `admin`
and waits up to six minutes, because the Ranger plugins re-poll every 30 seconds. It prints
`nifi access ok` on two 200s. Run it again any time: a value already set and a grant already made are
left alone, and Knox restarts only when its config changed.

## Done

- `RUN END ... status=successful` for the four playbooks.
- `nifi access ok` from `ce-nifi-access.sh`.
- `ce-status.sh` shows `cluster ozone-base-cluster: GOOD_HEALTH` and `NiFi nodes connected: 4 of 4`.
  The cluster reads `BAD` or `CONCERNING` for a few minutes after First Run while the canaries settle.
- After the teardown, `ce-teardown-and-prove.sh --prove` prints all zeros.

## When it stops

| Log line | Check | Fix |
|---|---|---|
| `PREFLIGHT FAILED: <what>` | the line | the fix it names |
| `PREFLIGHT FAILED: the license expired on <date>` | `expirationDate` in `~/license.txt` | put the renewed license in `~/license.txt`, then replace the two `cloudera_manager_repo_*` lines in `config-srm-ce.yml` with the `license-creds.py` output |
| `Failed to download metadata for repo 'cloudera-manager'` | `ce-run.sh --check`, which tests the repo for a 200 | a 403 means archive.cloudera.com refuses the license: renew it as in the row above, then resume from `cms` |
| `Failed to download packages: postgresql14-server-…` on `srmce-services-01` | `ce-run.sh --check`, which fetches that RPM from download.postgresql.org | PGDG is not serving the file: tear down, or wait, and resume `ce-run.sh services cms ozone-nifi-cluster` once the check passes |
| `AWS credentials are expired or not configured!` | `aws sts get-caller-identity --profile cldr-se` | `aws sso login --profile cldr-se`, then the same `ce-run.sh` command. Only `infrastructure` needs them, so a resume from `services` does not |
| `'common_password' is undefined` | the command in the log | the playbook ran without `ce-run.sh`; launch it through the script |
| SSH or `wait_for_connection` timeouts, or CM stops answering | `curl -4 -s ifconfig.me` against the prefix list | your public IP changed: add the new `/32` (below), then resume from the failed playbook |
| `Unable to parse license JSON. Expecting value: line 1 column 1` on one host | `grep -c ^cloudera_manager_repo config-srm-ce.yml` is 2 | the per-host license lookup returned nothing once, with the right file mounted. Append the `license-creds.py` output so the lookup never runs, then resume from `cms`. Do not touch the license file |
| `Group hadoop does not exist` on one host, or `Could not find NameNode for service hdfs` | the host is missing from `GET /api/v58/hosts` | the host missed the agent install before AutoTLS, so CM refuses its agent: add it with CM's `hostInstall` (below), then resume from `ozone-nifi-cluster` |
| a parcel at `DISTRIBUTING n/N` with no active command | `ce-status.sh` | wait. The CDH parcel can sit about 50 minutes and then go straight to `ACTIVATED`, and the CFM parcel about 10. Do not kill the run, and do not retrigger it before an hour |
| cluster `BAD` or `CONCERNING` during First Run | `ce-status.sh` again in 10 minutes | normal while First Run restarts the cluster |
| a worker stops answering, or a DataNode runs out of memory | the PLAY RECAP `unreachable=` hosts | reboot that EC2 instance, then resume |
| `403 Unable to view the user interface` from NiFi | `ce-nifi-access.sh` | run it; the Ranger grant is missing |
| `400 Bad Request` on the Knox websso login | `ce-nifi-access.sh` | run it; the whitelist is missing |
| `LEFTOVERS` after the teardown | the ids it lists | release or delete them by id |

To add a new public IP to the ingress prefix list:

```bash
aws ec2 describe-managed-prefix-lists --filters Name=prefix-list-name,Values=srmce-pvc-base-ingress --query 'PrefixLists[0].[PrefixListId,Version,MaxEntries]' --output text --profile cldr-se --region us-east-2
aws ec2 modify-managed-prefix-list --prefix-list-id <pl-id> --max-entries <MaxEntries+1> --profile cldr-se --region us-east-2
# describe again for the current Version, then:
aws ec2 modify-managed-prefix-list --prefix-list-id <pl-id> --current-version <Version> --add-entries Cidr=<new ip>/32 --profile cldr-se --region us-east-2
```

To add a host that missed the agent install, run `hostInstall` from Cloudera Manager. It SSHes from CM,
validates the agent, generates the host certificates, turns TLS on and registers the host in about a
minute and a half. Never make the missing groups by hand.

```bash
cd ~/Documents/GitHub/cloudera-ce-aws
PW=$(sed -n 's/^common_password: *"\(.*\)"/\1/p' config-srm-ce.yml)
RU=$(sed -n 's/^cloudera_manager_repo_username: *"\(.*\)"/\1/p' config-srm-ce.yml)
RP=$(sed -n 's/^cloudera_manager_repo_password: *"\(.*\)"/\1/p' config-srm-ce.yml)
GW=$(jq -r '.outputs.gateways.value[0].public_ip' tf_cluster_aws/terraform.tfstate)
B=$(mktemp)
jq -n --rawfile key srmce-ssh-key.pem --arg repo "https://$RU:$RP@archive.cloudera.com/p/cm7/7.13.2/redhat9/yum" --arg h "<host fqdn>" \
  '{hostNames:[$h], sshPort:22, userName:"ec2-user", privateKey:$key, cmRepoUrl:$repo, javaInstallStrategy:"NONE", unlimitedJCE:false}' > "$B"
printf 'user = "admin:%s"\n' "$PW" | curl -ks -K - -X POST -H 'Content-Type: application/json' "https://cm.$GW.nip.io/api/v58/cm/commands/hostInstall" -d @"$B"
rm -f "$B"
```

## Pause and teardown

```bash
bash scripts/ce-run.sh pause                        # stop the 11 instances, keep the EBS
bash scripts/ce-run.sh resume                       # start them again
bash scripts/ce-teardown-and-prove.sh               # the teardown, detached in tmux
bash scripts/ce-wait.sh                             # until the TEARDOWN END line
bash scripts/ce-teardown-and-prove.sh --prove       # read-only, any time
```

`pause` and `resume` run the fork's `pause.yml` and `resume.yml`. I have not run them through this repo.

The teardown runs `infrastructure-teardown.yml`, then counts what is left for `deployment=srmce`:

```text
TEARDOWN END <UTC time>: navigator rc=0, EC2=0 EBS=0 VPC=0 EIP(tagged)=0 EIP(named)=0 clean
```

`VPC=0` covers the NAT gateway, since a VPC cannot be deleted while one exists. `EIP(named)` catches an
address named `srmce-…` that lost its tag, which a hand-terminated gateway leaves behind. A failed AWS
call reads `ERR`, which is not clean. On `clean` the script also deletes the URL summary and the Caddy
root cert the run generated for the old gateway. The `runs/` logs stay.

## Reaching it

Only the gateway has a public address. Everything else is private, and the gateway answers only from
the `/32` in the prefix list.

| What | URL | Login |
|---|---|---|
| Cloudera Manager | `https://cm.<gateway ip>.nip.io` | `admin` / `common_password` |
| NiFi API | `https://knox.<gateway ip>.nip.io/gateway/cdp-proxy-api/nifi-app/nifi-api/` | `admin` / `common_password`, basic auth |
| NiFi Registry API | `https://knox.<gateway ip>.nip.io/gateway/cdp-proxy-api/nifi-registry-app/nifi-registry-api/` | the same |
| NiFi UI | `https://srmce-sdx-01.cldr.internal:8443/gateway/cdp-proxy/nifi-app/nifi/` | `admin` / `common_password`, through the SOCKS proxy below |
| Ranger | `https://srmce-sdx-01.cldr.internal:6182` | `admin` / `common_password`, the same proxy |
| a host shell | `ssh -F ~/Documents/GitHub/cloudera-ce-aws/srmce-ssh.config jump` | the generated key |

The NiFi UI redirects to KnoxSSO on the internal name, which your browser cannot resolve. An SSH dynamic
proxy through the jump resolves it there, and the whole login stays on one origin:

```bash
ssh -F ~/Documents/GitHub/cloudera-ce-aws/srmce-ssh.config -D 127.0.0.1:1080 -N jump
```

Start Chrome with `--proxy-server="socks5://127.0.0.1:1080"`, open the NiFi UI URL and click through
the private CA warning. The other service URLs are in `srmce-summary.html` in the fork clone.

## Running it with an agent

[`card.yml`](card.yml) is the run as steps. Each step has a command, the strings that mean success or
failure, and whether it needs your yes. [`CLAUDE.md`](CLAUDE.md) tells Claude Code to follow it, and
[`.claude/settings.json`](.claude/settings.json) allows only the read-only scripts without a prompt and
denies `ansible-navigator`, `terraform`, `aws` and `rm` outright. Every launch is a permission prompt,
and approving the prompt is your yes.

Two hooks in the same file hold the agent to the card whether it follows `CLAUDE.md` or not:

- [`card-commands-only.sh`](.claude/hooks/card-commands-only.sh) refuses any shell command that is not
  in `card.yml` exactly as written. The only extras are a resume (`ce-run.sh` with playbook names) and
  `ce-wait.sh` with a timeout.
- [`keep-watching.sh`](.claude/hooks/keep-watching.sh) refuses to let the agent end its turn while the
  `srmce` tmux session exists, and tells it to run `bash scripts/ce-wait.sh`.

The same files drive a local model. Serve Gemma 4 with Ollama, start Claude Code against it from this
directory, and ask it to run `card.yml`:

```bash
OLLAMA_HOST=127.0.0.1:11434 OLLAMA_NO_CLOUD=1 OLLAMA_CONTEXT_LENGTH=65536 ollama serve
cd ~/Documents/GitHub/srm-runbook-cloudera-ce-aws
claude-ollama          # claude with ANTHROPIC_BASE_URL=http://127.0.0.1:11434 and the model set to gemma4:26b-mlx
```

## What not to do

- Run `ansible-navigator`, `terraform` or a playbook except through `ce-run.sh`, or start a second run
  while tmux session `srmce` exists.
- Chain the topology playbooks expecting them to merge. Each `*-cluster.yml` is a whole cluster
  template; `ozone-nifi-cluster.yml` is the one this repo runs.
- Repair a failed apply by deleting AWS resources or `terraform.tfstate` by hand. The teardown is the
  only exit.
- Reuse `srmce` for a second deployment, or run it from a second machine. Terraform state is a local
  file in the fork clone.
- Create a placeholder license at another path after a one-host lookup failure. `~/license.txt` is the
  only license file.
- Read a service's config and write it back through the CM API. The masked `********` value writes
  back as a literal and destroys the stored credential.
- Paste the password or the repo credentials into chat, an issue or git.

## License

Apache License 2.0. See [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE).
