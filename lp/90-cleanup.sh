#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/90-cleanup.sh - delete everything of <PREFIX> that lp/10-deploy.sh (or the infra/ scripts) created, run on the ops
# machine with the same <PREFIX>-ops policies (every delete is allowed only for tag Project=<PREFIX> / name <PREFIX>-*).
#   lp/90-cleanup.sh --dry-run    list what WOULD be deleted (read-only calls only)
#   lp/90-cleanup.sh --yes        really delete (irreversible: secrets are force-deleted, the bucket is emptied (all
#                                 versions) and deleted, AMIs / snapshots are removed; KMS keys are scheduled for deletion
#                                 in 7 days; an administrator can recover them with aws kms cancel-key-deletion)
# 1. infra/99-cleanup.sh (the tested cleanup), in dependency order: ASGs <P>-* (with their instances), other
#    instances (build host), launch templates, AMIs + snapshots, leftover volumes, security groups, secrets <P>/*, the
#    bucket <P>-<account>-<region> (only if tagged Project=<P>; SCHEME=a: skipped, no S3 call), KMS aliases + keys (PendingDeletion, 7 days), IAM roles
#    + instance profiles. Only resources tagged Project=<P> AND named <P>-* (KMS keys: by alias / state, checked by tag).
# 2. per-service verification (the tag index lags behind deletions and keeps deleted resources for a while, so it is NOT
#    trusted): every ARN the tag index still lists is checked with a direct describe of its service, and every kind of
#    resource lp creates is probed by tag filter / name. "NotFound" = gone; ANY other error (AccessDenied, throttling)
#    = unverified = remaining. KMS keys in PendingDeletion are reported and allowed.
# Exit 0 only when nothing of <P> remains (except KMS keys in PendingDeletion). .state/ is removed only then.
# Not touched: the policies <P>-ops*, <P>-boundary (administrator: lp/admin/remove-policies.sh), the VPC, other prefixes.
set -euo pipefail
LPD="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lp/lib-lp.sh
source "$LPD/lib-lp.sh"
case "${1:-}" in
  --dry-run) DRY=1 ;;
  --yes) DRY=0 ;;
  *) echo "usage: $0 --dry-run | --yes" >&2; exit 2 ;;
esac
lp_load_env
lp_gen_config
# shellcheck source=infra/lib.sh
source "$LP_ROOT/infra/lib.sh"      # ROOT, STATE, log, die, config.env + .state/state.env
say() { printf '%s\n' "$*"; }
mkdir -p "$LPD/out"; LOGF="$LPD/out/cleanup-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$LOGF") 2>&1
say "# lp/90-cleanup.sh $1 $(date -u +%FT%TZ) PREFIX=$PREFIX REGION=$REGION ACCOUNT=$ACCOUNT (log ${LOGF#"$ROOT"/})"

# KMS keys recorded in state (the aliases are gone after step 1; the keys are then found through these and the tag index)
STATE_KEYS="${SIGN_KEY_ARN:-} ${A_RELEASE_KEY_ARN:-} ${B_RELEASE_KEY_ARN:-}"
# infra/99-cleanup.sh removes .state/ after its own final check passed; keep a copy until ours has passed too
BAK=""
if [ "$DRY" = 0 ] && [ -d "$STATE" ]; then BAK=$(mktemp -d); cp -Rp "$STATE/." "$BAK/"; fi
RC99=0
bash "$ROOT/infra/99-cleanup.sh" "$1" || RC99=$?
say ""
say "== lp: per-service verification (infra/99-cleanup.sh exit $RC99)"

# "the resource does not exist": LP_NOTFOUND_RE (lp/lib-lp.sh), matched on the error CODE only. Any other error
# (AccessDenied, throttling, validation) = unverified = remaining.
LEFT=""; PENDING=""
# probe_exists <label> <aws command printing an id/name of a remaining resource; "None" / nothing if there is none>
probe_exists() {
  local label="$1" out rc=0; shift
  out=$("$@" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    grep -qiE "$LP_NOTFOUND_RE" <<<"$out" && return 0
    LEFT="$LEFT unverified:$label($(head -1 <<<"$out" | cut -c1-100))"; return 0
  fi
  out=$(tr -d '\r' <<<"$out" | sed '/^None$/d;/^null$/d;/^$/d')
  [ -z "$out" ] || LEFT="$LEFT $label=$(echo $out | tr ' ' ',')"
}
# key_check <key id|arn>: PendingDeletion -> PENDING; gone -> nothing; anything else -> LEFT
key_check() {
  local st rc=0
  st=$(aws kms describe-key --key-id "$1" --query KeyMetadata.KeyState --output text 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then grep -qiE "$LP_NOTFOUND_RE" <<<"$st" || LEFT="$LEFT unverified:kms-key/$1($(head -1 <<<"$st" | cut -c1-80))"; return 0; fi
  case "$st" in
    PendingDeletion) case " $PENDING " in *" $1 "*) ;; *) PENDING="$PENDING $1" ;; esac ;;
    *) LEFT="$LEFT kms-key/$1($st)" ;;
  esac
}
TF="Name=tag:Project,Values=$PREFIX"
IDX_ERR=$(mktemp); trap 'rm -f "$IDX_ERR"' EXIT
# stop_restore <message>: print "FAIL: <message>" and stop the cleanup with exit 1; .state/ is restored from the backup if
# infra/99-cleanup.sh removed it
stop_restore() {
  if [ -n "$BAK" ] && [ ! -d "$STATE" ]; then mkdir -p "$STATE"; cp -Rp "$BAK/." "$STATE/"; say "  restored .state/ (needed to re-run the cleanup)"; fi
  [ -z "$BAK" ] || rm -rf "$BAK"
  say "FAIL: $*"
  exit 1
}
bucket_exists() { aws s3api head-bucket --bucket "$1" >/dev/null && echo "$1"; }   # exit code only (older CLI v2 print nothing)
verify_all() {
  local arn id al r
  LEFT=""; PENDING=""
  # (a) every ARN of the tag index, checked with its own service (the index itself lags). The listing itself must
  # succeed: an error (AccessDenied, throttling) stops the cleanup (fail closed, .state/ restored), never "nothing listed"
  local idx rc=0
  idx=$(aws resourcegroupstaggingapi get-resources --tag-filters "Key=Project,Values=$PREFIX" \
          --query 'ResourceTagMappingList[].ResourceARN' --output text 2>"$IDX_ERR") || rc=$?
  [ "$rc" -eq 0 ] || stop_restore "resourcegroupstaggingapi get-resources failed (rc $rc): $(tr '\n' ' ' < "$IDX_ERR" | cut -c1-300) (nothing verified; fix the cause and run lp/90-cleanup.sh again)"
  for arn in $(printf '%s\n' "$idx" | tr '\t' '\n' | sed '/^$/d;/^None$/d' | sort -u); do
    id=${arn##*/}
    case "$arn" in
      arn:aws:kms:*) key_check "$arn" ;;
      arn:aws:ec2:*:instance/*) probe_exists "instance/$id" aws ec2 describe-instances --instance-ids "$id" \
          --query 'Reservations[].Instances[?State.Name!=`terminated`].InstanceId' --output text ;;
      arn:aws:ec2:*:volume/*) probe_exists "volume/$id" aws ec2 describe-volumes --volume-ids "$id" --query 'Volumes[].VolumeId' --output text ;;
      arn:aws:ec2:*:snapshot/*) probe_exists "snapshot/$id" aws ec2 describe-snapshots --snapshot-ids "$id" --query 'Snapshots[].SnapshotId' --output text ;;
      arn:aws:ec2:*:image/*) probe_exists "image/$id" aws ec2 describe-images --image-ids "$id" --query 'Images[].ImageId' --output text ;;
      arn:aws:ec2:*:launch-template/*) probe_exists "launch-template/$id" aws ec2 describe-launch-templates --launch-template-ids "$id" --query 'LaunchTemplates[].LaunchTemplateId' --output text ;;
      arn:aws:ec2:*:security-group/*) probe_exists "security-group/$id" aws ec2 describe-security-groups --group-ids "$id" --query 'SecurityGroups[].GroupId' --output text ;;
      arn:aws:ec2:*:network-interface/*) probe_exists "network-interface/$id" aws ec2 describe-network-interfaces --network-interface-ids "$id" --query 'NetworkInterfaces[].NetworkInterfaceId' --output text ;;
      arn:aws:s3:::*) if [ "$SCHEME" = a ]; then LEFT="$LEFT bucket/${arn#arn:aws:s3:::}(scheme B resource; SCHEME=a makes no S3 call: run lp/90-cleanup.sh with SCHEME=b)"
                      else probe_exists "bucket/${arn#arn:aws:s3:::}" bucket_exists "${arn#arn:aws:s3:::}"; fi ;;
      arn:aws:secretsmanager:*) probe_exists "secret/$id" aws secretsmanager describe-secret --secret-id "$arn" --query Name --output text ;;
      arn:aws:autoscaling:*) probe_exists "asg/${arn##*autoScalingGroupName/}" aws autoscaling describe-auto-scaling-groups \
          --auto-scaling-group-names "${arn##*autoScalingGroupName/}" --query 'AutoScalingGroups[].AutoScalingGroupName' --output text ;;
      *) LEFT="$LEFT unverified:$arn(no direct check for this type)" ;;
    esac
  done
  # (b) every kind of resource lp creates, by tag filter or name (independent of the tag index)
  probe_exists "asg(Project=$PREFIX)" aws autoscaling describe-auto-scaling-groups --filters "Name=tag:Project,Values=$PREFIX" --query 'AutoScalingGroups[].AutoScalingGroupName' --output text
  probe_exists "instance(Project=$PREFIX)" aws ec2 describe-instances --filters "$TF" Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped --query 'Reservations[].Instances[].InstanceId' --output text
  probe_exists "launch-template(Project=$PREFIX)" aws ec2 describe-launch-templates --filters "$TF" --query 'LaunchTemplates[].LaunchTemplateId' --output text
  probe_exists "launch-template($PREFIX-*)" aws ec2 describe-launch-templates --filters "Name=launch-template-name,Values=$PREFIX-*" --query 'LaunchTemplates[].LaunchTemplateName' --output text
  probe_exists "ami(Project=$PREFIX)" aws ec2 describe-images --owners self --filters "$TF" --query 'Images[].ImageId' --output text
  probe_exists "snapshot(Project=$PREFIX)" aws ec2 describe-snapshots --owner-ids self --filters "$TF" --query 'Snapshots[].SnapshotId' --output text
  probe_exists "volume(Project=$PREFIX)" aws ec2 describe-volumes --filters "$TF" --query 'Volumes[].VolumeId' --output text
  probe_exists "network-interface(Project=$PREFIX)" aws ec2 describe-network-interfaces --filters "$TF" --query 'NetworkInterfaces[].NetworkInterfaceId' --output text
  probe_exists "security-group(Project=$PREFIX)" aws ec2 describe-security-groups --filters "$TF" --query 'SecurityGroups[].GroupId' --output text
  probe_exists "security-group($PREFIX-inst-sg,$PREFIX-builder-sg)" aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC" \
      "Name=group-name,Values=$PREFIX-inst-sg,$PREFIX-builder-sg" --query 'SecurityGroups[].GroupId' --output text
  probe_exists "secret($PREFIX/*)" aws secretsmanager list-secrets --filters "Key=name,Values=$PREFIX/" --query 'SecretList[].Name' --output text
  [ "$SCHEME" = a ] || probe_exists "bucket/$PREFIX-$ACCOUNT-$REGION" bucket_exists "$PREFIX-$ACCOUNT-$REGION"   # scheme A: no bucket, no S3 call
  for al in "alias/$PREFIX-sign" "alias/$PREFIX-a-release" "alias/$PREFIX-b-release"; do
    probe_exists "kms-$al" aws kms list-aliases --query "Aliases[?AliasName=='$al'].AliasName" --output text
  done
  for id in $STATE_KEYS; do key_check "$id"; done
  for r in "$PREFIX-a-role" "$PREFIX-a-lab-role" "$PREFIX-b-role" "$PREFIX-b-lab-role" "$PREFIX-builder-role"; do
    probe_exists "iam-role/$r" aws iam get-role --role-name "$r" --query Role.RoleName --output text
    probe_exists "iam-instance-profile/$r" aws iam get-instance-profile --instance-profile-name "$r" --query InstanceProfile.InstanceProfileName --output text
  done
}

if [ "$DRY" = 1 ]; then
  verify_all
  say "  right now (read-only; before any deletion):${LEFT:- nothing of $PREFIX found}"
  for k in $PENDING; do say "  KMS key $k: PendingDeletion"; done
  say "# dry-run: nothing was deleted (infra/99-cleanup.sh --dry-run above lists what --yes deletes)"
  exit 0
fi
for i in 1 2 3 4 5 6; do   # terminating instances, ENIs and the tag index need a little time
  verify_all
  [ -z "$LEFT" ] && break
  say "  still there (try $i/6):$LEFT"; [ "$i" = 6 ] || sleep 30
done
for k in $PENDING; do say "  KMS key $k: PendingDeletion (deleted automatically after 7 days; an administrator can cancel with aws kms cancel-key-deletion)"; done
if [ -n "$LEFT" ] || [ "$RC99" -ne 0 ]; then
  stop_restore "remaining:${LEFT:- none}; infra/99-cleanup.sh exit $RC99 (run lp/90-cleanup.sh --yes again)"
fi
[ -z "$BAK" ] || rm -rf "$BAK"
rm -rf "$STATE"
say "cleanup complete: nothing of $PREFIX remains (checked per service, not by the tag index)${PENDING:+; KMS key(s) in PendingDeletion:$PENDING}"
