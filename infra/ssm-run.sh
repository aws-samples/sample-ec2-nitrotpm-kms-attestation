#!/bin/sh
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# ssm-run.sh - run a LOCAL script on an EC2 instance via SSM Run Command (AWS-RunShellScript), quoting-safe.
#   sh infra/ssm-run.sh <instance-id> <local-script> [poll_times]
# - the whole script is base64-encoded locally and decoded + run with bash on the instance (no quoting/heredoc issues)
# - polls get-command-invocation every 15 s, up to poll_times times (default 8 = 2 min), until a terminal status
# - prints status + the tail of stdout/stderr (SSM keeps at most ~24 KB of each; long jobs: nohup + log file + poll)
# Exit: 0 Success, 1 Failed/Cancelled/TimedOut/send error, 2 still running after the last poll (command id printed).
# Requires: aws CLI with credentials/region, the instance's SSM agent Online and an instance role with
# AmazonSSMManagedInstanceCore. Used by infra/20-build.sh and infra/30-upload.sh.
set -u
IID="${1:?usage: sh ssm-run.sh <instance-id> <local-script> [poll_times]}"
SCRIPT="${2:?usage: sh ssm-run.sh <instance-id> <local-script> [poll_times]}"
N="${3:-8}"
TAIL_LINES="${SSM_TAIL_LINES:-60}"
[ -f "$SCRIPT" ] || { echo "ssm-run: no such file $SCRIPT" >&2; exit 1; }
B64=$(base64 < "$SCRIPT" | tr -d '\n') || { echo "ssm-run: base64 failed" >&2; exit 1; }
P=$(mktemp) || exit 1
trap 'rm -f "$P"' EXIT
# parameters as a JSON file: no command-line length/quoting issues (base64 has no JSON-special characters)
printf '{"commands":["echo %s | base64 -d > /tmp/ssm-run.$$.sh && bash /tmp/ssm-run.$$.sh 2>&1; rc=$?; rm -f /tmp/ssm-run.$$.sh; exit $rc"]}\n' \
  "$B64" > "$P"
CID=$(aws ssm send-command --instance-ids "$IID" --document-name AWS-RunShellScript --timeout-seconds 600 \
        --comment "ssm-run $(basename "$SCRIPT")" --parameters "file://$P" --query Command.CommandId --output text) \
  || { echo "ssm-run: send-command failed" >&2; exit 1; }
echo "ssm-run: sent command $CID to $IID (poll up to $((N * 15)) s)"
i=0; ST=Pending
while [ "$i" -lt "$N" ]; do
  sleep 15; i=$((i + 1))
  ST=$(aws ssm get-command-invocation --command-id "$CID" --instance-id "$IID" --query Status --output text 2>/dev/null) || ST=Pending
  case "$ST" in Success|Failed|Cancelled|TimedOut) break ;; esac
done
echo "ssm-run: status $ST"
echo "---- stdout (last $TAIL_LINES lines)"
aws ssm get-command-invocation --command-id "$CID" --instance-id "$IID" --query StandardOutputContent --output text 2>/dev/null \
  | tail -n "$TAIL_LINES"
ERR=$(aws ssm get-command-invocation --command-id "$CID" --instance-id "$IID" --query StandardErrorContent --output text 2>/dev/null)
if [ -n "$ERR" ] && [ "$ERR" != None ]; then echo "---- stderr (last $TAIL_LINES lines)"; printf '%s\n' "$ERR" | tail -n "$TAIL_LINES"; fi
case "$ST" in
  Success) exit 0 ;;
  Failed|Cancelled|TimedOut) exit 1 ;;
  *) echo "ssm-run: still $ST; poll: aws ssm get-command-invocation --command-id $CID --instance-id $IID"; exit 2 ;;
esac
