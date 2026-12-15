#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Delete every resource of this sample, in reverse order of creation (LOCAL).
# usage: infra/99-cleanup.sh --dry-run    list what WOULD be deleted (read-only API calls only)
#        infra/99-cleanup.sh --yes        really delete (irreversible: secrets are force-deleted, the S3 bucket is
#                                         emptied and deleted, AMIs/snapshots are removed; KMS keys are scheduled for
#                                         deletion in 7 days and can be recovered with aws kms cancel-key-deletion)
# Only resources that are recorded in .state/state.env or found by tag / name, AND are verified to be ours, are touched:
# tag Project=$PREFIX AND a $PREFIX-* name (ASGs, instances, launch templates, AMIs, snapshots and volumes by their Name
# tag, security groups, the S3 bucket, IAM roles and instance profiles; secrets: $PREFIX/*). KMS keys have no name: a key
# is found through alias/$PREFIX-* or .state/state.env and checked by its tag only. Everything else is skipped with a
# reason. Every step tolerates "already gone".
# Order: 1 Auto Scaling groups ($PREFIX-*: instances terminated with the group)  2 remaining instances (build host
# $PREFIX-builder, stray $PREFIX-* instances)  3 launch templates  4 AMIs + snapshots  5 leftover available volumes
# (upload temp volumes)  6 security groups ($PREFIX-inst-sg, $PREFIX-builder-sg)  7 Secrets Manager $PREFIX/*
# 8 S3 bucket (emptied, all object versions; skipped with SCHEME=a)  9 KMS aliases + keys (7 days; SCHEME=a: no sign key)
# 10 IAM roles + instance profiles
# 11 final check: tag query Project=$PREFIX; every ARN still listed is re-checked with the owning service's describe call
# (the tag index lags behind deletions; NotFound = gone). Exit 1 if anything remains (KMS keys in PendingDeletion are
# reported but allowed). .state/ is removed only after a clean run.
# bash 3.2 compatible (macOS).
source "$(dirname "$0")/lib.sh"
set +e   # each step handles its own errors; failures are counted
cd "$ROOT" || exit 1
case "${1:-}" in
  --dry-run) DRY=1 ;;
  --yes) DRY=0 ;;
  *) die "usage: $0 --dry-run | --yes" ;;
esac
ERRORS=0
say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
skip() { say "  skip: $*"; }
# act <description> <command...>: dry-run prints it; real mode runs it, treats "not found" as already gone
act() {
  local what="$1"; shift
  if [ "$DRY" = 1 ]; then say "  WOULD $what"; say "        \$ $*"; return 0; fi
  say "  $what"; local out
  if out=$("$@" 2>&1); then [ -n "$out" ] && say "$out" | sed 's/^/    /'; return 0; fi
  if grep -qiE 'NotFound|not found|does not exist|NoSuchEntity|NoSuchBucket|InvalidAMIID\.Unavailable|InvalidSnapshot\.NotFound|InvalidLaunchTemplateId|already|pending deletion|ResourceNotFoundException' <<< "$out"; then
    say "    already gone: $(head -1 <<< "$out")"; return 0
  fi
  say "    ERROR: $out"; ERRORS=$((ERRORS + 1)); return 1
}
tag_query() {
  aws resourcegroupstaggingapi get-resources --tag-filters "Key=Project,Values=$PREFIX" \
    --query 'ResourceTagMappingList[].ResourceARN' --output text 2>/dev/null | tr '\t' '\n' | sed '/^$/d' | sort
}
uniq_words() { tr ' \t' '\n\n' | sed '/^$/d' | sort -u; }
is_ours_name() { [[ "$1" == "$PREFIX"-* ]]; }

say "# infra/99-cleanup.sh $([ "$DRY" = 1 ] && echo --dry-run || echo --yes)  $(date -u +%FT%TZ)  PREFIX=$PREFIX REGION=$REGION"
TAGGED=$(tag_query)
say "# resources tagged Project=$PREFIX at start (tag index): $(grep -c . <<< "$TAGGED")"
sed 's/^/#   /' <<< "$TAGGED"

# ---- 1. Auto Scaling groups ---------------------------------------------------------------------------------
step "1. Auto Scaling groups $PREFIX-* (tag Project=$PREFIX); their instances are terminated with the group"
ASGS=$(aws autoscaling describe-auto-scaling-groups --filters "Name=tag:Project,Values=$PREFIX" \
         --query 'AutoScalingGroups[].AutoScalingGroupName' --output text 2>/dev/null | uniq_words)
[ -n "$ASGS" ] || skip "no Auto Scaling group tagged Project=$PREFIX"
DEL_ASGS=""
for g in $ASGS; do
  if ! is_ours_name "$g"; then skip "ASG $g: tagged Project=$PREFIX but name is not $PREFIX-* (not ours)"; continue; fi
  inst=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$g" \
           --query 'AutoScalingGroups[0].Instances[].InstanceId' --output text 2>/dev/null)
  act "delete ASG $g (force; instances: ${inst:-none})" \
    aws autoscaling delete-auto-scaling-group --auto-scaling-group-name "$g" --force-delete && DEL_ASGS="$DEL_ASGS $g"
done
if [ "$DRY" = 0 ]; then
  for g in $DEL_ASGS; do
    gone=0
    for i in $(seq 1 60); do
      [ "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$g" --query 'length(AutoScalingGroups)' --output text 2>/dev/null)" = 0 ] && { gone=1; break; }
      sleep 10
    done
    if [ "$gone" = 1 ]; then say "  ASG $g deleted"
    else say "  ERROR: ASG $g still exists after 10 min"; ERRORS=$((ERRORS + 1)); fi
  done
fi

# ---- 2. remaining instances: build host + stray $PREFIX-* instances -------------------------------------------
step "2. instances tagged Project=$PREFIX not in an ASG (build host $PREFIX-builder, stray $PREFIX-* instances)"
INSTS=$( { echo "${BUILDER_ID:-}"
           aws ec2 describe-instances --filters "Name=tag:Project,Values=$PREFIX" \
             Name=instance-state-name,Values=pending,running,stopping,stopped \
             --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null; } | uniq_words)
TERMS=""
for i in $INSTS; do
  read -r st proj name asg < <(aws ec2 describe-instances --instance-ids "$i" --query \
    'Reservations[0].Instances[0].[State.Name,Tags[?Key==`Project`]|[0].Value,Tags[?Key==`Name`]|[0].Value,Tags[?Key==`aws:autoscaling:groupName`]|[0].Value]' \
    --output text 2>/dev/null)
  if [ -z "$st" ]; then skip "instance $i not found"; continue; fi
  if [ "$proj" != "$PREFIX" ] || ! is_ours_name "$name"; then skip "instance $i: Project=$proj Name=$name (not ours)"; continue; fi
  if [ "$st" = terminated ] || [ "$st" = shutting-down ]; then skip "instance $i ($name) already $st"; continue; fi
  if [ -n "$asg" ] && [ "$asg" != None ] && grep -qxF "$asg" <<< "$ASGS"; then
    say "  (instance $i ($name) is terminated together with ASG $asg)"; continue
  fi
  act "terminate instance $i ($name, $st)" aws ec2 terminate-instances --instance-ids "$i" \
    --query 'TerminatingInstances[0].CurrentState.Name' --output text && TERMS="$TERMS $i"
done
[ -n "$INSTS" ] || skip "no instance tagged Project=$PREFIX"
if [ "$DRY" = 0 ] && [ -n "$TERMS" ]; then
  act "wait instance-terminated$TERMS" aws ec2 wait instance-terminated --instance-ids $TERMS
fi

# ---- 3. launch templates ---------------------------------------------------------------------------------------
step "3. launch templates $PREFIX-* (tag Project=$PREFIX)"
LTS=$( { echo "${A_LAB_LT:-} ${A_PROD_LT:-} ${B_LAB_LT:-} ${B_PROD_LT:-}"
         aws ec2 describe-launch-templates --filters "Name=tag:Project,Values=$PREFIX" \
           --query 'LaunchTemplates[].LaunchTemplateId' --output text 2>/dev/null; } | uniq_words)
[ -n "$LTS" ] || skip "no launch template in state or tagged Project=$PREFIX"
for lt in $LTS; do
  read -r name proj < <(aws ec2 describe-launch-templates --launch-template-ids "$lt" --query \
    'LaunchTemplates[0].[LaunchTemplateName,Tags[?Key==`Project`]|[0].Value]' --output text 2>/dev/null)
  if [ -z "$name" ] || [ "$name" = None ]; then skip "launch template $lt not found"
  elif [ "$proj" != "$PREFIX" ] || ! is_ours_name "$name"; then skip "launch template $lt ($name): Project=$proj (not ours)"
  else act "delete launch template $lt ($name, all versions)" aws ec2 delete-launch-template --launch-template-id "$lt"; fi
done

# ---- 4. AMIs and their snapshots -----------------------------------------------------------------------------------
step "4. AMIs $PREFIX-* (owner self, tag Project=$PREFIX) and their snapshots"
AMIS=$( { grep -E '^[A-Z0-9_]+_AMI=' "$STATE/state.env" 2>/dev/null | sed 's/^[^=]*=//'
          aws ec2 describe-images --owners self --filters "Name=tag:Project,Values=$PREFIX" \
            --query 'Images[].ImageId' --output text 2>/dev/null; } | uniq_words)
SNAPS=$(aws ec2 describe-snapshots --owner-ids self --filters "Name=tag:Project,Values=$PREFIX" \
          --query 'Snapshots[].SnapshotId' --output text 2>/dev/null | uniq_words)
[ -n "$AMIS" ] || skip "no AMI in state or tagged Project=$PREFIX"
for ami in $AMIS; do
  read -r name proj snaps < <(aws ec2 describe-images --owners self --image-ids "$ami" --query \
    'Images[0].[Name,Tags[?Key==`Project`]|[0].Value,join(`,`,BlockDeviceMappings[].Ebs.SnapshotId)]' --output text 2>/dev/null)
  if [ -z "$name" ] || [ "$name" = None ]; then skip "AMI $ami not found"; continue; fi
  if [ "$proj" != "$PREFIX" ] || ! is_ours_name "$name"; then skip "AMI $ami ($name): Project=$proj (not ours)"; continue; fi
  act "deregister AMI $ami ($name; snapshots $snaps)" aws ec2 deregister-image --image-id "$ami"
  SNAPS="$SNAPS $(tr ',' ' ' <<< "$snaps")"
done
for s in $(uniq_words <<< "$SNAPS"); do
  read -r proj name < <(aws ec2 describe-snapshots --snapshot-ids "$s" \
    --query 'Snapshots[0].[Tags[?Key==`Project`]|[0].Value,Tags[?Key==`Name`]|[0].Value]' --output text 2>/dev/null)
  if [ -z "$proj" ]; then skip "snapshot $s not found"
  elif [ "$proj" = "$PREFIX" ] && is_ours_name "$name"; then act "delete snapshot $s ($name)" aws ec2 delete-snapshot --snapshot-id "$s"
  else skip "snapshot $s: Project=$proj Name=$name (not ours) - delete it manually if it is yours"; fi
done

# ---- 5. leftover volumes ---------------------------------------------------------------------------------------------
step "5. leftover available volumes $PREFIX-* (Name tag) tagged Project=$PREFIX (upload temp volumes; instance volumes go with their instance)"
VOLS=$(aws ec2 describe-volumes --filters "Name=tag:Project,Values=$PREFIX" Name=status,Values=available \
         --query 'Volumes[].VolumeId' --output text 2>/dev/null | uniq_words)
[ -n "$VOLS" ] || skip "no available volume tagged Project=$PREFIX"
for v in $VOLS; do
  name=$(aws ec2 describe-volumes --volume-ids "$v" --query 'Volumes[0].Tags[?Key==`Name`]|[0].Value' --output text 2>/dev/null)
  if ! is_ours_name "$name"; then skip "volume $v: tagged Project=$PREFIX but Name=${name:-none} is not $PREFIX-* (not ours)"; continue; fi
  act "delete volume $v ($name, available)" aws ec2 delete-volume --volume-id "$v"
done

# ---- 6. security groups ------------------------------------------------------------------------------------------------
step "6. security groups $PREFIX-inst-sg, $PREFIX-builder-sg (tag Project=$PREFIX)"
SGS=$( { echo "${INST_SG:-} ${BUILDER_SG:-}"
         aws ec2 describe-security-groups --filters "Name=tag:Project,Values=$PREFIX" \
           --query 'SecurityGroups[].GroupId' --output text 2>/dev/null; } | uniq_words)
[ -n "$SGS" ] || skip "no security group in state or tagged Project=$PREFIX"
for g in $SGS; do
  read -r gname proj < <(aws ec2 describe-security-groups --group-ids "$g" --query \
    'SecurityGroups[0].[GroupName,Tags[?Key==`Project`]|[0].Value]' --output text 2>/dev/null)
  if [ -z "$gname" ]; then skip "security group $g not found"; continue; fi
  if [ "$proj" != "$PREFIX" ] || ! is_ours_name "$gname"; then skip "security group $g ($gname): Project=$proj (not ours)"; continue; fi
  if [ "$DRY" = 1 ]; then act "delete security group $g ($gname)" aws ec2 delete-security-group --group-id "$g"; continue; fi
  # ENIs of just-terminated instances can hold the group for a while: retry DependencyViolation (max 5 min)
  ok=0
  for i in $(seq 1 10); do
    out=$(aws ec2 delete-security-group --group-id "$g" 2>&1) && { ok=1; break; }
    grep -q 'InvalidGroup.NotFound' <<< "$out" && { ok=1; break; }
    grep -q DependencyViolation <<< "$out" || break
    sleep 30
  done
  if [ "$ok" = 1 ]; then say "  deleted security group $g ($gname)"
  else say "  ERROR: delete security group $g ($gname): $out"; ERRORS=$((ERRORS + 1)); fi
done

# ---- 7. Secrets Manager --------------------------------------------------------------------------------------------
step "7. Secrets Manager secrets $PREFIX/* (tag Project=$PREFIX)"
SECRETS=$(aws secretsmanager list-secrets --filters "Key=name,Values=$PREFIX/" --query 'SecretList[].ARN' --output text 2>/dev/null | uniq_words)
[ -n "$SECRETS" ] || skip "no secret named $PREFIX/*"
for s in $SECRETS; do
  read -r sname proj < <(aws secretsmanager describe-secret --secret-id "$s" --query '[Name,Tags[?Key==`Project`]|[0].Value]' --output text 2>/dev/null)
  if [ -z "$sname" ]; then skip "secret $s not found"
  elif [ "$proj" != "$PREFIX" ] || [[ "$sname" != "$PREFIX"/* ]]; then skip "secret $sname: Project=$proj (not ours)"
  else act "force-delete secret $sname (ciphertext only; no recovery window)" \
         aws secretsmanager delete-secret --secret-id "$s" --force-delete-without-recovery --query Name --output text; fi
done

# ---- 8. S3 bucket ------------------------------------------------------------------------------------------------------
step "8. S3 bucket $PREFIX-<account>-$REGION (tag Project=$PREFIX): empty (all versions) and delete"
BUCKET=${B_BUCKET:-$PREFIX-$ACCOUNT-$REGION}
if [ "${SCHEME:-}" = a ]; then
  # lp scheme A: no bucket, and the scheme A ops policy has no S3 permission (lp/policy/README.md) - no S3 call
  skip "SCHEME=a: no S3 bucket (only scheme B creates $BUCKET); if this prefix was ever deployed with SCHEME=b, run the cleanup with SCHEME=b and the scheme B policies"
elif ! aws s3api head-bucket --bucket "$BUCKET" --expected-bucket-owner "$ACCOUNT" >/dev/null 2>&1; then
  skip "bucket $BUCKET not found (or not owned by this account)"
elif ! is_ours_name "$BUCKET" || [ "$(aws s3api get-bucket-tagging --bucket "$BUCKET" --query "TagSet[?Key=='Project'].Value | [0]" --output text 2>/dev/null)" != "$PREFIX" ]; then
  skip "bucket $BUCKET is not tagged Project=$PREFIX (not ours)"
else
  VJSON=$(aws s3api list-object-versions --bucket "$BUCKET" --output json 2>/dev/null); [ -n "$VJSON" ] || VJSON='{}'
  NOBJ=$(jq '[(.Versions // [])[], (.DeleteMarkers // [])[]] | length' <<< "$VJSON")
  say "  bucket $BUCKET: $NOBJ object version(s) / delete marker(s)"
  jq -r '(.Versions // [])[], (.DeleteMarkers // [])[] | "    \(.Key) \(.VersionId)"' <<< "$VJSON" | head -40
  if [ "$DRY" = 1 ]; then
    say "  WOULD delete all $NOBJ object version(s), then the bucket"
    say "        \$ aws s3api delete-objects --bucket $BUCKET --delete <batches of 1000 {Key,VersionId}>"
    say "        \$ aws s3api delete-bucket --bucket $BUCKET"
  else
    for i in $(seq 1 20); do   # batches of <= 1000 keys until list-object-versions is empty
      VJSON=$(aws s3api list-object-versions --bucket "$BUCKET" --max-items 1000 --output json 2>/dev/null); [ -n "$VJSON" ] || VJSON='{}'
      DEL=$(jq -c '{Objects: [(.Versions // [])[], (.DeleteMarkers // [])[] | {Key, VersionId}], Quiet: true}' <<< "$VJSON")
      [ "$(jq '.Objects | length' <<< "$DEL")" = 0 ] && break
      act "delete $(jq '.Objects | length' <<< "$DEL") object version(s) from $BUCKET" \
        aws s3api delete-objects --bucket "$BUCKET" --delete "$DEL" || break
    done
    act "delete bucket $BUCKET" aws s3api delete-bucket --bucket "$BUCKET"
  fi
fi

# ---- 9. KMS aliases + keys -------------------------------------------------------------------------------------------
step "9. KMS keys alias/$PREFIX-a-release, alias/$PREFIX-b-release$([ "${SCHEME:-}" = a ] || echo ", alias/$PREFIX-sign") (tag Project=$PREFIX): schedule deletion in 7 days"
KEYS=$(echo "${SIGN_KEY_ARN:-} ${A_RELEASE_KEY_ARN:-} ${B_RELEASE_KEY_ARN:-}" | uniq_words)
key_ours() { [ "$(aws kms list-resource-tags --key-id "$1" --query "Tags[?TagKey=='Project'].TagValue | [0]" --output text 2>/dev/null)" = "$PREFIX" ]; }
ALIASES="alias/$PREFIX-sign alias/$PREFIX-a-release alias/$PREFIX-b-release"
if [ "${SCHEME:-}" = a ]; then   # lp scheme A: no sign key; the scheme A ops policy cannot describe alias/$PREFIX-sign
  ALIASES="alias/$PREFIX-a-release alias/$PREFIX-b-release"
  skip "SCHEME=a: alias/$PREFIX-sign not checked (only scheme B creates the sign key; run the cleanup with SCHEME=b if this prefix ever had one)"
fi
for al in $ALIASES; do
  k=$(aws kms describe-key --key-id "$al" --query KeyMetadata.Arn --output text 2>/dev/null)
  if [ -z "$k" ]; then skip "$al not found"
  elif key_ours "$k"; then act "delete $al (-> $k)" aws kms delete-alias --alias-name "$al"; KEYS="$KEYS $k"
  else skip "$al points to $k, which is not tagged Project=$PREFIX"; fi
done
for k in $(uniq_words <<< "$KEYS"); do
  read -r st spec < <(aws kms describe-key --key-id "$k" --query 'KeyMetadata.[KeyState,KeySpec]' --output text 2>/dev/null)
  if [ -z "$st" ]; then skip "key $k not found"
  elif ! key_ours "$k"; then skip "key $k not tagged Project=$PREFIX"
  elif [ "$st" = PendingDeletion ]; then skip "key $k already PendingDeletion"
  else act "schedule deletion of key $k in 7 days ($spec, state $st)" \
         aws kms schedule-key-deletion --key-id "$k" --pending-window-in-days 7 --query DeletionDate --output text; fi
done

# ---- 10. IAM roles + instance profiles ---------------------------------------------------------------------------------
ROLES="$PREFIX-a-role $PREFIX-a-lab-role $PREFIX-b-role $PREFIX-b-lab-role $PREFIX-builder-role"
step "10. IAM roles ($ROLES) and their instance profiles (tag Project=$PREFIX)"
for role in $ROLES; do
  t=$(aws iam list-role-tags --role-name "$role" --query "Tags[?Key=='Project'].Value | [0]" --output text 2>/dev/null)
  if [ -z "$t" ]; then skip "role $role not found"; continue; fi
  if [ "$t" != "$PREFIX" ]; then skip "role $role: tag Project=$t (not ours)"; continue; fi
  # a failing list call is an error (the role deletion would fail with DeleteConflict anyway)
  lerr() { say "  ERROR: listing $1 of $role failed"; ERRORS=$((ERRORS + 1)); }
  IPS=$(aws iam list-instance-profiles-for-role --role-name "$role" --query 'InstanceProfiles[].InstanceProfileName' --output text) || lerr "instance profiles"
  INL=$(aws iam list-role-policies --role-name "$role" --query PolicyNames --output text) || lerr "inline policies"
  ATT=$(aws iam list-attached-role-policies --role-name "$role" --query 'AttachedPolicies[].PolicyArn' --output text) || lerr "attached policies"
  for ip in $IPS; do
    act "remove $role from instance profile $ip" aws iam remove-role-from-instance-profile --instance-profile-name "$ip" --role-name "$role"
    ipt=$(aws iam list-instance-profile-tags --instance-profile-name "$ip" --query "Tags[?Key=='Project'].Value | [0]" --output text 2>/dev/null)
    if is_ours_name "$ip" && [ "$ipt" = "$PREFIX" ]; then
      act "delete instance profile $ip (tag Project=$PREFIX)" aws iam delete-instance-profile --instance-profile-name "$ip"
    else skip "instance profile $ip: name/tag Project=$ipt not ours (only the role is removed from it)"; fi
  done
  for p in $INL; do
    act "delete inline policy $p of $role" aws iam delete-role-policy --role-name "$role" --policy-name "$p"
  done
  for p in $ATT; do
    act "detach $p from $role" aws iam detach-role-policy --role-name "$role" --policy-arn "$p"
  done
  act "delete role $role" aws iam delete-role --role-name "$role"
done

# ---- 11. final check -------------------------------------------------------------------------------------------------------
step "11. remaining resources tagged Project=$PREFIX"
if [ "$DRY" = 1 ]; then
  say "  (dry-run: nothing was deleted; after a real run the tag query must be empty except KMS keys in PendingDeletion)"
  say "  WOULD remove local state directory .state/ (plaintexts, ciphertexts, state.env) after a clean run"
  say "# dry-run done: $(grep -c . <<< "$TAGGED") tagged resource(s) + IAM roles listed above; errors: $ERRORS"
  exit 0
fi
LEFT=""; PENDING=""
for i in 1 2 3 4 5 6; do   # the tag index lags behind deletions
  LEFT=""; PENDING=""
  for arn in $(tag_query); do
    id=${arn##*/}
    case "$arn" in
      arn:aws:kms:*) [ "$(aws kms describe-key --key-id "$arn" --query KeyMetadata.KeyState --output text 2>/dev/null)" = PendingDeletion ] \
                       && { PENDING="$PENDING $arn"; continue; } ;;
      arn:aws:ec2:*:instance/*) st=$(aws ec2 describe-instances --instance-ids "$id" --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null)
                                { [ -z "$st" ] || [ "$st" = None ] || [ "$st" = terminated ]; } && continue ;;   # None: no longer listed by EC2
      # deleted snapshots / volumes / AMIs stay in the tag index for minutes: ask the owning service (NotFound = gone)
      arn:aws:ec2:*:snapshot/*) aws ec2 describe-snapshots --snapshot-ids "$id" >/dev/null 2>&1 || continue ;;
      arn:aws:ec2:*:volume/*)   aws ec2 describe-volumes --volume-ids "$id" >/dev/null 2>&1 || continue ;;
      arn:aws:ec2:*:image/*)    [ "$(aws ec2 describe-images --image-ids "$id" --query 'length(Images)' --output text 2>/dev/null)" != 1 ] && continue ;;
      arn:aws:ec2:*:launch-template/*) aws ec2 describe-launch-templates --launch-template-ids "$id" >/dev/null 2>&1 || continue ;;
      arn:aws:ec2:*:security-group/*)  aws ec2 describe-security-groups --group-ids "$id" >/dev/null 2>&1 || continue ;;
      arn:aws:ec2:*:network-interface/*) aws ec2 describe-network-interfaces --network-interface-ids "$id" >/dev/null 2>&1 || continue ;;
      arn:aws:s3:::*) [ "${SCHEME:-}" = a ] || { aws s3api head-bucket --bucket "${arn#arn:aws:s3:::}" >/dev/null 2>&1 || continue; } ;;   # SCHEME=a: no S3 call, a tagged bucket remains (scheme B resource)
      arn:aws:secretsmanager:*) aws secretsmanager describe-secret --secret-id "$arn" >/dev/null 2>&1 || continue ;;
      arn:aws:autoscaling:*) n=${arn##*autoScalingGroupName/}
                             [ "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$n" --query 'length(AutoScalingGroups)' --output text 2>/dev/null)" != 1 ] && continue ;;
    esac
    LEFT="$LEFT $arn"
  done
  [ -z "$LEFT" ] && break
  say "  still tagged (try $i/6):$LEFT"; sleep 30
done
for k in $PENDING; do say "  KMS key $k: PendingDeletion (deleted automatically after 7 days; cancel with aws kms cancel-key-deletion)"; done
for role in $ROLES; do
  aws iam get-role --role-name "$role" >/dev/null 2>&1 && LEFT="$LEFT iam-role/$role"
  aws iam get-instance-profile --instance-profile-name "$role" >/dev/null 2>&1 && LEFT="$LEFT iam-instance-profile/$role"
done
if [ -n "$LEFT" ] || [ "$ERRORS" -gt 0 ]; then
  say "FAIL: remaining:${LEFT:- none}; errors: $ERRORS (.state/ kept so the script can be re-run)"
  exit 1
fi
rm -rf "$STATE"; say "  removed .state/"
say "cleanup complete: no resource tagged Project=$PREFIX remains"
