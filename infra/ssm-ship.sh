#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# ssm-ship.sh - copy a LOCAL file to an EC2 instance over SSM Run Command, in chunks (no S3, no SSH).
#   bash infra/ssm-ship.sh <instance-id> <local-file> <remote-path>
# Why: one SendCommand request has a size limit (an inline base64 payload of a few hundred KB already fails with
# "413 Request Entity Too Large"), so a build description with an application jar of tens of MB cannot travel in one command.
# How: base64 the file, split it into CHUNK-character parts (default 48000; a 19.6 MB file went through in 545 such
# parts in our tests), send each part as its own AWS-RunShellScript command (SHIP_PARALLEL in flight,
# default 6), then one assemble command waits until all parts are on the instance, joins them in order, base64-decodes
# and checks the sha256 against the local file; only then the file is moved to <remote-path>.
# - Skips the transfer when <remote-path> already exists on the instance with the same sha256 (resume / rerun).
# - Parts go to /root/.lp-ship/<sha256>/: an interrupted run never mixes with another file; the dir is removed after.
# - Missing parts (a command that failed) are resent once, then the script stops with the missing part numbers.
# Exit 0 = the instance has <remote-path> with the local sha256. Prints progress lines to stderr.
# Requires: aws CLI v2, the instance SSM Online, ssm:SendCommand (AWS-RunShellScript) + ssm:GetCommandInvocation.
set -euo pipefail
IID="${1:?usage: ssm-ship.sh <instance-id> <local-file> <remote-path>}"
SRC="${2:?usage: ssm-ship.sh <instance-id> <local-file> <remote-path>}"
DST="${3:?usage: ssm-ship.sh <instance-id> <local-file> <remote-path>}"
CHUNK="${SHIP_CHUNK:-48000}"; PAR="${SHIP_PARALLEL:-6}"
[ -f "$SRC" ] || { echo "ssm-ship: no such file $SRC" >&2; exit 1; }
[[ "$DST" =~ ^/[A-Za-z0-9._/-]+$ ]] || { echo "ssm-ship: bad remote path $DST" >&2; exit 1; }
export AWS_RETRY_MODE="${AWS_RETRY_MODE:-adaptive}" AWS_MAX_ATTEMPTS="${AWS_MAX_ATTEMPTS:-10}"   # throttling / 5xx
say() { printf '[%s] ssm-ship: %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
sha_of() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
SHA=$(sha_of "$SRC"); [[ "$SHA" =~ ^[0-9a-f]{64}$ ]] || { echo "ssm-ship: cannot hash $SRC" >&2; exit 1; }
SIZE=$(wc -c < "$SRC" | tr -d ' ')
PD=/root/.lp-ship/$SHA
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# run <script text> [timeout_s]: one command, polled every 3 s; prints stdout; exit code of the remote script
run() {
  local b64 cid st i=0 max=$(( ${2:-120} / 3 ))
  b64=$(printf '%s\n' "$1" | base64 | tr -d '\n')
  printf '{"commands":["echo %s | base64 -d > /tmp/lp-ship.$$.sh && bash /tmp/lp-ship.$$.sh; rc=$?; rm -f /tmp/lp-ship.$$.sh; exit $rc"]}\n' "$b64" > "$TMP/p.json"
  cid=$(aws ssm send-command --instance-ids "$IID" --document-name AWS-RunShellScript --timeout-seconds 900 \
          --comment "ssm-ship" --parameters "file://$TMP/p.json" --query Command.CommandId --output text) || return 1
  while :; do
    sleep 3; i=$((i + 1))
    st=$(aws ssm get-command-invocation --command-id "$cid" --instance-id "$IID" --query Status --output text 2>/dev/null) || st=Pending
    case "$st" in Success|Failed|Cancelled|TimedOut) break ;; esac
    [ "$i" -lt "$max" ] || { echo "ssm-ship: command $cid still $st after $((max * 3)) s" >&2; return 1; }
  done
  aws ssm get-command-invocation --command-id "$cid" --instance-id "$IID" --query StandardOutputContent --output text
  [ "$st" = Success ]
}

# 1. already there?
if out=$(run "[ -f '$DST' ] && sha256sum '$DST' | cut -d' ' -f1 || echo none" 60); then
  if [ "$(tr -d '[:space:]' <<<"$out")" = "$SHA" ]; then say "$DST already on $IID (sha256 ${SHA:0:12}...), not sent again"; exit 0; fi
else
  echo "ssm-ship: cannot reach $IID over SSM" >&2; exit 1
fi

# 2. parts
base64 < "$SRC" | tr -d '\n' > "$TMP/all.b64"
( cd "$TMP" && split -a 5 -d -b "$CHUNK" all.b64 part. 2>/dev/null || split -a 5 -b "$CHUNK" all.b64 part. )
ls "$TMP"/part.* > "$TMP/list"; NP=$(wc -l < "$TMP/list" | tr -d ' ')
say "sending $(basename "$SRC") ($((SIZE / 1024)) KB, sha256 ${SHA:0:12}...) to $IID:$DST in $NP part(s), $PAR in flight"
T0=$(date +%s)
cat > "$TMP/send1.sh" <<'EOS'
#!/usr/bin/env bash
# send1.sh <iid> <part-file> <index> <dir> : one part = one fire-and-forget command (the assemble step checks it)
set -u
f=$2; i=$3; d=$4; j="$f.json"
printf '{"commands":["mkdir -p %s && echo %s > %s/p.%06d.tmp && mv %s/p.%06d.tmp %s/p.%06d"]}\n' \
  "$d" "$(cat "$f")" "$d" "$i" "$d" "$i" "$d" "$i" > "$j"
for a in 1 2 3 4 5; do
  aws ssm send-command --instance-ids "$1" --document-name AWS-RunShellScript --timeout-seconds 600 --comment "ssm-ship part $i" \
    --parameters "file://$j" --query Command.CommandId --output text >/dev/null 2>"$j.err" && { rm -f "$j" "$j.err"; exit 0; }
  sleep $((a * 2))
done
echo "part $i: $(tail -1 "$j.err")" >&2; exit 1
EOS
chmod +x "$TMP/send1.sh"
# xargs passes "<file> <index>"; send1.sh also wants <iid> and <dir>: small wrapper
cat > "$TMP/one.sh" <<EOS
#!/bin/sh
exec "$TMP/send1.sh" "$IID" "\$1" "\$2" "$PD"
EOS
chmod +x "$TMP/one.sh"
send_idx() {   # send_idx <index...>  (0-based)
  local i
  for i in "$@"; do
    printf '%s\0%s\0' "$(sed -n "$((i + 1))p" "$TMP/list")" "$i"
  done | xargs -0 -n 2 -P "$PAR" "$TMP/one.sh" || true
}
# progress: send in batches of PAR*20 so a line appears every few seconds
B=$((PAR * 20)); s=0
while [ "$s" -lt "$NP" ]; do
  e=$((s + B - 1)); [ "$e" -lt "$NP" ] || e=$((NP - 1))
  # shellcheck disable=SC2046
  send_idx $(seq "$s" "$e")
  s=$((e + 1)); say "sent $s/$NP part(s) ($(( s * CHUNK * 3 / 4 / 1024 / 1024 )) of $((SIZE / 1024 / 1024)) MB, $(( $(date +%s) - T0 )) s)"
done

# 3. assemble (waits up to 5 min for late parts; prints the missing part numbers if any)
ASM="set -u
D=$PD; NP=$NP; for w in \$(seq 1 100); do [ \"\$(ls \$D 2>/dev/null | grep -c '^p\.[0-9]*\$')\" -ge \$NP ] && break; sleep 3; done
miss=''; for i in \$(seq 0 \$((NP - 1))); do [ -s \$D/\$(printf 'p.%06d' \$i) ] || miss=\"\$miss \$i\"; done
[ -z \"\$miss\" ] || { echo MISSING\$miss; exit 3; }
mkdir -p \"\$(dirname '$DST')\"
for i in \$(seq 0 \$((NP - 1))); do cat \$D/\$(printf 'p.%06d' \$i); done | base64 -d > '$DST.tmp' || { echo DECODE_FAILED; exit 4; }
got=\$(sha256sum '$DST.tmp' | cut -d' ' -f1)
[ \"\$got\" = $SHA ] || { echo SHA_MISMATCH \$got; rm -f '$DST.tmp'; exit 5; }
mv '$DST.tmp' '$DST' && rm -rf \$D && echo OK"
for attempt in 1 2; do
  out=$(run "$ASM" 420) && { say "$DST assembled on $IID, sha256 ok, $NP part(s), $(( $(date +%s) - T0 )) s"; exit 0; }
  miss=$(sed -n 's/^MISSING//p' <<<"$out")
  if [ -n "$miss" ] && [ "$attempt" = 1 ]; then
    say "resending $(wc -w <<<"$miss" | tr -d ' ') missing part(s)"
    # shellcheck disable=SC2086
    send_idx $miss
    continue
  fi
  echo "ssm-ship: assemble failed on $IID: $(tr '\n' ' ' <<<"$out" | cut -c1-300)" >&2; exit 1
done
exit 1
