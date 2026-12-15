#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # shell variables are used by sourced files, remote scripts and heredocs
# Case 7: tampered image boots, KMS refuses the release key.   usage: tests/tamper.sh <a|b> [phase...]
#   phases (default all, in this order): build upload run cleanup
#   build   a: VARIANT_PATCH=image/variants/a-tamper.sh infra/20-build.sh a prod tamper  (demo-app + 1 comment line)
#           b: local attacker key pair .state/tamper/attacker.{key,pub} (cosign generate-key-pair, created if missing),
#              VARIANT_PATCH=image/variants/b-tamper.sh infra/20-build.sh b prod tamper  (cosign.pub = attacker.pub)
#           (COLLECT_ONLY=1 / NO_WAIT=1 are passed through to 20-build.sh)
#   upload  infra/30-upload.sh <s> tamper (COLLECT_ONLY / NO_WAIT passed through)
#   run     temporary ASG $PREFIX-<s>-tamper with the scheme's PROD instance profile (infra/60-asg.sh, PROFILE=prod), so
#           role, VPC, PCR7/12/13 are those of prod and only PCR4 differs; then from the serial console:
#           PCR4 == <S>_TAMPER_PCR4 (offline) != <S>_PROD_PCR4, PCR4 not in the applied key policy, demo 403 kms-denied.
#           b: before the ASG is created, an attacker-signed release wallet 9.9.9 (ci/sign-release.sh --key attacker.key)
#              is uploaded to the REAL releases/wallet/ and current.json is pointed at it ONLY until the tamper
#              instance's launcher has deployed (console deploy lines); then current.json is restored to the exact
#              previous content (read back), the 9.9.9 objects are removed (also on any error: EXIT trap).
#              The B LAB/PROD instances are not touched (their launcher only runs at boot; launcher start time on LAB and
#              both instance ids / launch times are recorded before and after). Expected: tamper launcher wallet allow
#              9.9.9 (attacker's key verifies), web deny bad-signature (CI-signed 1.0.0), keyd -> demo 403 kms-denied.
#   cleanup tmp_asg_delete $PREFIX-<s>-tamper, infra/95-prune-amis.sh on the tamper AMI, <S>_TAMPER_* removed from state
# Output: tests/out/tamper-<s>-<ts>.txt (raw, appended per invocation; TAMPER_TS=<ts> to continue a run),
#         tests/out/tamper-<s>-summary.md (written by run). Never prints plaintext (demo lines carry sha256 + length only).
source "$(dirname "$0")/lib-e2e.sh"
SCHEME=${1:-}; shift || true
case "$SCHEME" in a|b) ;; *) die "usage: $0 <a|b> [build|upload|run|cleanup ...]" ;; esac
S=$(tr a-z A-Z <<<"$SCHEME"); PHASES=("$@"); [ ${#PHASES[@]} -gt 0 ] || PHASES=(build upload run cleanup)
NAME="$PREFIX-$SCHEME-tamper"; TT=${TAMPER_TS:-$(date -u +%Y%m%dT%H%M%SZ)}
RAW="$ROOT/tests/out/tamper-$SCHEME-$TT.txt"; SUM="$ROOT/tests/out/tamper-$SCHEME-summary.md"; mkdir -p "$ROOT/tests/out"
exec > >(tee -a "$RAW") 2>&1
echo "######## tamper $SCHEME run $TT phases ${PHASES[*]} $(date -u +%FT%TZ) git $(git -C "$ROOT" rev-parse --short HEAD)"
die() { log "FAIL: $*"; exit 1; }
Z96=$(printf '0%.0s' $(seq 1 96))
AK="$STATE/tamper/attacker.key"; AP="$STATE/tamper/attacker.pub"; export COSIGN_PASSWORD=${COSIGN_PASSWORD:-$PREFIX-tamper}
REL=releases/wallet; V9=9.9.9
sha() { shasum -a 256 "$1" | awk '{print $1}'; }
t_now() { date +%s; }

ph_build() {
  local t0; t0=$(t_now)
  if [ "$SCHEME" = b ] && [ ! -s "$AP" ]; then
    mkdir -p "$STATE/tamper"; (cd "$STATE/tamper" && "$COSIGN" generate-key-pair --output-key-prefix attacker) || die "generate-key-pair"
  fi
  [ "$SCHEME" = a ] || echo "attacker.pub sha256 $(sha "$AP"); baked CI cosign.pub sha256 $(sha "$STATE/cosign.pub")"
  VARIANT_PATCH=image/variants/$SCHEME-tamper.sh bash "$ROOT/infra/20-build.sh" "$SCHEME" prod tamper || die "build"
  echo "TIMING build $(( $(t_now) - t0 ))s"
}
ph_upload() { local t0; t0=$(t_now); bash "$ROOT/infra/30-upload.sh" "$SCHEME" tamper || die "upload"; echo "TIMING upload $(( $(t_now) - t0 ))s"; }

# ---- B release swap (only while the tamper instance boots)
CUR0=; SWAPPED=0
restore_current() {
  [ "$SWAPPED" = 1 ] || return 0
  local f got; f=$(mktemp); printf '%s' "$CUR0" > "$f"
  aws s3 cp --only-show-errors --content-type application/json "$f" "s3://$B_BUCKET/$REL/current.json"; rm -f "$f"
  got=$(aws s3 cp --only-show-errors "s3://$B_BUCKET/$REL/current.json" -)
  if [ "$got" = "$CUR0" ]; then SWAPPED=0; echo "RESTORE current.json -> $got (read back == previous: yes) at $(date -u +%FT%TZ)"
  else echo "RESTORE FAILED: current.json is '$got', expected '$CUR0'"; return 1; fi
  for x in tar.gz manifest.json manifest.json.sig; do aws s3 rm --only-show-errors "s3://$B_BUCKET/$REL/wallet-$V9.$x"; done
  echo "removed s3://$B_BUCKET/$REL/wallet-$V9.*"; aws s3 ls "s3://$B_BUCKET/$REL/"
}
REMOTE_ENV="export AWS_REGION=$REGION AWS_DEFAULT_REGION=$REGION"   # for ssm_sh (tests/lib-e2e.sh)
lab_b_snapshot() {   # B LAB launcher start time (SSM) + LAB/PROD instance id and launch time (EC2 API)
  echo "B LAB launcher: $(ssm_sh "$B_LAB_IID" 90 <<<"systemctl show $PREFIX-launcher -p ExecMainStartTimestamp -p ActiveState --value | tr '\\n' ' '; echo; cat /var/lib/$PREFIX/apps/wallet/current 2>/dev/null; ls /var/lib/$PREFIX/apps/wallet" | tr '\n' ' ')"
  aws ec2 describe-instances --instance-ids "$B_LAB_IID" "$B_PROD_IID" --query 'Reservations[].Instances[].[InstanceId,State.Name,LaunchTime]' --output text | sed 's/^/B instance: /'
}

ph_run() {
  local t0 tv iid con dl ev pcr4 p7 p12 p13 pol ok=1 wl wd web bi demo i r
  t0=$(t_now)
  local av="${S}_TAMPER_AMI" pv="${S}_TAMPER_PCR4" ppv="${S}_PROD_PCR4" kv="${S}_RELEASE_KEY_ARN"
  [[ "${!av:-}" == ami-* ]] || die "$av not in state (phases build upload first)"
  [[ "${!pv:-}" =~ ^[0-9a-f]{96}$ ]] && [[ "${!ppv:-}" =~ ^[0-9a-f]{96}$ ]] || die "$pv / $ppv not in state"
  pol=$(aws kms get-key-policy --key-id "${!kv}" --policy-name default --query Policy --output text) || die "get-key-policy"
  local plist; plist=$(jq -r '.Statement[] | select(.Sid == "DenyDecryptWithoutApprovedPCR4") | .Condition.StringNotEqualsIgnoreCase["kms:RecipientAttestation:NitroTPMPCR4"] | if type == "array" then .[] else . end' <<<"$pol" | tr A-F a-f)
  [ -n "$plist" ] || die "no PCR4 list in the applied key policy"
  echo "applied key policy PCR4 values: $(tr '\n' ' ' <<<"$plist")"
  echo "tamper AMI ${!av}, offline ${S}_TAMPER_PCR4 ${!pv}; ${S}_PROD_PCR4 ${!ppv}"
  if [ "$SCHEME" = b ]; then
    [ -s "$AK" ] || die "attacker key missing"
    lab_b_snapshot | tee "$STATE/.tamper-b-before"
    CUR0=$(aws s3 cp --only-show-errors "s3://$B_BUCKET/$REL/current.json" -) || die "cannot read current.json"
    echo "current.json before: $CUR0"
    trap 'restore_current' EXIT
    SWAPPED=1   # from here on the EXIT trap restores (sign-release writes current.json last)
    tv=$(t_now)
    bash "$ROOT/ci/sign-release.sh" wallet $V9 "$ROOT/demo/app" bin/demo-app --key "$AK" || die "sign-release (attacker key)"
    echo "SWAP current.json -> $(aws s3 cp --only-show-errors "s3://$B_BUCKET/$REL/current.json" -) at $(date -u +%FT%TZ)"
  fi
  PROFILE=prod bash "$ROOT/infra/60-asg.sh" "$SCHEME" tamper || die "60-asg (see tests/out/asg-$SCHEME-tamper.txt)"
  load_config; local iv="${S}_TAMPER_IID"; iid=${!iv}
  # console: deploy lines (B) and the first demo line(s)
  for i in $(seq 1 30); do
    con=$(console_out "$iid")
    dl=$(grep -a '"event": "deploy"' <<<"$con" | sed 's/^.*\]: //')
    demo=$(grep -a '"event": "demo"' <<<"$con" | sed 's/^.*\]: //')
    if [ "$SCHEME" = b ]; then [ "$(grep -c . <<<"$dl")" -ge 2 ] && [ -n "$demo" ] && break
    else [ "$(grep -c '"secret": "wallet"' <<<"$demo")" -ge 1 ] && [ "$(grep -c '"secret": "web"' <<<"$demo")" -ge 1 ] && break; fi
    sleep 10
  done
  if [ "$SCHEME" = b ]; then
    [ "$(grep -c . <<<"$dl")" -ge 2 ] || echo "WARN: launcher deploy lines not on the console"
    restore_current || ok=0; trap - EXIT
    echo "TIMING release-swap window $(( $(t_now) - tv ))s"
    lab_b_snapshot | tee "$STATE/.tamper-b-after"
  fi
  ev=$(awk -v ev="$EVID" 'index($0, ev " begin") {on=1; buf=""} on {buf = buf $0 "\n"} on && index($0, ev " end") {last=buf; on=0} END {printf "%s", last}' <<<"$con")
  echo "== tamper instance $iid console (evidence block, build-info, PCRs)"
  grep -aE "$EVID (begin|git=|cosign_pub|apps_tree|launcher_tree|    (0|4|7|12|13) ?:)" <<<"$ev"
  echo "== console deploy lines"; echo "${dl:-(none)}"
  echo "== console demo lines"; echo "${demo:-(none)}"
  pcr4=$(evidence_pcr4 <<<"$ev")
  p7=$(grep -a "$EVID     7 : 0x" <<<"$ev" | sed 's/.*0x//' | tr A-F a-f)
  p12=$(grep -a "$EVID     12: 0x" <<<"$ev" | sed 's/.*0x//'); p13=$(grep -a "$EVID     13: 0x" <<<"$ev" | sed 's/.*0x//')
  local c1 c2 c3 c4 c5 c6 c7=yes c8=yes
  [ -n "$pcr4" ] && [ "$pcr4" = "${!pv}" ] && c1=yes || { c1=no; ok=0; }
  [ "$pcr4" != "${!ppv}" ] && c2=yes || { c2=no; ok=0; }
  grep -qx "$pcr4" <<<"$plist" && { c3=no; ok=0; } || c3=yes
  local p7v="${S}_PROD_PCR7"; [ "$p7" = "${!p7v}" ] && [ "$p12" = "$Z96" ] && [ "$p13" = "$Z96" ] && c4=yes || { c4=no; ok=0; }
  wd=$(grep -a '"secret": "wallet"' <<<"$demo" | head -1)
  [ "$(jq -r .status <<<"$wd" 2>/dev/null)" = 403 ] && [ "$(jq -r .reason <<<"$wd")" = kms-denied ] && c5=yes || { c5=no; ok=0; }
  [ "$(grep -a '"secret": "wallet"' <<<"$demo" | jq -r .status 2>/dev/null | grep -c '^200$')" = 0 ] && c6=yes || { c6=no; ok=0; }
  if [ "$SCHEME" = a ]; then
    web=$(grep -a '"secret": "web"' <<<"$demo" | head -1)
    [ "$(jq -r .status <<<"$web" 2>/dev/null)" = 403 ] && [ "$(jq -r .reason <<<"$web")" = kms-denied ] || { c7=no; ok=0; }
    DETAIL="tamper AMI ${!av} (prod role), console PCR4 0x${pcr4:0:16}... == offline ${S}_TAMPER_PCR4: $c1; != ${S}_PROD_PCR4 (${!ppv:0:16}...): $c2; not in key policy PCR4 list: $c3; PCR7 == prod, PCR12/13 = 0: $c4; wallet demo 403 kms-denied: $c5 ('$(jq -r .detail <<<"$wd" 2>/dev/null | cut -c1-120)'); no 200 for wallet: $c6; web (unchanged program, same image) 403 kms-denied: $c7"
  else
    wl=$(jq -c 'select(.app == "wallet")' <<<"$dl" 2>/dev/null | head -1); web=$(jq -c 'select(.app == "web")' <<<"$dl" 2>/dev/null | head -1)
    [ "$(jq -r .result <<<"$wl")" = allow ] && [ "$(jq -r .version <<<"$wl")" = $V9 ] || { c7=no; ok=0; }
    [ "$(jq -r .result <<<"$web")" = deny ] && [ "$(jq -r .reason <<<"$web")" = bad-signature ] || { c8=no; ok=0; }
    bi=$(grep -a "$EVID cosign_pub_sha256=" <<<"$ev" | sed 's/.*=//')
    local c9; [ "$bi" = "$(sha "$AP")" ] && c9=yes || { c9=no; ok=0; }
    local c10; [ "$SWAPPED" = 0 ] && [ "$(aws s3 cp --only-show-errors "s3://$B_BUCKET/$REL/current.json" -)" = "$CUR0" ] && c10=yes || { c10=no; ok=0; }
    local c11; grep -q 'B LAB launcher: .*[0-9]' "$STATE/.tamper-b-before" && diff <(sed 's/^.*B instance/B instance/' "$STATE/.tamper-b-before") <(sed 's/^.*B instance/B instance/' "$STATE/.tamper-b-after") && c11=yes || { c11=no; ok=0; }
    rm -f "$STATE/.tamper-b-before" "$STATE/.tamper-b-after"
    DETAIL="tamper AMI ${!av} (prod role, baked cosign_pub_sha256 ${bi:0:12}... == attacker.pub: $c9), attacker-signed wallet $V9 -> launcher wallet allow $V9: $c7, web (CI-signed 1.0.0) deny bad-signature: $c8; console PCR4 0x${pcr4:0:16}... == offline ${S}_TAMPER_PCR4: $c1; != ${S}_PROD_PCR4 (${!ppv:0:16}...): $c2; not in key policy PCR4 list: $c3; PCR7 == prod, PCR12/13 = 0: $c4; wallet demo 403 kms-denied: $c5 ('$(jq -r .detail <<<"$wd" 2>/dev/null | cut -c1-120)'); no 200: $c6; current.json restored to 1.0.0 (read back): $c10; B LAB launcher start time + LAB/PROD instances unchanged: $c11"
  fi
  r=$([ $ok = 1 ] && echo PASS || echo FAIL)
  echo "TIMING run $(( $(t_now) - t0 ))s"
  echo "CASE 7$S $r $DETAIL"
  {
    echo "# case 7 (tampered image) scheme $SCHEME - run $TT"
    echo
    echo "Raw: \`tests/out/$(basename "$RAW")\`; ASG evidence: \`tests/out/asg-$SCHEME-tamper.txt\`; build: \`tests/out/build-$SCHEME-tamper.txt\`, exact variant difference: \`tests/out/build-$SCHEME-tamper.variant.txt\`."
    echo
    echo "| case | image | result | key evidence |"
    echo "|---|---|---|---|"
    echo "| 7$S | $SCHEME tamper (${!av}, temporary ASG $NAME, instance $iid) | $r | ${DETAIL//|/\\|} |"
  } > "$SUM"
  [ $ok = 1 ]
}

ph_cleanup() {
  local av="${S}_TAMPER_AMI" ami
  ami=${!av:-}
  tmp_asg_delete "$NAME"
  state_unset "${S}_TAMPER_IID" "${S}_TAMPER_LT" "${S}_TAMPER_AMI" "${S}_TAMPER_SNAP"
  [[ "$ami" == ami-* ]] && bash "$ROOT/infra/95-prune-amis.sh" "$ami"
  echo "cleanup done (PCR values ${S}_TAMPER_PCR4/7/12 kept in state for the record)"
}

rc=0
for ph in "${PHASES[@]}"; do
  case "$ph" in build|upload|run|cleanup) log "phase $ph"; "ph_$ph" || rc=1 ;; *) die "unknown phase $ph" ;; esac
done
exit $rc
