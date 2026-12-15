#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2155  # shell variables are used by sourced files, remote scripts and heredocs
# Shared helpers for tests/e2e.sh (schemes a and b). Sourced, not run.
# - e2e_init <scheme>: loads config + .state/state.env (infra/lib.sh), sets LAB_IID / PROD_IID / KEY_ARN / PCR4 values,
#   opens the raw log tests/out/e2e-<s>-<ts>.txt (all output goes there; only CASE lines + progress reach the terminal)
#   E2E_TS=<ts> re-uses an earlier run id: raw output is appended and the summary covers all cases run under that id
#   (one full run does not fit into one 15 min tool call, so it is split into several invocations).
# - ssm_sh <iid> [max_s]: run the bash script on stdin on the instance (base64 through AWS-RunShellScript, prelude
#   $REMOTE_PRELUDE prepended), print its stdout+stderr, return its exit code (255: SSM error / not finished in time).
# - console_out <iid>, console_boot <iid> <boot_id>: serial console (get-console-output --latest), evidence of one boot.
# - reboot_wait <iid>: reboot-instances, wait until SSM answers with a new boot id; prints the new boot id.
# - run_case <id> <image> : runs case_<id>, records CASE line + duration in the results file.
# Never prints plaintext: the remote helpers reduce every 200 body to sha256 + length.
source "$(dirname "${BASH_SOURCE[0]}")/../infra/lib.sh"
set +e   # tests expect failures; every check is explicit

p() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee /dev/fd/3; }   # progress: terminal + raw log
sha_local() { shasum -a 256 "$1" | awk '{print $1}'; }

e2e_init() {
  SCHEME=$1; S=$(tr a-z A-Z <<<"$SCHEME")
  local v
  v="${S}_LAB_IID";  LAB_IID="${!v:-}"
  v="${S}_PROD_IID"; PROD_IID="${!v:-}"
  v="${S}_RELEASE_KEY_ARN"; KEY_ARN="${!v:-}"
  v="${S}_LAB_PCR4"; LAB_PCR4="${!v:-}"
  v="${S}_PROD_PCR4"; PROD_PCR4="${!v:-}"
  v="${S}_LAB_AMI"; LAB_AMI="${!v:-}"
  v="${S}_PROD_AMI"; PROD_AMI="${!v:-}"
  [ -n "$KEY_ARN" ] || die "${S}_RELEASE_KEY_ARN not in state"
  # the PCR4 references are compared against console/TPM values; an empty one must not make a comparison vacuous
  [[ "$LAB_PCR4" =~ ^[0-9a-f]{96}$ ]] || die "${S}_LAB_PCR4 not in state or not sha384 hex"
  [[ "$PROD_PCR4" =~ ^[0-9a-f]{96}$ ]] || die "${S}_PROD_PCR4 not in state or not sha384 hex"
  E2E_TS=${E2E_TS:-$(date -u +%Y%m%dT%H%M%SZ)}
  mkdir -p "$ROOT/tests/out"
  RAW="$ROOT/tests/out/e2e-$SCHEME-$E2E_TS.txt"
  RES="$ROOT/tests/out/e2e-$SCHEME-$E2E_TS.results"
  SUMMARY="$ROOT/tests/out/e2e-$SCHEME-summary.md"
  exec 3>&1 >>"$RAW" 2>&1
  FAILS=0
  echo "######## e2e scheme $SCHEME run $E2E_TS invocation $(date -u +%FT%TZ) git $(git -C "$ROOT" rev-parse --short HEAD)"
  echo "LAB_IID=$LAB_IID ($LAB_AMI) PROD_IID=$PROD_IID ($PROD_AMI) KEY_ARN=$KEY_ARN"
  REMOTE_ENV="export AWS_REGION=$REGION AWS_DEFAULT_REGION=$REGION KEY_ARN=$KEY_ARN PREFIX=$PREFIX SCHEME=$SCHEME"
  p "raw output: $RAW"
}

# helpers available to every remote script (bash on the instance, as root)
read -r -d '' REMOTE_PRELUDE <<'EOF'
SOCK=/run/keyd/sock/keyd.sock
export TPM2TOOLS_TCTI=device:/dev/tpmrm0
umask 077
# _show <file>: <file> holds "<body>\n<http code>" (curl -w); prints "HTTP <code> sha256=<hex> len=<n>" for 200
# (never the body), else "HTTP <code> <error json>"; deletes <file>
_show() { python3 -c '
import sys, hashlib
d = open(sys.argv[1], "rb").read(); b, _, c = d.rpartition(b"\n"); c = c.decode(errors="replace")
if c == "200": print("HTTP 200 sha256=%s len=%d" % (hashlib.sha256(b).hexdigest(), len(b)))
else: print("HTTP %s %s" % (c, b.decode(errors="replace")))' "$1"; rm -f "$1"; }
# req_here <secret>: request from this shell (SSM agent's process tree)
req_here() { local f; f=$(mktemp -p /dev/shm); echo "caller cgroup: $(grep '^0::' /proc/self/cgroup)" >&2
  curl -s -m 60 -w '\n%{http_code}' --unix-socket $SOCK "http://localhost/v1/secrets/$1" > "$f"; _show "$f"; }
# req_unit <unit> <secret>: request from a transient service unit <unit> (systemd-run)
req_unit() { local f; f=$(mktemp -p /dev/shm)
  systemd-run --wait --pipe --quiet --unit "$1" -- curl -s -m 60 -w '\n%{http_code}' --unix-socket $SOCK \
    "http://localhost/v1/secrets/$2" > "$f"; echo "systemd-run rc=$?" >&2; _show "$f"; }
# req_cgroup <unit> <secret>: request from a process moved into the cgroup of the RUNNING unit <unit>
# (= code running inside that unit; a transient unit cannot take the name of a unit that has a unit file)
req_cgroup() { local f cg=/sys/fs/cgroup/system.slice/$1; [ -d "$cg" ] || { echo "no cgroup $cg"; return 1; }
  f=$(mktemp -p /dev/shm)
  sh -c 'echo $$ > "$0/cgroup.procs" || exit 99; echo "caller cgroup: $(grep "^0::" /proc/self/cgroup)" >&2
         exec curl -s -m 60 -w "\n%{http_code}" --unix-socket /run/keyd/sock/keyd.sock "http://localhost/v1/secrets/$1"' \
    "$cg" "$2" > "$f"; _show "$f"; }
EOF

ssm_sh() {
  local iid=$1 max=${2:-120} t pf cid st i=0 rc
  t=$(mktemp); pf=$(mktemp)
  { printf '%s\n%s\n' "$REMOTE_ENV" "$REMOTE_PRELUDE"; cat; } > "$t"
  printf '{"commands":["echo %s | base64 -d > /tmp/e2e.$$.sh && bash /tmp/e2e.$$.sh 2>&1; rc=$?; rm -f /tmp/e2e.$$.sh; exit $rc"]}\n' \
    "$(base64 < "$t" | tr -d '\n')" > "$pf"
  cid=$(aws ssm send-command --instance-ids "$iid" --document-name AWS-RunShellScript --timeout-seconds 600 \
          --comment "$PREFIX e2e" --parameters "file://$pf" --query Command.CommandId --output text 2>&1)
  rc=$?; rm -f "$t" "$pf"
  [ $rc -eq 0 ] || { echo "ssm_sh: send-command failed: $cid"; return 255; }
  while :; do
    sleep 3; i=$((i + 3))
    st=$(aws ssm get-command-invocation --command-id "$cid" --instance-id "$iid" --query Status --output text 2>/dev/null) || st=Pending
    case "$st" in Success|Failed|Cancelled|TimedOut) break ;; esac
    [ $i -ge "$max" ] && { echo "ssm_sh: $cid still $st after ${max}s"; return 255; }
  done
  aws ssm get-command-invocation --command-id "$cid" --instance-id "$iid" --query StandardOutputContent --output text
  rc=$(aws ssm get-command-invocation --command-id "$cid" --instance-id "$iid" --query ResponseCode --output text)
  [ "$st" = Success ] && return 0
  [[ "$rc" =~ ^[0-9]+$ ]] && [ "$rc" -gt 0 ] && [ "$rc" -lt 255 ] && return "$rc"
  echo "ssm_sh: $cid status $st rc $rc"; return 255
}

console_out() { aws ec2 get-console-output --latest --instance-id "$1" --query Output --output text 2>/dev/null | tr -d '\r'; }
# evidence block of boot <boot_id> (from its $EVID begin line to the next $EVID end)
console_boot() { console_out "$1" | awk -v ev="$EVID" -v b="boot_id=$2" 'index($0, ev " begin") && index($0, b) {on=1}
                   on {print} on && index($0, ev " end") {exit}'; }
# PCR4 (lower-case hex) from an evidence block on stdin
evidence_pcr4() { grep -a "$EVID     4 : 0x" | tail -1 | sed 's/.*0x//' | tr A-F a-f; }

boot_id() { ssm_sh "$1" "${2:-60}" <<<'cat /proc/sys/kernel/random/boot_id' | grep -E '^[0-9a-f-]{36}$' | tail -1; }
reboot_wait() {
  local iid=$1 old new t0=$(date +%s)
  old=$(boot_id "$iid"); [ -n "$old" ] || { echo "reboot_wait: no boot id before reboot" >&2; return 1; }
  echo "reboot_wait: $iid boot_id before $old; reboot-instances" >&2
  aws ec2 reboot-instances --instance-ids "$iid" || return 1
  sleep 30
  while [ $(( $(date +%s) - t0 )) -lt 600 ]; do
    new=$(boot_id "$iid" 45)
    if [ -n "$new" ] && [ "$new" != "$old" ]; then
      echo "reboot_wait: new boot_id $new after $(( $(date +%s) - t0 ))s" >&2; echo "$new"; return 0
    fi
    sleep 10
  done
  echo "reboot_wait: no new boot id after 600s" >&2; return 1
}

# nearest-rank percentile of the numbers on stdin: pct <p>
pct() { sort -g | awk -v p="$1" '{a[NR]=$1} END {r=int(p*NR/100); if (r<p*NR/100) r++; if (r<1) r=1; print a[r]}'; }

run_case() {
  local id=$1 img=$2 t0 r d
  t0=$(date +%s); DETAIL=
  echo; echo "==== CASE $id ($img) start $(date -u +%FT%TZ)"
  p "case $id ($img) ..."
  if "case_$id"; then r=PASS; else r=FAIL; FAILS=$((FAILS + 1)); fi
  d=$(( $(date +%s) - t0 ))
  echo "CASE $id $r $DETAIL (${d}s)" | tee /dev/fd/3
  printf '%s\t%s\t%s\t%s\t%ss\n' "$id" "$img" "$r" "$DETAIL" "$d" >> "$RES"
}

write_summary() {
  {
    echo "# e2e scheme $SCHEME - run $E2E_TS"
    echo
    echo "Raw output: \`tests/out/$(basename "$RAW")\` (all invocations of this run appended). Results: \`tests/out/$(basename "$RES")\`."
    echo "LAB: $LAB_IID ($LAB_AMI), PROD: $PROD_IID ($PROD_AMI); in-instance steps on LAB via SSM, PROD via serial console only."
    echo
    echo "| case | image | result | key evidence | duration |"
    echo "|---|---|---|---|---|"
    # last result per case id wins (a case re-run under the same run id replaces the earlier row)
    awk -F'\t' '{last[$1]=$0; if (!($1 in seen)) {seen[$1]=1; order[++n]=$1}} END {for (i=1;i<=n;i++) print last[order[i]]}' "$RES" \
      | awk -F'\t' '{gsub(/\|/, "\\|", $4); printf "| %s | %s | %s | %s | %s |\n", $1, $2, $3, $4, $5}'
    [ -z "${SUMMARY_NOTES:-}" ] || printf '\nNotes:\n%s\n' "$SUMMARY_NOTES"
  } > "$SUMMARY"
  p "summary: $SUMMARY"
}
