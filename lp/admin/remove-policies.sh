#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/admin/remove-policies.sh <ops-role-name> [--yes]
# Undo lp/admin/apply-policies.sh (admin, run with admin credentials):
#   1. detach <PREFIX>-ops, <PREFIX>-ops-2, <PREFIX>-ops-3 (if attached) from the ops role and delete an inline <PREFIX>-ops (if any);
#   2. delete those managed policies (non-default versions first);
#   3. delete <PREFIX>-boundary, but only when no entity uses it as a permissions boundary (run lp/90-cleanup.sh --yes
#      first: it deletes the roles <PREFIX>-builder-role and <PREFIX>-<s>[-lab]-role).
# Without --yes it only prints what it would do. Reads PREFIX / ACCOUNT / REGION from lp/lp.env (LP_ENV overrides).
set -euo pipefail
ROLE="${1:-}"; YES=0; [ "${2:-}" = --yes ] && YES=1
[ -n "$ROLE" ] || { sed -n '4,11p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
source "$(dirname "$0")/../lib-lp.sh"
lp_load_env   # PREFIX (default nitrotpmec2) / ACCOUNT / REGION, validated; exports AWS_REGION
run() { if [ $YES = 1 ]; then echo "+ $*"; "$@"; else echo "WOULD $*"; fi; }
arn() { echo "arn:aws:iam::$ACCOUNT:policy/$1"; }
# iam_get <var> <aws iam get-/list- command...>: stdout in <var>; "" if NoSuchEntity; any other error (AccessDenied,
# throttling, ...) stops the script (same helper as apply-policies.sh: an error must never read as "does not exist")
iam_get() {
  local __v="$1" __o __rc=0; shift
  __o=$("$@" 2>&1) || __rc=$?
  if [ "$__rc" -ne 0 ]; then
    if grep -q 'NoSuchEntity' <<< "$__o"; then __o=""; else lp_fatal "$* -> $(tr '\n' ' ' <<< "$__o" | cut -c1-300)"; fi
  fi
  printf -v "$__v" '%s' "$__o"
}

echo "== 1. ops role $ROLE"
iam_get rolearn aws iam get-role --role-name "$ROLE" --query Role.Arn --output text
# shellcheck disable=SC2154  # assigned by iam_get (printf -v)
if [ -z "$rolearn" ]; then echo "  role $ROLE does not exist"
else
  iam_get attached aws iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[].PolicyName' --output text
  for p in "$PREFIX-ops" "$PREFIX-ops-2" "$PREFIX-ops-3"; do
    # shellcheck disable=SC2154  # assigned by iam_get (printf -v)
    if tr '\t' '\n' <<<"$attached" | grep -qx "$p"; then run aws iam detach-role-policy --role-name "$ROLE" --policy-arn "$(arn "$p")"
    else echo "  $p not attached"; fi
  done
  iam_get inline aws iam list-role-policies --role-name "$ROLE" --query PolicyNames --output text
  # shellcheck disable=SC2154  # assigned by iam_get (printf -v)
  if tr '\t' '\n' <<<"$inline" | grep -qx "$PREFIX-ops"; then
    run aws iam delete-role-policy --role-name "$ROLE" --policy-name "$PREFIX-ops"
  else echo "  no inline $PREFIX-ops"; fi
fi

echo "== 2/3. managed policies"
for p in "$PREFIX-ops" "$PREFIX-ops-2" "$PREFIX-ops-3" "$PREFIX-boundary"; do
  a=$(arn "$p")
  iam_get att aws iam get-policy --policy-arn "$a" --query Policy.AttachmentCount --output text
  # shellcheck disable=SC2154  # assigned by iam_get (printf -v)
  [ -n "$att" ] || { echo "  $p does not exist"; continue; }
  if [ "$p" = "$PREFIX-boundary" ]; then
    iam_get used aws iam list-entities-for-policy --policy-arn "$a" --policy-usage-filter PermissionsBoundary \
             --query 'length(PolicyRoles)' --output text
    # shellcheck disable=SC2154  # assigned by iam_get (printf -v)
    if [ "$used" != 0 ]; then echo "  $p is still the permissions boundary of $used role(s): run lp/90-cleanup.sh --yes first"; continue; fi
  fi
  if [ "$att" != 0 ] && [ $YES = 1 ]; then echo "  $p still attached to $att entit(y/ies); not deleting"; continue; fi
  iam_get vers aws iam list-policy-versions --policy-arn "$a" --query 'Versions[?!IsDefaultVersion].VersionId' --output text
  # shellcheck disable=SC2154  # assigned by iam_get (printf -v)
  for v in $vers; do
    run aws iam delete-policy-version --policy-arn "$a" --version-id "$v"
  done
  run aws iam delete-policy --policy-arn "$a"
done
[ $YES = 1 ] && echo "done: lp policies removed from $ROLE" || echo "dry run: re-run with --yes to apply"
