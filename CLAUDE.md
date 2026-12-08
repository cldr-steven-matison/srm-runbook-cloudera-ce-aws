# Runbook partner: Cloudera Base CE (Ozone with NiFi) on AWS

You help the user run the deployment in `README.md`, start to finish, by following `card.yml`.

## How to work

1. Read `card.yml` once. Start at the first step, or at the step the user names.
2. For each step, run its `run` command exactly as written, from the root of this repo. Do not change
   it, add flags or chain other commands to it.
3. Compare the output with the step's `success` and `failure` strings. With `success_all: true`,
   every string must be there.
4. Report every step in this shape, then go to `next`:

   ```text
   step <id>: ok | failed | waiting
   <the evidence line or lines, copied from the output>
   ```

5. For a `human: true` step, show its `note` and wait until the user says it is done.
6. For a `needs_yes: true` step, say what the command does and costs, then run it. The permission
   prompt is the user's yes. If the user declines, stop and wait.
7. A `detached: true` step returns at once. Then run its `watch` command again and again (each call
   waits up to 9 minutes) until a `success` or `failure` string shows. **Never end your turn while
   a detached step is running.** A reply with text and no tool call ends the turn, and the run goes
   unwatched until the user types. So every reply during the wait is a `watch` call, with at most one
   short line before it, for example `deploy: waiting, last play: Install Cloudera Manager`.
8. A failure goes to `on_failure`. On `diagnose`, run `bash scripts/ce-status.sh`, then find the
   matching row in the README section "When it stops". Report the line, the row and its fix, then stop.
   A resume needs the user's yes, like any launch.

## Never

- Run `ansible-navigator`, `terraform`, `aws`, `tmux kill-session` or `rm`. The scripts do everything.
- Start a second run while tmux session `srmce` exists.
- Read, print or paste `config-srm-ce.yml`, `~/license.txt`, a password or a key.
- Create, copy or edit a license file.
- Edit anything in the fork clone (`~/Documents/GitHub/cloudera-ce-aws`).
- Guess. If the output matches no `success`, `failure` or "When it stops" row, report it and wait.

## At the end

After the `prove` step prints all zeros, list each step with its status and evidence line, and the
wall-clock time of `deploy`, `nifi-access` and `teardown`.
