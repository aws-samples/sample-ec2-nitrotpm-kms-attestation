#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # shell variables are used by sourced files, remote scripts and heredocs
# shared helpers; every infra/ci/tests script starts with: source "$(dirname "$0")/../infra/lib.sh"
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE="$ROOT/.state"; mkdir -p "$STATE"
# EVD: where build / upload / ASG / key-policy evidence goes. The default is tests/out (evidence of the test scripts);
# lp_load_env sets EVIDENCE_DIR=lp/out/run so a deployment with the lp scripts never overwrites it.
EVD="${EVIDENCE_DIR:-$ROOT/tests/out}"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "FAIL: $*"; exit 1; }
load_config() {
  [ -f "$ROOT/config.env" ] || die "copy config.env.example to config.env first"
  set -a; . "$ROOT/config.env"; [ -f "$STATE/state.env" ] && . "$STATE/state.env"; set +a
  export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
}
state_set() { touch "$STATE/state.env"; grep -v "^$1=" "$STATE/state.env" > "$STATE/.tmp" || true
              printf '%s=%q\n' "$1" "$2" >> "$STATE/.tmp"; mv "$STATE/.tmp" "$STATE/state.env"; export "$1=$2"; }
tags() { echo "Key=Project,Value=$PREFIX"; }
load_config
# retry_denied <command...>: run the command; if it fails with AccessDenied / not authorized, retry (default 10 x 6 s,
# RETRY_DENIED_N / RETRY_DENIED_SLEEP). Tag- and alias-based authorization (aws:ResourceTag, kms:ResourceAliases) needs a few
# seconds to take effect on a freshly created key / role (lp ops policy). Every retry is logged; any other error, or the
# last AccessDenied, is passed through unchanged (stdout, stderr, exit code).
retry_denied() {
  local n="${RETRY_DENIED_N:-10}" s="${RETRY_DENIED_SLEEP:-6}" i=1 out err rc
  err=$(mktemp)
  while :; do
    rc=0; out=$("$@" 2>"$err") || rc=$?
    if [ "$rc" -eq 0 ]; then rm -f "$err"; [ -z "$out" ] || printf '%s\n' "$out"; return 0; fi
    if [ "$i" -lt "$n" ] && grep -qE 'AccessDenied|not authorized|UnauthorizedOperation' "$err"; then
      log "AccessDenied for '$1 ${2:-} ${3:-}' - tag/alias authorization of a new resource can take a few seconds; retry $i/$((n - 1)) in ${s}s"
      i=$((i + 1)); sleep "$s"; continue
    fi
    cat "$err" >&2; rm -f "$err"; [ -z "$out" ] || printf '%s\n' "$out"; return "$rc"
  done
}
# wait_ssm_online <instance-id> [polls] [sleep-s]: poll ssm:DescribeInstanceInformation until PingStatus=Online (default
# 40 x 15 s); prints the last status, returns 1 if never Online. AccessDenied is logged and polled again: IAM is
# eventually consistent and SSM was seen (live run 2026-10-31) to refuse DescribeInstanceInformation ~4 min after the
# admin attached the ops policies (EC2 / KMS / IAM calls of the same statement already passed). Any other error stops.
wait_ssm_online() {
  local id="$1" n="${2:-40}" s="${3:-15}" i p="" rc err
  err=$(mktemp)
  for i in $(seq 1 "$n"); do
    rc=0; p=$(aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$id" \
                --query 'InstanceInformationList[0].PingStatus' --output text 2>"$err") || rc=$?
    if [ "$rc" -ne 0 ]; then
      grep -qE 'AccessDenied|not authorized' "$err" || { cat "$err" >&2; rm -f "$err"; die "ssm describe-instance-information $id failed"; }
      log "AccessDenied for 'ssm describe-instance-information' (poll $i/$n) - a policy attached a few minutes ago may not be in effect in SSM yet (IAM is eventually consistent); polling again in ${s}s"
      p=""
    fi
    [ "$p" = Online ] && break
    [ "$i" -lt "$n" ] && sleep "$s"
  done
  rm -f "$err"; printf '%s\n' "$p"; [ "$p" = Online ]
}
# ensure_role_bounded <role-name> <trust-policy-json> [description]: create the IAM role (tag Project=$PREFIX and, when
# config.env sets PERMISSIONS_BOUNDARY (lp/lib-lp.sh does: <PREFIX>-boundary), that permissions boundary - the lp ops
# policy allows iam:CreateRole only with it) or reuse an existing one: it must be tagged Project=$PREFIX AND carry exactly
# that boundary (none when PERMISSIONS_BOUNDARY is empty); otherwise the script stops. A get-role error other than
# NoSuchEntity stops the script too.
ensure_role_bounded() {
  local r="$1" trust="$2" desc="${3:-$PREFIX role}" out
  if out=$(aws iam get-role --role-name "$r" --query Role.PermissionsBoundary.PermissionsBoundaryArn --output text 2>&1); then
    require_project_tag "$r" role
    [ "$out" != None ] || out=
    [ "$out" = "${PERMISSIONS_BOUNDARY:-}" ] \
      || die "role $r exists with permissions boundary '${out:-none}', expected '${PERMISSIONS_BOUNDARY:-none}'; delete it (lp/90-cleanup.sh) and re-run"
    log "role $r exists (permissions boundary ${out:-none})"
  elif grep -q NoSuchEntity <<<"$out"; then
    aws iam create-role --role-name "$r" --tags "$(tags)" --assume-role-policy-document "$trust" --description "$desc" \
      ${PERMISSIONS_BOUNDARY:+--permissions-boundary "$PERMISSIONS_BOUNDARY"} >/dev/null
    log "created role $r (permissions boundary ${PERMISSIONS_BOUNDARY:-none})"
  else die "iam get-role $r failed: $out"; fi
}
# console evidence line prefix printed by /usr/local/sbin/<PREFIX>-evidence (rendered as __PREFIXUC__-EVIDENCE)
EVID="$(printf '%s' "$PREFIX" | tr a-z A-Z)-EVIDENCE"
# print the content of a file on an SSM-managed instance (gzip + base64 through infra/ssm-run.sh; SSM keeps ~24 KB of
# stdout, i.e. roughly 15 KB of gzipped content)
ssm_fetch() {
  local t rc; t=$(mktemp)
  printf 'echo BEGIN64; gzip -c %s | base64 -w0; echo; echo END64\n' "$2" > "$t"
  SSM_TAIL_LINES=100000 sh "$ROOT/infra/ssm-run.sh" "$1" "$t" 4 | sed -n '/^BEGIN64$/,/^END64$/p' | sed '1d;$d' \
    | base64 -d | gunzip; rc=$(( ${PIPESTATUS[0]} + ${PIPESTATUS[3]} + ${PIPESTATUS[4]} ))
  rm -f "$t"; [ "$rc" -eq 0 ]
}
# state_unset <var>...: remove variables from .state/state.env (temporary variants / ASGs)
state_unset() { local v; touch "$STATE/state.env"
  for v in "$@"; do grep -v "^$v=" "$STATE/state.env" > "$STATE/.tmp" || true; mv "$STATE/.tmp" "$STATE/state.env"; unset "$v"; done; }
# tmp_asg_delete <name>: delete a TEMPORARY Auto Scaling group (force: terminates its instances), wait until it is gone
# (max 10 min), then delete the launch template of the same name. Refuses the 4 ASGs of record, names not starting with
# "$PREFIX-", and ASGs / launch templates without tag Project=$PREFIX.
tmp_asg_delete() {
  local n=$1 t i lt
  [[ "$n" == "$PREFIX-"* ]] || die "tmp_asg_delete: $n does not start with $PREFIX-"
  case "$n" in "$PREFIX-a-lab"|"$PREFIX-a-prod"|"$PREFIX-b-lab"|"$PREFIX-b-prod") die "tmp_asg_delete: $n is an ASG of record" ;; esac
  if [ "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$n" --query 'length(AutoScalingGroups)' --output text)" = 1 ]; then
    t=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$n" \
          --query "AutoScalingGroups[0].Tags[?Key=='Project'].Value | [0]" --output text)
    [ "$t" = "$PREFIX" ] || die "tmp_asg_delete: ASG $n has tag Project=$t"
    aws autoscaling delete-auto-scaling-group --auto-scaling-group-name "$n" --force-delete
    log "deleting ASG $n (force)"
    for i in $(seq 1 60); do
      [ "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$n" --query 'length(AutoScalingGroups)' --output text)" = 0 ] && break
      sleep 10
    done
    [ "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$n" --query 'length(AutoScalingGroups)' --output text)" = 0 ] \
      || die "tmp_asg_delete: ASG $n still exists after 10 min"
    log "ASG $n deleted"
  else log "ASG $n does not exist"; fi
  if lt=$(aws ec2 describe-launch-templates --launch-template-names "$n" --query 'LaunchTemplates[0].LaunchTemplateId' --output text 2>/dev/null); then
    t=$(aws ec2 describe-launch-templates --launch-template-ids "$lt" --query "LaunchTemplates[0].Tags[?Key=='Project'].Value | [0]" --output text)
    [ "$t" = "$PREFIX" ] || die "tmp_asg_delete: launch template $n ($lt) has tag Project=$t"
    aws ec2 delete-launch-template --launch-template-id "$lt" >/dev/null && log "launch template $n ($lt) deleted"
  else log "launch template $n does not exist"; fi
}
# require_project_tag <id> <kind>: die unless the EXISTING resource carries tag Project=$PREFIX. Every script calls it
# before it reuses (modifies, attaches to, writes into) a resource it found by name, so a same-name resource that is not
# ours is never touched. kinds: role | instance-profile (IAM name), sg | instance | lt (EC2 id), asg (ASG name),
# kms (key id / ARN / alias: the tag is read from the target key), secret (name or ARN).
require_project_tag() {
  local id="$1" kind="$2" v k
  case "$kind" in
    role) v=$(aws iam list-role-tags --role-name "$id" --query "Tags[?Key=='Project'].Value | [0]" --output text) || v= ;;
    instance-profile) v=$(aws iam list-instance-profile-tags --instance-profile-name "$id" \
                          --query "Tags[?Key=='Project'].Value | [0]" --output text) || v= ;;
    sg|instance|lt) v=$(aws ec2 describe-tags --filters "Name=resource-id,Values=$id" Name=key,Values=Project \
                          --query 'Tags[0].Value' --output text) || v= ;;
    asg) v=$(aws autoscaling describe-tags --filters "Name=auto-scaling-group,Values=$id" Name=key,Values=Project \
               --query 'Tags[0].Value' --output text) || v= ;;
    kms) k=$(aws kms describe-key --key-id "$id" --query KeyMetadata.KeyId --output text) || k=
         v=; [ -n "$k" ] && { v=$(aws kms list-resource-tags --key-id "$k" \
                                   --query "Tags[?TagKey=='Project'].TagValue | [0]" --output text) || v=; } ;;
    secret) v=$(aws secretsmanager describe-secret --secret-id "$id" --query "Tags[?Key=='Project'].Value | [0]" --output text) || v= ;;
    *) die "require_project_tag: unknown kind '$kind'" ;;
  esac
  [ "$v" = "$PREFIX" ] || die "$kind $id: tag Project=${v:-none}, not $PREFIX (not ours, or the lookup failed); refusing to touch it"
  log "$kind $id: tag Project=$PREFIX ok"
}
# operator_arn: the IAM principal ARN of the caller, as it must appear in a key policy. IAM user: the ARN as is.
# Assumed role (incl. IAM Identity Center / SSO): the role's real ARN WITH its path, from iam get-role (the STS ARN drops
# the path, e.g. SSO roles live under /aws-reserved/sso.amazonaws.com/<region>/). Needs iam:GetRole on that role.
operator_arn() {
  local arn role
  arn=$(aws sts get-caller-identity --query Arn --output text) || die "sts get-caller-identity failed"
  if [[ "$arn" =~ ^arn:aws:sts::[0-9]+:assumed-role/([^/]+)/.+$ ]]; then
    role=${BASH_REMATCH[1]}
    arn=$(aws iam get-role --role-name "$role" --query Role.Arn --output text) \
      || die "cannot resolve the ARN of role $role (iam:GetRole)"
  fi
  echo "$arn"
}
