#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # shell variables are used by sourced files, remote scripts and heredocs
# Case 12: instance-type smoke test of the PROD images.   usage: tests/matrix.sh [<scheme>:<type> ...]
#   default: a:c8a.large a:m8i.large b:c8a.large b:m8i.large      MATRIX_TS=<ts> continues a run (results appended)
# For each pair: a temporary ASG $PREFIX-<s>-mx-<family> (infra/60-asg.sh with PROFILE=prod, state <S>_MX_<FAMILY>_AMI/SNAP
# = <S>_PROD_AMI/SNAP of record) on <type>; from its serial console: PCR4/7/12/13 equal to the values of the m8a.large
# PROD instance of record (<S>_PROD_IID, its latest console evidence block) and PCR4 == offline <S>_PROD_PCR4; demo
# wallet + web 200 with the sealed sha256 (B: launcher deploy allow 1.0.0 x2). PCR0 (firmware) recorded, not compared.
# Then the ASG + launch template are deleted and the temporary state variables removed.
# Case 3 is NOT part of this smoke test: prod images have no operator channel (in-instance cases run on LAB).
# Output: tests/out/matrix-<ts>.txt (raw), tests/out/matrix-<ts>.results (TSV), tests/out/instance-type-matrix.md.
source "$(dirname "$0")/lib-e2e.sh"
PAIRS=("$@"); [ ${#PAIRS[@]} -gt 0 ] || PAIRS=(a:c8a.large a:m8i.large b:c8a.large b:m8i.large)
MATRIX_TS=${MATRIX_TS:-$(date -u +%Y%m%dT%H%M%SZ)}
RAW="$ROOT/tests/out/matrix-$MATRIX_TS.txt"; RES="$ROOT/tests/out/matrix-$MATRIX_TS.results"; MD="$ROOT/tests/out/instance-type-matrix.md"
mkdir -p "$ROOT/tests/out"; exec > >(tee -a "$RAW") 2>&1
echo "######## matrix run $MATRIX_TS pairs ${PAIRS[*]} $(date -u +%FT%TZ) git $(git -C "$ROOT" rev-parse --short HEAD)"
die() { log "FAIL: $*"; exit 1; }
Z96=$(printf '0%.0s' $(seq 1 96))
# pcrs <console text>: "p0 p4 p7 p12 p13" (lower-case hex) of the last complete evidence block
pcrs() { awk -v ev="$EVID" 'index($0, ev " begin") {on=1; buf=""} on {buf = buf $0 "\n"} on && index($0, ev " end") {last=buf; on=0} END {printf "%s", last}' <<<"$1" \
  | awk -v ev="$EVID" '$0 ~ (ev " +(0|4|7|12|13) ?: 0x") {sub(/.*0x/, ""); printf "%s ", tolower($0)} END {print ""}'; }

one() {
  local s=$1 type=$2 S fam V var asg iid ref got con dl n ok=1 a l want t0 r detail mode
  S=$(tr a-z A-Z <<<"$s"); fam=${type%%.*}; var="mx-$fam"; V="MX_$(tr a-z A-Z <<<"$fam")"; asg="$PREFIX-$s-$var"
  t0=$(date +%s)
  local pa="${S}_PROD_AMI" ps="${S}_PROD_SNAP" pi="${S}_PROD_IID" pp="${S}_PROD_PCR4"
  local refcon; refcon=$(console_out "${!pi}"); ref=$(pcrs "$refcon")
  read -r R0 R4 R7 R12 R13 <<<"$ref"
  echo "== $s $type: reference m8a.large PROD instance ${!pi} (${!pa}) console PCR0/4/7/12/13: $ref"
  [ "$R4" = "${!pp}" ] || die "reference instance PCR4 $R4 != ${S}_PROD_PCR4 ${!pp}"
  [ "$(aws ec2 describe-instances --instance-ids "${!pi}" --query 'Reservations[0].Instances[0].[InstanceType,ImageId]' --output text)" = "$(printf '%s\t%s' "$INSTANCE_TYPE" "${!pa}")" ] \
    || die "reference ${!pi} is not $INSTANCE_TYPE on ${!pa}"
  state_set "${S}_${V}_AMI" "${!pa}"; state_set "${S}_${V}_SNAP" "${!ps}"
  if ! PROFILE=prod bash "$ROOT/infra/60-asg.sh" "$s" "$var" "$type"; then
    echo "60-asg failed"; ok=0
  fi
  load_config; local iv="${S}_${V}_IID"; iid=${!iv:-}
  if [ $ok = 1 ]; then
    for i in $(seq 1 30); do
      con=$(console_out "$iid")
      [ "$(grep -a '"event": "demo"' <<<"$con" | grep -a '"status": 200' | grep -acE '"secret": "(wallet|web)"')" -ge 2 ] && grep -q "$EVID end" <<<"$con" && break
      sleep 10
    done
    got=$(pcrs "$con"); read -r G0 G4 G7 G12 G13 <<<"$got"
    echo "matrix instance $iid ($type) console PCR0/4/7/12/13: $got"
    grep -aE "$EVID (begin|git=)" <<<"$con"
    [ "$G4" = "$R4" ] && [ "$G7" = "$R7" ] && [ "$G12" = "$R12" ] && [ "$G13" = "$R13" ] && [ "$G12" = "$Z96" ] || ok=0
    local dm=""
    for a in wallet web; do
      want="SHA_$a"; l=$(grep -a '"event": "demo"' <<<"$con" | grep -a "\"secret\": \"$a\"" | grep -a '"status": 200' | tail -1 | sed 's/^.*\]: //')
      echo "demo $a: $l"
      [ "$(jq -r .sha256 <<<"$l" 2>/dev/null)" = "${!want}" ] && dm="$dm $a=200" || { dm="$dm $a=FAIL"; ok=0; }
    done
    local first; first=$(grep -a '"event": "demo"' <<<"$con" | head -2 | sed 's/^.*\]: //' | jq -r .status 2>/dev/null | tr '\n' '/')
    if [ "$s" = b ]; then
      dl=$(grep -a '"event": "deploy"' <<<"$con" | sed 's/^.*\]: //'); echo "$dl"
      n=$(jq -c 'select(.result == "allow" and .version == "1.0.0")' <<<"$dl" 2>/dev/null | wc -l | tr -d ' ')
      [ "$n" = 2 ] || ok=0; dm="$dm, deploy allow 1.0.0 $n/2"
    fi
    local az; az=$(aws ec2 describe-instances --instance-ids "$iid" --query 'Reservations[0].Instances[0].[InstanceType,Placement.AvailabilityZone]' --output text | tr '\t' ' ')
    detail="instance $iid ($az); PCR4 ${G4:0:12}... PCR7 ${G7:0:12}... PCR12 ${G12:0:8}... PCR13 ${G13:0:8}... == m8a: $([ "$G4" = "$R4" ] && [ "$G7" = "$R7" ] && [ "$G12" = "$R12" ] && [ "$G13" = "$R13" ] && echo yes || echo no); PCR0 ${G0:0:12}... (m8a ${R0:0:12}..., $([ "$G0" = "$R0" ] && echo same || echo differs)); demo$dm (first attempts $first)"
  else detail="60-asg failed (see tests/out/asg-$s-$var.txt)"; fi
  tmp_asg_delete "$asg" || ok=0
  state_unset "${S}_${V}_AMI" "${S}_${V}_SNAP" "${S}_${V}_IID" "${S}_${V}_LT"
  r=$([ $ok = 1 ] && echo PASS || echo FAIL)
  echo "MATRIX $s $type $r $detail ($(( $(date +%s) - t0 ))s)"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%ss\n' "$s" "$type" "${!pa}" "$r" "$G4" "$G7" "$G12" "$G13" "$detail" "$(( $(date +%s) - t0 ))" >> "$RES"
  [ $ok = 1 ]
}

rc=0
for pr in "${PAIRS[@]}"; do
  s=${pr%%:*}; type=${pr#*:}
  case "$s" in a|b) ;; *) die "bad pair $pr" ;; esac
  S=$(tr a-z A-Z <<<"$s")
  SHA_wallet=$(sha_local "$STATE/$s-wallet.txt"); SHA_web=$(sha_local "$STATE/$s-web.txt")
  one "$s" "$type" || rc=1
done

{
  echo "# case 12 - instance-type matrix (PROD images) - run $MATRIX_TS"
  echo
  echo "Raw: \`tests/out/$(basename "$RAW")\`, results \`tests/out/$(basename "$RES")\`; per-instance evidence \`tests/out/asg-<s>-mx-<family>.txt\`."
  echo "Reference: the m8a.large PROD instance of record of each scheme (console evidence of its latest boot) and the offline <S>_PROD_PCR4."
  echo "Case 3 is not part of this smoke test (prod images have no operator channel; in-instance cases run on LAB)."
  echo
  echo "| scheme | type | AMI (prod of record) | result | PCR4 / PCR7 / PCR12 / PCR13 == m8a | detail | duration |"
  echo "|---|---|---|---|---|---|---|"
  for s in a b; do
    S=$(tr a-z A-Z <<<"$s"); v="${S}_PROD_IID"; ref=$(pcrs "$(console_out "${!v}")"); read -r R0 R4 R7 R12 R13 <<<"$ref"; v2="${S}_PROD_AMI"
    echo "| $s | $INSTANCE_TYPE (reference) | ${!v2} | - | PCR4 ${R4:0:16}... / PCR7 ${R7:0:16}... / PCR12 ${R12:0:8}... / PCR13 ${R13:0:8}... | instance ${!v} (PCR0 ${R0:0:12}...) | - |"
  done
  awk -F'\t' '{k=$1 FS $2; last[k]=$0; if (!(k in seen)) {seen[k]=1; o[++n]=k}} END {for (i=1;i<=n;i++) print last[o[i]]}' "$RES" \
    | awk -F'\t' '{gsub(/\|/, "\\|", $9); printf "| %s | %s | %s | %s | %s... / %s... / %s... / %s... | %s | %s |\n", $1, $2, $3, $4, substr($5,1,16), substr($6,1,16), substr($7,1,8), substr($8,1,8), $9, $10}'
} > "$MD"
echo "summary $MD"
exit $rc
