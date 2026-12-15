#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Attested release-key policy (LOCAL).  usage: infra/70-release-key.sh <scheme a|b> [variant...]   (default: prod)
# Renders infra/policies/release-key-policy.json.tpl and put-key-policy's it on <S>_RELEASE_KEY_ARN
# (infra/50-kms.sh release <s>):
#   PCR4 list  = <S>_<V>_PCR4 of every variant named + optional space-separated $EXTRA_PCR4
#   PCR12 list = <S>_<V>_PCR12 of the same variants (each must be 96 zeros: nothing extends PCR12 in this image)
#   PCR13      = 96 zeros (nitro-tpm-pcr-compute does not output PCR13; nothing extends it in this image)
#   role(s)    = <S>_ROLE_ARN, plus <S>_LAB_ROLE_ARN when a lab* variant is named
#                (ROLE_ARNS="<arn>..." instead: exactly these role ARNs; lp/10-deploy.sh, one instance role per deployment,
#                plus the role of the old image while an image change is rolled out)
#   VPC        = $VPC (aws:Ec2InstanceSourceVpc)
# Prints Sid + Condition of the applied policy. Only after put-key-policy succeeded AND get-key-policy returns the same
# document (jq -S normalised, string lists as sets) is the rendered policy written to tests/out/release-key-<s>-<UTC timestamp>.json.
# Root keeps kms:* (the lockout safety check is never bypassed).
source "$(dirname "$0")/lib.sh"
SCHEME=${1:-}; shift || true
case "$SCHEME" in a|b) ;; *) die "usage: $0 <scheme a|b> [variant...]" ;; esac
S=$(tr a-z A-Z <<<"$SCHEME"); VARS=("$@"); [ ${#VARS[@]} -gt 0 ] || VARS=(prod)
KEYVAR="${S}_RELEASE_KEY_ARN"; KEY="${!KEYVAR:-}"; [ -n "$KEY" ] || die "$KEYVAR not in state (run infra/50-kms.sh release $SCHEME)"
if [ -n "${ROLE_ARNS:-}" ]; then
  read -r -a ROLES <<<"$ROLE_ARNS"
  for r in "${ROLES[@]}"; do [[ "$r" =~ ^arn:aws:iam::$ACCOUNT:role/$PREFIX-[a-z0-9-]+$ ]] || die "ROLE_ARNS: '$r' is not a role ARN $PREFIX-* of account $ACCOUNT"; done
else
  RV="${S}_ROLE_ARN"; [ -n "${!RV:-}" ] || die "$RV not in state (run infra/40-iam.sh)"
  ROLES=("${!RV}")
fi
PCR4=(); PCR12=(); Z=$(printf '0%.0s' $(seq 1 96))
for v in "${VARS[@]}"; do
  V=$(tr a-z- A-Z_ <<<"$v"); p4="${S}_${V}_PCR4"; p12="${S}_${V}_PCR12"
  [[ "${!p4:-}" =~ ^[0-9a-f]{96}$ ]] || die "$p4 not in state or not sha384 hex (run infra/20-build.sh $SCHEME <profile> $v)"
  [ "${!p12:-}" = "$Z" ] || die "$p12 is not 96 zeros (${!p12:-unset}); this policy requires PCR12 = 0"
  PCR4+=("${!p4}"); PCR12+=("${!p12}")
  if [[ "$v" == lab* ]] && [ -z "${ROLE_ARNS:-}" ]; then
    LV="${S}_LAB_ROLE_ARN"; [ -n "${!LV:-}" ] || die "$LV not in state (run infra/40-iam.sh)"
    ROLES+=("${!LV}")
  fi
done
for e in ${EXTRA_PCR4:-}; do [[ "$e" =~ ^[0-9a-f]{96}$ ]] || die "EXTRA_PCR4 value is not sha384 hex: $e"; PCR4+=("$e"); done
uniq_json() { printf '%s\n' "$@" | awk '!seen[$0]++' | jq -R . | jq -cs .; }
P4=$(uniq_json "${PCR4[@]}"); P12=$(uniq_json "${PCR12[@]}"); P13=$(uniq_json "$Z"); RJ=$(uniq_json "${ROLES[@]}")
require_project_tag "$KEY" kms
OP=$(operator_arn); log "operator principal: $OP"   # infra/lib.sh: IAM user ARN, or the assumed role's ARN incl. its path
mkdir -p "$EVD"; OUT="$EVD/release-key-$SCHEME-$(date -u +%Y%m%dT%H%M%SZ).json"
trap 'rm -f "$OUT.tmp"' EXIT   # set before rendering: a failed render leaves no tmp file behind
sed -e "s|__ACCOUNT__|$ACCOUNT|g" -e "s|__OPERATOR_ARN__|$OP|g" -e "s|__ROLE_ARN__|$RJ|g" -e "s|__VPC__|$VPC|g" \
    -e "s|__PCR4_LIST__|$P4|g" -e "s|__PCR12_LIST__|$P12|g" -e "s|__PCR13_LIST__|$P13|g" \
    "$ROOT/infra/policies/release-key-policy.json.tpl" | jq . > "$OUT.tmp" || die "rendered policy is not valid JSON"
! grep -qE '__[A-Z0-9_]+__' "$OUT.tmp" || die "placeholder left in the rendered policy"
aws kms put-key-policy --key-id "$KEY" --policy-name default --policy "file://$OUT.tmp" || die "put-key-policy failed on $KEY"
APPLIED=$(aws kms get-key-policy --key-id "$KEY" --policy-name default --query Policy --output text) \
  || die "get-key-policy failed on $KEY"
# normalised: jq -S (key order); KMS stores ["x"] as "x" and may reorder value lists (e.g. principal ARNs), both
# without changing the policy's meaning -> string arrays are sorted and single-element arrays compared as scalars
# walk/1 is defined here: jq 1.5 (Amazon Linux 2 default) has no builtin walk, and a jq error must never turn into an
# empty == empty "match" (both sides are checked for a non-empty result first)
NORM='def walk(f): . as $in | if type == "object" then reduce keys_unsorted[] as $k ({}; . + {($k): ($in[$k] | walk(f))}) | f
  elif type == "array" then map(walk(f)) | f else f end;
walk(if type == "array" and all(.[]; type == "string") then (sort | if length == 1 then .[0] else . end) else . end)'
N_R=$(jq -S "$NORM" "$OUT.tmp") && [ -n "$N_R" ] || die "cannot normalise the rendered key policy with jq ($(jq --version 2>&1))"
N_A=$(jq -S "$NORM" <<<"$APPLIED") && [ -n "$N_A" ] || die "cannot normalise the applied key policy with jq ($(jq --version 2>&1))"
diff <(printf '%s\n' "$N_R") <(printf '%s\n' "$N_A") >&2 \
  || die "applied key policy on $KEY differs from the rendered one (diff above: < rendered, > applied)"
mv "$OUT.tmp" "$OUT"
log "put-key-policy on $KEY (scheme $SCHEME, variants ${VARS[*]}, roles $RJ), verified by get-key-policy; rendered policy $OUT"
jq -c '.Statement[] | {Sid, Condition}' <<<"$APPLIED"
