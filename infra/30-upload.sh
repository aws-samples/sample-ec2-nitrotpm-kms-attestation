#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # shell variables are used by sourced files, remote scripts and heredocs
# Upload a built raw image as an AMI (LOCAL driver).
#   bash infra/30-upload.sh <scheme a|b> <variant>
#   COLLECT_ONLY=1 bash infra/30-upload.sh ...   do not start, only poll a running upload and collect its result
#   NO_WAIT=1 bash infra/30-upload.sh ...        start only (no polling); collect later with COLLECT_ONLY=1
# Ships image/upload-raw.sh to the builder and runs it there in the background (nohup) on /root/<PREFIX>/<s>-<v>/*.raw
# (AMI name prefix $PREFIX-<s>-<v>); log /root/<PREFIX>/upload-<s>-<v>.log; the build fingerprint of the raw
# (/root/<PREFIX>/<s>-<v>.fp, infra/20-build.sh) is copied to /root/<PREFIX>/upload-<s>-<v>.fp. Polls every 30 s (max 14 min per call) until
# the log has an AMI= line (or the uploader exited without one). State <S>_<V>_AMI, <S>_<V>_SNAP;
# log copied to tests/out/upload-<s>-<v>.txt.
source "$(dirname "$0")/lib.sh"
SCHEME=${1:-}; VAR=${2:-}
case "$SCHEME" in a|b) ;; *) die "usage: $0 <scheme a|b> <variant>" ;; esac
[[ "$VAR" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "usage: $0 <scheme a|b> <variant>"
S=$(tr a-z A-Z <<<"$SCHEME"); V=$(tr a-z- A-Z_ <<<"$VAR")
SS=${SS:-$ROOT/infra/ssm-run.sh}
[ -n "${BUILDER_ID:-}" ] || die "BUILDER_ID not in state (run infra/10-builder.sh)"
W=/root/$PREFIX; N="$SCHEME-$VAR"; LOGF=$W/upload-$N.log
if [ "${COLLECT_ONLY:-}" != 1 ]; then
  B=$(base64 < "$ROOT/image/upload-raw.sh" | tr -d '\n'); T=$(mktemp)
  cat > "$T" <<EOS
set -u
[ "\$(cat $W/$N.done 2>/dev/null)" = 0 ] || { echo "build $N not done ok"; exit 1; }
RAW=\$(ls $W/$N/*.raw 2>/dev/null); [ "\$(echo "\$RAW" | grep -c .)" = 1 ] || { echo "need exactly one raw in $W/$N: \$RAW"; exit 1; }
if pgrep -f "upload-raw.sh $W/$N/" >/dev/null; then echo "upload of $N already running"; exit 1; fi
echo $B | base64 -d > $W/upload-raw.sh
cp $W/$N.fp $W/upload-$N.fp 2>/dev/null || rm -f $W/upload-$N.fp   # build fingerprint of this raw (lp/10-deploy.sh)
PREFIX=$PREFIX nohup bash $W/upload-raw.sh "\$RAW" $PREFIX-$N > $LOGF 2>&1 &
echo "started upload of \$RAW pid \$! log $LOGF"
EOS
  sh "$SS" "$BUILDER_ID" "$T" 2 || die "could not start the upload on $BUILDER_ID"; rm -f "$T"
fi
[ "${NO_WAIT:-}" = 1 ] && { log "started $N; collect with COLLECT_ONLY=1"; exit 0; }
P=$(mktemp)
printf 'grep -E "^(AMI|SNAP)=" %s; pgrep -f "upload-raw.sh %s/%s/" >/dev/null && echo RUNNING || echo EXITED; tail -n 1 %s\n' \
  "$LOGF" "$W" "$N" "$LOGF" > "$P"
AMI=; T0=$(date +%s)
for i in $(seq 1 28); do
  o=$(sh "$SS" "$BUILDER_ID" "$P" 1 2>&1)
  AMI=$(sed -n 's/^AMI=//p' <<<"$o" | head -1); SNAP=$(sed -n 's/^SNAP=//p' <<<"$o" | head -1)
  [ -n "$AMI" ] && break
  grep -qx EXITED <<<"$o" && { ssm_fetch "$BUILDER_ID" "$LOGF" > "$EVD/upload-$N.txt"; die "upload of $N exited without AMI= (log in tests/out/upload-$N.txt)"; }
  log "upload $N running ($(( $(date +%s) - T0 ))s): $(grep -Ev '^(ssm-run|----|RUNNING)' <<<"$o" | tail -1 | cut -c1-150)"
  sleep 30
done
rm -f "$P"
[ -n "$AMI" ] || die "upload $N not finished yet; re-run with COLLECT_ONLY=1 to keep polling"
[[ "$AMI" == ami-* ]] && [[ "$SNAP" == snap-* ]] || die "bad AMI/SNAP lines: $AMI $SNAP"
mkdir -p "$EVD"
ssm_fetch "$BUILDER_ID" "$LOGF" > "$EVD/upload-$N.txt" || die "could not fetch $LOGF"
state_set "${S}_${V}_AMI" "$AMI"; state_set "${S}_${V}_SNAP" "$SNAP"
echo "${S}_${V}_AMI=$AMI ${S}_${V}_SNAP=$SNAP"
aws ec2 describe-images --image-ids "$AMI" --query 'Images[0].[ImageId,Name,State,TpmSupport,BootMode,ImdsSupport]' --output text
