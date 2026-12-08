# Sourced by every script in scripts/. Change the paths and names for your machine here.
export CE_REPO="${CE_REPO:-$HOME/Documents/GitHub/cloudera-ce-aws}"   # the fork clone, branch main
export CDP_LICENSE_FILE="$HOME/license.txt"                           # the PGP-signed Cloudera license
export VENV="$HOME/.venvs/cdp-navigator"
export PREFIX=srmce                                                   # name_prefix, and the AWS deployment tag
export PROFILE=cldr-se                                                # AWS SSO profile
export REGION=us-east-2
export CFG=config-srm-ce.yml                                          # in $CE_REPO, mode 600, git-excluded
export SESSION=srmce                                                  # the tmux session every run lives in
export AWS_PAGER=""
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export HERE
# The navigator settings live in this repo, not in the fork clone.
export ANSIBLE_NAVIGATOR_CONFIG="$(cd "$HERE/.." && pwd)/ansible-navigator.yml"
