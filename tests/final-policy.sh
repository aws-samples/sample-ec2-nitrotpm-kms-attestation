#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # shell variables are used by sourced files, remote scripts and heredocs
# Final release-key policies are PROD-only; prove LAB is denied and PROD still released.
#   usage: tests/final-policy.sh [scheme...]   (default: a b)
# Per scheme:
#   1. infra/70-release-key.sh <s> prod   (PCR4 list = <S>_PROD_PCR4 only, Allow principal = the prod role only)
#   2. 60 s propagation wait
#   3. LAB (<S>_LAB_IID, SSM): a request from inside the running app-wallet.service and app-web.service cgroups
#      -> 403 kms-denied (LAB PCR4 and the LAB role are no longer approved)
#   4. PROD (<S>_PROD_IID, no operator channel): reboot-instances through the EC2 API, wait for the evidence block of a
#      NEW boot on the serial console; that boot's demo lines (wallet + web) 200 with the sealed sha256, console PCR4 ==
#      <S>_PROD_PCR4 (B: launcher deploy allow 1.0.0 x2 in that boot)
# Output: tests/out/final-policy-<ts>.txt (raw) and tests/out/final-policy-summary.md.
source "$(dirname "$0")/lib-e2e.sh"
SCHEMES=("$@"); [ ${#SCHEMES[@]} -gt 0 ] || SCHEMES=(a b)
TS=$(date -u +%Y%m%dT%H%M%SZ); RAW="$ROOT/tests/out/final-policy-$TS.txt"; SUM="$ROOT/tests/out/final-policy-summary.md"
mkdir -p "$ROOT/tests/out"; exec > >(tee -a "$RAW") 2>&1
echo "######## final-policy run $TS schemes ${SCHEMES[*]} $(date -u +%FT%TZ) git $(git -C "$ROOT" rev-parse --short HEAD)"
die() { log "FAIL: $*"; exit 1; }
REMOTE_ENV="export AWS_REGION=$REGION AWS_DEFAULT_REGION=$REGION"
ROWS=(); rc=0
# boot_section <iid> <old boot id>: console lines after the old boot's evidence end (all lines if it is not in the buffer)
boot_section() { console_out "$1" | awk -v ev="$EVID" -v b="boot_id=$2" '
  index($0, ev " begin") && index($0, b) {inold=1}
  {lines[++n]=$0} inold && index($0, ev " end") {cut=n; inold=0}
  END {for (i=cut+1; i<=n; i++) print lines[i]}'; }

for s in "${SCHEMES[@]}"; do
  S=$(tr a-z A-Z <<<"$s"); ok=1
  v="${S}_LAB_IID"; LAB=${!v}; v="${S}_PROD_IID"; PROD=${!v}; v="${S}_PROD_PCR4"; PP=${!v}; v="${S}_PROD_AMI"; PA=${!v}
  v="${S}_RELEASE_KEY_ARN"; KEY=${!v}
  SHA_wallet=$(sha_local "$STATE/$s-wallet.txt"); SHA_web=$(sha_local "$STATE/$s-web.txt")
  echo "==== scheme $s: PROD $PROD ($PA, PCR4 $PP), LAB $LAB"
  bash "$ROOT/infra/70-release-key.sh" "$s" prod >/dev/null || die "70-release-key $s prod"
  f=$(ls -t "$ROOT"/tests/out/release-key-$s-*.json | head -1); echo "rendered + applied policy: tests/out/$(basename "$f")"
  pol=$(aws kms get-key-policy --key-id "$KEY" --policy-name default --query Policy --output text) || die get-key-policy
  p4=$(jq -r '.Statement[] | select(.Sid == "DenyDecryptWithoutApprovedPCR4") | .Condition.StringNotEqualsIgnoreCase["kms:RecipientAttestation:NitroTPMPCR4"] | if type == "array" then .[] else . end' <<<"$pol" | tr A-F a-f)
  ro=$(jq -r '.Statement[] | select(.Sid == "AllowAttestedDecryptByInstance") | .Principal.AWS | if type == "array" then .[] else . end' <<<"$pol")
  rd=$(jq -r '.Statement[] | select(.Sid == "DenyDecryptExceptInstanceRole") | .Condition.ArnNotEquals["aws:PrincipalArn"] | if type == "array" then .[] else . end' <<<"$pol")
  echo "applied PCR4 list: $(tr '\n' ' ' <<<"$p4")"; echo "Allow principal(s): $(tr '\n' ' ' <<<"$ro")"; echo "DenyDecryptExceptInstanceRole except: $(tr '\n' ' ' <<<"$rd")"
  [ "$p4" = "$PP" ] && [ "$ro" = "arn:aws:iam::$ACCOUNT:role/$PREFIX-$s-role" ] && [ "$rd" = "$ro" ] && pc=yes || { pc=no; ok=0; }
  sleep 60; echo "propagation wait 60 s done $(date -u +%FT%TZ)"
  out=$(ssm_sh "$LAB" 120 <<'EOF'
echo "LAB PCR4 $(tpm2_pcrread sha384:4 | awk '/4 :/{print $3}')"
echo "WALLET $(req_cgroup app-wallet.service wallet)"
echo "WEB $(req_cgroup app-web.service web)"
EOF
); echo "$out"
  lw=$(grep '^WALLET ' <<<"$out" | sed 's/^WALLET //'); lb=$(grep '^WEB ' <<<"$out" | sed 's/^WEB //')
  [[ "$lw" == 'HTTP 403 {"reason": "kms-denied"'* ]] && [[ "$lb" == 'HTTP 403 {"reason": "kms-denied"'* ]] && lab=yes || { lab=no; ok=0; }
  # PROD: reboot through the EC2 API, read the new boot from the console
  con=$(console_out "$PROD"); ob=$(grep -a "$EVID begin" <<<"$con" | tail -1 | grep -oE 'boot_id=[0-9a-f-]+' | cut -d= -f2)
  echo "PROD boot before reboot: $ob"; t0=$(date +%s)
  aws ec2 reboot-instances --instance-ids "$PROD" || die "reboot $PROD"
  nb=; sec=
  for i in $(seq 1 50); do
    sleep 12; sec=$(boot_section "$PROD" "$ob")
    nb=$(grep -a "$EVID begin" <<<"$sec" | tail -1 | grep -oE 'boot_id=[0-9a-f-]+' | cut -d= -f2)
    [ -n "$nb" ] && [ "$nb" != "$ob" ] && grep -q "$EVID end" <<<"$sec" && break; nb=
  done
  echo "PROD new boot: ${nb:-none} after $(( $(date +%s) - t0 ))s"
  [ -n "$nb" ] || { ok=0; sec=; }
  pcr4=$(grep -a "$EVID     4 : 0x" <<<"$sec" | tail -1 | sed 's/.*0x//' | tr A-F a-f)
  dm=""; for a in wallet web; do
    w="SHA_$a"; l=$(grep -a '"event": "demo"' <<<"$sec" | grep -a "\"secret\": \"$a\"" | tail -1 | sed 's/^.*\]: //'); echo "PROD demo $a: $l"
    [ "$(jq -r .status <<<"$l" 2>/dev/null)" = 200 ] && [ "$(jq -r .sha256 <<<"$l")" = "${!w}" ] && dm="$dm $a=200" || { dm="$dm $a=FAIL"; ok=0; }
  done
  if [ "$s" = b ]; then
    dl=$(grep -a '"event": "deploy"' <<<"$sec" | sed 's/^.*\]: //'); echo "$dl"
    n=$(jq -c 'select(.result == "allow" and .version == "1.0.0")' <<<"$dl" 2>/dev/null | wc -l | tr -d ' '); [ "$n" = 2 ] || ok=0; dm="$dm, deploy allow 1.0.0 $n/2"
  fi
  [ "$pcr4" = "$PP" ] || ok=0
  r=$([ $ok = 1 ] && echo PASS || echo FAIL); [ $ok = 1 ] || rc=1
  d="policy tests/out/$(basename "$f"): PCR4 list == [${S}_PROD_PCR4 ${PP:0:12}...] and role == $PREFIX-$s-role only: $pc; LAB $LAB app-wallet -> $(cut -c1-60 <<<"$lw")..., app-web -> $(cut -c1-60 <<<"$lb")... (kms-denied both: $lab); PROD $PROD rebooted (EC2 API) -> new boot ${nb:0:8}..., console PCR4 == ${S}_PROD_PCR4: $([ "$pcr4" = "$PP" ] && echo yes || echo no), demo$dm"
  echo "FINAL $s $r $d"
  ROWS+=("| $s | $PA | $r | ${d//|/\\|} |")
done
{
  echo "# Final policies (prod-only) - run $TS"
  echo
  echo "Raw: \`tests/out/$(basename "$RAW")\`."
  echo
  echo "| scheme | PROD AMI of record | result | evidence |"; echo "|---|---|---|---|"
  printf '%s\n' "${ROWS[@]}"
} > "$SUM"
exit $rc
