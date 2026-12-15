#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/admin/apply-policies.sh - ADMIN step (run once, with administrator credentials, not on the ops machine).
#   lp/admin/apply-policies.sh <ops-role-name> [--render-only] [--managed|--inline]
# 1. renders lp/policy/{boundary,ops}-policy.json.tpl with PREFIX/REGION/ACCOUNT/VPC/SUBNETS/BUILDER_SUBNET/INSTANCE_TYPE/
#    BUILDER_TYPE from lp/lp.env (LP_ENV overrides) and <ops-role-name> (__OPS_ROLE__, statement ReadOpsSelf); BUILDER_SUBNET
#    and every subnet of SUBNETS must be in VPC (checked with ec2:DescribeSubnets)  (output: lp/policy/rendered/)
#    SCHEME (lp.env, default a) selects the scheme-specific statements (lp/policy/README.md): SCHEME=a renders no S3
#    statement, no sign-key alias and no scheme B instance statement; SCHEME=b none of the scheme A instance statements
# 2. runs `aws accessanalyzer validate-policy --policy-type IDENTITY_POLICY` on every rendered policy; ERROR and
#    SECURITY_WARNING findings stop the script, WARNING / SUGGESTION findings are shown
# 3. (not with --render-only) creates or updates the customer managed policy <PREFIX>-boundary (new default version; non-default
#    versions pruned so that at most 5 exist; it is NOT attached to any role) and installs the ops policy on <ops-role-name>,
#    an EXISTING role (nothing else on it is touched):
#    DEFAULT      customer managed policies <PREFIX>-ops, <PREFIX>-ops-2, ... (6144 characters each; the rendered policy is split
#                 in statement order, Deny statements first), attached to the role. IAM quota 'Managed policies per role'
#                 (L-0DA4ABF3): default 20, adjustable to 25; older accounts may still have 10. The script reads the applied
#                 quota (Service Quotas) and counts the role's attached policies; it stops with a clear message if they
#                 would not fit (quota unreadable: stops above 20, warns above 10). A stale <PREFIX>-ops-N that is no
#                 longer needed is detached and deleted.
#    --inline     ONE inline role policy <PREFIX>-ops instead. IAM allows 10240 characters for ALL inline policies of a role
#                 together; the script counts the other inline policies of the role and stops BEFORE writing anything, with a
#                 message that says how many characters are missing, if it does not fit.
#    Re-running is idempotent. A get/list call that fails for any reason other than NoSuchEntity stops the script.
set -euo pipefail
source "$(dirname "$0")/../lib-lp.sh"
usage() { sed -n '4,/^set -/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2; }
ROLE=""; RENDER_ONLY=0; MANAGED=1
while [ $# -gt 0 ]; do
  case "$1" in
    --render-only) RENDER_ONLY=1; shift ;;
    --inline) MANAGED=0; shift ;;
    --managed) MANAGED=1; shift ;;   # default; accepted for old command lines
    -h|--help) usage ;;
    -*) echo "unknown option $1" >&2; usage ;;
    *) [ -z "$ROLE" ] || usage; ROLE="$1"; shift ;;
  esac
done
[ -n "$ROLE" ] || usage
[[ "$ROLE" =~ ^[A-Za-z0-9+=,.@_-]{1,64}$ ]] || lp_fatal "'$ROLE' is not an IAM role NAME (letters, digits, +=,.@_-; at most 64; no path, no ARN)"
# shellcheck disable=SC2034  # read by lp_render (lp/lib-lp.sh)
LP_OPS_ROLE="$ROLE"   # rendered into the ops policy (__OPS_ROLE__, statement ReadOpsSelf: the role may read / simulate itself)
command -v jq >/dev/null || lp_fatal "jq is required"
command -v aws >/dev/null || lp_fatal "aws CLI is required"
lp_load_env
OUT="$LP_DIR/policy/rendered"; mkdir -p "$OUT"; rm -f "$OUT"/*.json "$OUT"/*.txt
INLINE_LIMIT=10240    # all inline policies of one role together
size_of() { tr -d ' \t\r\n' < "$1" | wc -c | tr -d ' '; }

# ---- 0. the subnets written into the policy must be in VPC (the policy allows instances only there) ------------
for sn in $BUILDER_SUBNET $SUBNETS; do
  SN_VPC=$(aws ec2 describe-subnets --subnet-ids "$sn" --query 'Subnets[0].VpcId' --output text 2>&1) \
    || lp_fatal "cannot read subnet $sn (ec2:DescribeSubnets): $SN_VPC"
  [ "$SN_VPC" = "$VPC" ] || lp_fatal "subnet $sn is in $SN_VPC, not in VPC $VPC (lp.env)"
done
echo "VPC $VPC, build host subnet $BUILDER_SUBNET, instance subnets $SUBNETS, types $BUILDER_TYPE / $INSTANCE_TYPE"

# ---- 1. render ---------------------------------------------------------------------------------------------
lp_render "$LP_DIR/policy/boundary-policy.json.tpl" "$OUT/$PREFIX-boundary.json"
lp_render "$LP_DIR/policy/ops-policy.json.tpl" "$OUT/ops-full.json"
jq -e . "$OUT/$PREFIX-boundary.json" >/dev/null || lp_fatal "rendered boundary is not valid JSON"
jq -e . "$OUT/ops-full.json" >/dev/null || lp_fatal "rendered ops policy is not valid JSON"
! grep -q '__[A-Z_]*__' "$OUT/$PREFIX-boundary.json" "$OUT/ops-full.json" || lp_fatal "placeholder left in a rendered policy"
! grep -qE '"LpScheme"|"\[[ab]\]' "$OUT/$PREFIX-boundary.json" "$OUT/ops-full.json" || lp_fatal "scheme marker left in a rendered policy"
echo "SCHEME=$SCHEME: $([ "$SCHEME" = a ] && echo 'scheme A statements only (no S3, no sign-key alias, no scheme B instance role grants)' || echo 'scheme B statements (S3 bucket / releases, sign-key alias, scheme B instance role grants)')"
# BUILDER_SUBNET is usually one of SUBNETS: drop duplicate ARNs inside a Resource list (validate-policy REDUNDANT_RESOURCE)
lp_ops_dedup < "$OUT/ops-full.json" > "$OUT/.t" && mv "$OUT/.t" "$OUT/ops-full.json"
PARTS=""
if [ "$MANAGED" = 0 ]; then
  # --inline: ONE document, installed as the inline role policy <PREFIX>-ops
  jq . "$OUT/ops-full.json" > "$OUT/$PREFIX-ops.json"; PARTS=" $PREFIX-ops"
else
  # split ops-full.json into parts of at most LP_OPS_SPLIT_LIMIT characters (statement order is kept; lp_ops_split, also
  # used by lp/00-env-check.sh)
  PARTS_L=$(lp_ops_split "$OUT" < "$OUT/ops-full.json")
  for p in $PARTS_L; do PARTS="$PARTS $p"; done
fi
rm -f "$OUT/ops-full.json"
POLICIES="$PREFIX-boundary$PARTS"
for p in $POLICIES; do
  s=$(size_of "$OUT/$p.json"); lim=6144; kind="managed policy"
  if [ "$MANAGED" = 0 ] && [ "$p" = "$PREFIX-ops" ]; then lim=$INLINE_LIMIT; kind="inline policy"; fi
  echo "rendered $OUT/$p.json ($s of $lim characters, $(jq '.Statement | length' "$OUT/$p.json") statements, $kind)"
  [ "$s" -le "$lim" ] || lp_fatal "$p is $s characters; a $kind may hold $lim$([ "$MANAGED" = 0 ] && [ "$p" = "$PREFIX-ops" ] && echo ' (the ops policy does not fit into the inline limit: run without --inline, i.e. as customer managed policies)')"
done

# ---- 2. validate -------------------------------------------------------------------------------------------
FAILED=0
for p in $POLICIES; do
  res=$(aws accessanalyzer validate-policy --policy-type IDENTITY_POLICY --policy-document "file://$OUT/$p.json" --output json) \
    || lp_fatal "validate-policy call failed for $p (needs access-analyzer:ValidatePolicy)"
  echo "$res" > "$OUT/$p.validate.json.txt"
  cnt() { jq --arg t "$1" '[.findings[] | select(.findingType == $t)] | length' <<< "$res"; }
  echo "validate-policy $p: ERROR=$(cnt ERROR) SECURITY_WARNING=$(cnt SECURITY_WARNING) WARNING=$(cnt WARNING) SUGGESTION=$(cnt SUGGESTION)"
  jq -r '.findings[] | "  [\(.findingType)] \(.issueCode): \(.findingDetails) (\(.locations[0].path // [] | map(tostring) | join("/")))"' <<< "$res"
  if [ "$(cnt ERROR)" != 0 ] || [ "$(cnt SECURITY_WARNING)" != 0 ]; then FAILED=1; fi
done
[ "$FAILED" = 0 ] || lp_fatal "validate-policy reported ERROR / SECURITY_WARNING findings (see above)"
echo "validate-policy: no ERROR / SECURITY_WARNING findings"
if [ "$RENDER_ONLY" = 1 ]; then echo "render-only: nothing changed in IAM"; exit 0; fi

# ---- 3. create / update / attach --------------------------------------------------------------------------
CALLER_ACCT=$(aws sts get-caller-identity --query Account --output text)
[ "$CALLER_ACCT" = "$ACCOUNT" ] || lp_fatal "credentials are for account $CALLER_ACCT, lp.env says $ACCOUNT"
# iam_get <var> <aws iam get-/list- command...>: stdout in <var>; "" if NoSuchEntity; any other error stops the script
iam_get() {
  local __v="$1" __o __rc=0; shift
  __o=$("$@" 2>&1) || __rc=$?
  if [ "$__rc" -ne 0 ]; then
    if grep -q 'NoSuchEntity' <<< "$__o"; then __o=""; else lp_fatal "$* -> $(tr '\n' ' ' <<< "$__o" | cut -c1-300)"; fi
  fi
  printf -v "$__v" '%s' "$__o"
}
iam_get rolearn aws iam get-role --role-name "$ROLE" --query Role.Arn --output text
[ -n "$rolearn" ] || lp_fatal "ops role '$ROLE' not found"

# apply_managed <policy-name> <attach 0|1>
apply_managed() {
  local p="$1" att="$2" arn="arn:aws:iam::$ACCOUNT:policy/$1" got dv cur old v attached
  iam_get got aws iam get-policy --policy-arn "$arn" --query Policy.DefaultVersionId --output text
  if [ -n "$got" ]; then
    dv="$got"
    cur=$(aws iam get-policy-version --policy-arn "$arn" --version-id "$dv" --query PolicyVersion.Document --output json | jq -S -c .)
    if [ "$cur" = "$(jq -S -c . "$OUT/$p.json")" ]; then echo "policy $p: unchanged"
    else
      # at most 5 versions: delete the oldest non-default ones until there are 4, then add the new default version
      while [ "$(aws iam list-policy-versions --policy-arn "$arn" --query 'length(Versions)' --output text)" -ge 5 ]; do
        old=$(aws iam list-policy-versions --policy-arn "$arn" --query 'sort_by(Versions[?IsDefaultVersion==`false`], &CreateDate)[0].VersionId' --output text)
        aws iam delete-policy-version --policy-arn "$arn" --version-id "$old"; echo "policy $p: pruned old version $old"
      done
      v=$(aws iam create-policy-version --policy-arn "$arn" --policy-document "file://$OUT/$p.json" --set-as-default \
            --query PolicyVersion.VersionId --output text)
      echo "policy $p: new default version $v"
    fi
  else
    aws iam create-policy --policy-name "$p" --policy-document "file://$OUT/$p.json" --tags "Key=Project,Value=$PREFIX" \
      --description "$PREFIX least-privilege policy: $p" --query Policy.Arn --output text | sed "s|^|policy $p: created |"
  fi
  [ "$att" = 1 ] || return 0
  attached=$(aws iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[].PolicyArn' --output text | tr '\t' '\n')
  if grep -qx "$arn" <<< "$attached"; then echo "policy $p: already attached to $ROLE"
  else aws iam attach-role-policy --role-name "$ROLE" --policy-arn "$arn"; echo "policy $p: attached to $ROLE"; fi
}

if [ "$MANAGED" = 0 ]; then
  # inline mode (checked BEFORE anything is written): the sum of all inline policies of the role must fit into 10240 characters
  iam_get names aws iam list-role-policies --role-name "$ROLE" --query PolicyNames --output text
  other=0
  # shellcheck disable=SC2154  # assigned by iam_get (printf -v)
  for n in $(tr '\t' '\n' <<< "$names" | grep -vx "$PREFIX-ops" || true); do
    iam_get doc aws iam get-role-policy --role-name "$ROLE" --policy-name "$n" --query PolicyDocument --output json
    # shellcheck disable=SC2154  # assigned by iam_get (printf -v)
    other=$((other + $(printf '%s' "$doc" | tr -d ' \t\r\n' | wc -c | tr -d ' ')))
  done
  mine=$(size_of "$OUT/$PREFIX-ops.json")
  if [ $((other + mine)) -gt "$INLINE_LIMIT" ]; then
    lp_fatal "inline policy $PREFIX-ops ($mine characters) + the other inline policies of $ROLE ($other characters) = $((other + mine)) > $INLINE_LIMIT, the IAM limit for all inline policies of one role. Run without --inline (customer managed policies, 6144 characters each, the default) or remove an inline policy of the role."
  fi
fi
if [ "$MANAGED" = 1 ]; then
  # managed mode (checked BEFORE anything is written): the applied quota 'Managed policies per role' (lp_mp_quota); when it
  # cannot be read: default 20 (stop above it), older accounts may have 10 (warn above it)
  iam_get attached_now aws iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[].PolicyName' --output text
  new_n=0
  # shellcheck disable=SC2154  # assigned by iam_get (printf -v)
  for p in $PARTS; do tr '\t' '\n' <<< "$attached_now" | grep -qx "$p" || new_n=$((new_n + 1)); done
  have_n=$(tr '\t' '\n' <<< "$attached_now" | grep -c . || true)
  quota=$(lp_mp_quota); lim=${quota:-20}
  if [ $((have_n + new_n)) -gt "$lim" ]; then
    lp_fatal "role $ROLE has $have_n managed policies attached and needs $new_n more ($PARTS): over the IAM quota of $lim managed policies per role ($([ -n "$quota" ] && echo "applied quota of this account" || echo "default; the applied quota could not be read")). Raise the quota (Service Quotas, us-east-1: 'Managed policies per role', L-0DA4ABF3, up to 25) or detach a policy that is not needed."
  fi
  if [ -z "$quota" ] && [ $((have_n + new_n)) -gt 10 ]; then
    echo "WARN: cannot read the quota 'Managed policies per role' (servicequotas:GetServiceQuota); role $ROLE will have $((have_n + new_n)) managed policies: fine with the default of 20, but older accounts may still have 10 (check: aws service-quotas get-service-quota --service-code iam --quota-code L-0DA4ABF3 --region us-east-1)"
  fi
  echo "managed policies on $ROLE: $have_n attached + $new_n to add, quota ${quota:-unknown (assumed 20)}"
fi
apply_managed "$PREFIX-boundary" 0
if [ "$MANAGED" = 1 ]; then
  for p in $PARTS; do apply_managed "$p" 1; done
  # stale parts: <PREFIX>-ops-N (N >= 2) that are not in $PARTS any more -> detach from the role, delete if used nowhere else
  for stale in $(aws iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[].PolicyName' --output text | tr '\t' '\n' \
                 | grep -E "^$PREFIX-ops-[0-9]+$" || true); do
    case " $PARTS " in *" $stale "*) continue ;; esac
    sarn="arn:aws:iam::$ACCOUNT:policy/$stale"
    aws iam detach-role-policy --role-name "$ROLE" --policy-arn "$sarn"; echo "policy $stale: no longer needed, detached from $ROLE"
    others=$(aws iam list-entities-for-policy --policy-arn "$sarn" --query 'length(PolicyRoles) + length(PolicyUsers) + length(PolicyGroups)' --output text)
    if [ "$others" = 0 ]; then
      for v in $(aws iam list-policy-versions --policy-arn "$sarn" --query 'Versions[?IsDefaultVersion==`false`].VersionId' --output text); do
        aws iam delete-policy-version --policy-arn "$sarn" --version-id "$v"
      done
      aws iam delete-policy --policy-arn "$sarn"; echo "policy $stale: deleted"
    else echo "policy $stale: still attached to $others other entity(ies); detached from $ROLE only"; fi
  done
  iam_get inl aws iam list-role-policies --role-name "$ROLE" --query "PolicyNames[?@=='$PREFIX-ops']" --output text
  [ -z "$inl" ] || echo "NOTE: $ROLE still has the inline policy $PREFIX-ops from the --inline mode; remove it when the managed policies work: aws iam delete-role-policy --role-name $ROLE --policy-name $PREFIX-ops"
else
  iam_get cur aws iam get-role-policy --role-name "$ROLE" --policy-name "$PREFIX-ops" --query PolicyDocument --output json
  if [ -n "$cur" ] && [ "$(jq -S -c . <<< "$cur")" = "$(jq -S -c . "$OUT/$PREFIX-ops.json")" ]; then echo "inline policy $PREFIX-ops on $ROLE: unchanged ($mine + $other other = $((mine + other)) of $INLINE_LIMIT characters)"
  else
    aws iam put-role-policy --role-name "$ROLE" --policy-name "$PREFIX-ops" --policy-document "file://$OUT/$PREFIX-ops.json"
    echo "inline policy $PREFIX-ops on $ROLE: $([ -n "$cur" ] && echo updated || echo created) ($mine + $other other = $((mine + other)) of $INLINE_LIMIT characters)"
  fi
  att=$(aws iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[].PolicyName' --output text | tr '\t' '\n' | grep -E "^$PREFIX-ops(-[0-9]+)?$" || true)
  [ -z "$att" ] || echo "NOTE: $ROLE also has the managed ops policy(ies) $(echo $att) from the managed mode; detach them when the inline policy works (same permissions, no harm meanwhile)"
fi
echo "done. The boundary $PREFIX-boundary is NOT attached to any role: the ops machine passes it to every role it creates."
