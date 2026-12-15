#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Deregister superseded $PREFIX AMIs and delete their snapshots, with safety checks.
#   bash infra/95-prune-amis.sh <ami-id>...
# Checks ALL given AMIs first and changes nothing if any check fails:
#   - AMI owned by this account, tag Project=$PREFIX, name starts with "$PREFIX-"
#   - every EBS snapshot of the AMI has tag Project=$PREFIX
#   - no instance (pending/running/shutting-down/stopping/stopped) uses the AMI
#   - the AMI is not a current <S>_<V>_AMI in .state/state.env
#   - the AMI is not the image of the $Default or $Latest version of any $PREFIX-* launch template
#   - the AMI is not the image of the launch template version (as configured: $Latest, $Default or a number; also
#     mixed-instances policies and launch configurations) of ANY Auto Scaling group in the region
# Fails closed: a missing/empty .state/state.env or any failing describe call aborts before anything is changed.
# Then: deregister-image, delete-snapshot for each snapshot. Log: tests/out/prune-amis-<UTC ts>.txt.
source "$(dirname "$0")/lib.sh"
[ $# -ge 1 ] || die "usage: $0 <ami-id>..."
TS=$(date -u +%Y%m%dT%H%M%SZ); OUT="$EVD/prune-amis-$TS.txt"; mkdir -p "$EVD"
exec > >(tee "$OUT") 2>&1
echo "# infra/95-prune-amis.sh $* - $TS (git $(git -C "$ROOT" rev-parse --short HEAD))"
[ -s "$STATE/state.env" ] || die "no $STATE/state.env: cannot tell the current AMIs, refusing"
CUR=$(grep -E '^[AB]_[A-Z0-9_]+_AMI=' "$STATE/state.env" | cut -d= -f2 | tr -d "'\"" || true)
[ -n "$CUR" ] || die "no <S>_<V>_AMI entries in $STATE/state.env, refusing"
# lt_ami <lt-id> <version...>: image ids of these versions of a launch template; a failing call aborts;
# LT_NOIMG_OK=1: a version without ImageId is accepted (templates of other deployments, e.g. EKS-selected AMIs) and yields nothing
lt_ami() { local lt=$1 o; shift
  o=$(aws ec2 describe-launch-template-versions --launch-template-id "$lt" --versions "$@" \
        --query 'LaunchTemplateVersions[].LaunchTemplateData.ImageId' --output text) || die "describe-launch-template-versions $lt $* failed"
  if [ -z "$o" ] || [[ " $o " == *" None "* ]]; then
    [ "${LT_NOIMG_OK:-}" = 1 ] || die "launch template $lt versions $*: no image id"
    o=${o//None/}
  fi
  echo $o; }
LTS=$(aws ec2 describe-launch-templates --filters "Name=launch-template-name,Values=$PREFIX-*" \
        --query 'LaunchTemplates[].LaunchTemplateId' --output text) || die "describe-launch-templates failed"
LTAMIS=""
for lt in $LTS; do LTAMIS="$LTAMIS $(lt_ami "$lt" '$Default' '$Latest')"; done
# every ASG of the region: the launch template version it actually uses (as configured), or its launch configuration
ASGJ=$(aws autoscaling describe-auto-scaling-groups --output json \
         --query 'AutoScalingGroups[].{n:AutoScalingGroupName,lt:LaunchTemplate,mip:MixedInstancesPolicy.LaunchTemplate.LaunchTemplateSpecification,lc:LaunchConfigurationName}') \
  || die "describe-auto-scaling-groups failed"
ASGTSV=$(jq -r '.[] | [.n, ((.lt // .mip // {}).LaunchTemplateId // "null"), ((.lt // .mip // {}).Version // "null"), (.lc // "null")] | @tsv' <<<"$ASGJ") \
  || die "cannot parse the describe-auto-scaling-groups answer"
ASGAMIS=""
while IFS=$'\t' read -r n lt ver lc; do
  [ -n "$n" ] || continue
  if [ -n "$lt" ] && [ "$lt" != null ]; then
    [ -n "$ver" ] && [ "$ver" != null ] || ver='$Default'   # no version in the ASG = the template's default
    ASGAMIS="$ASGAMIS $(LT_NOIMG_OK=1 lt_ami "$lt" "$ver")"; echo "ASG $n: launch template $lt version $ver"
  elif [ -n "$lc" ] && [ "$lc" != null ]; then
    o=$(aws autoscaling describe-launch-configurations --launch-configuration-names "$lc" \
          --query 'LaunchConfigurations[0].ImageId' --output text) && [ -n "$o" ] && [ "$o" != None ] \
      || die "ASG $n: cannot resolve launch configuration $lc"
    ASGAMIS="$ASGAMIS $o"; echo "ASG $n: launch configuration $lc"
  else die "ASG $n: neither launch template nor launch configuration found"; fi
done <<<"$ASGTSV"
echo "current state AMIs: $(echo $CUR); \$Default/\$Latest LT version AMIs:$LTAMIS; AMIs used by ASGs:$ASGAMIS"
bad=0; PLAN=""   # lines "<ami> <snap>..." (bash 3.2: no associative arrays)
for ami in "$@"; do
  [[ "$ami" =~ ^ami-[0-9a-f]+$ ]] || { echo "$ami: not an AMI id"; bad=1; continue; }
  j=$(aws ec2 describe-images --owners self --image-ids "$ami" --query 'Images[0]' --output json 2>/dev/null) || j=null
  [ "$j" != null ] || { echo "$ami: not found (owner self)"; bad=1; continue; }
  name=$(jq -r .Name <<<"$j"); tag=$(jq -r --arg k Project '[.Tags[]? | select(.Key == $k) | .Value][0] // ""' <<<"$j")
  snaps=$(jq -r '[.BlockDeviceMappings[]?.Ebs.SnapshotId // empty] | join(" ")' <<<"$j")
  n=$(aws ec2 describe-instances --filters "Name=image-id,Values=$ami" \
        "Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped" \
        --query 'length(Reservations[].Instances[])' --output text) || die "describe-instances for $ami failed"
  [[ "$n" =~ ^[0-9]+$ ]] || die "describe-instances for $ami: unexpected answer '$n'"
  line="$ami ($name) tag Project=$tag; instances using it: $n"
  [ "$tag" = "$PREFIX" ] && [[ "$name" == "$PREFIX-"* ]] || { line="$line - REFUSE: tag/name"; bad=1; }
  [ "$n" = 0 ] || { line="$line - REFUSE: in use"; bad=1; }
  grep -qxF "$ami" <<<"$CUR" && { line="$line - REFUSE: current AMI in state.env"; bad=1; }
  [[ " $LTAMIS " == *" $ami "* ]] && { line="$line - REFUSE: \$Default/\$Latest launch template version uses it"; bad=1; }
  [[ " $ASGAMIS " == *" $ami "* ]] && { line="$line - REFUSE: an Auto Scaling group's launch template version uses it"; bad=1; }
  [ -n "$snaps" ] || { line="$line - REFUSE: no snapshot found"; bad=1; }
  for s in $snaps; do
    st=$(aws ec2 describe-snapshots --owner-ids self --snapshot-ids "$s" \
           --query "Snapshots[0].Tags[?Key=='Project'].Value | [0]" --output text 2>/dev/null || echo none)
    line="$line; $s tag Project=$st"
    [ "$st" = "$PREFIX" ] || { line="$line - REFUSE: snapshot tag"; bad=1; }
  done
  PLAN="$PLAN$ami $snaps
"; echo "$line"
done
[ $bad = 0 ] || die "checks failed, nothing changed"
printf '%s' "$PLAN" | while read -r ami snaps; do
  aws ec2 deregister-image --image-id "$ami" >/dev/null && echo "  deregistered $ami"
  for s in $snaps; do aws ec2 delete-snapshot --snapshot-id "$s" && echo "  deleted $s"; done
done
echo "done: $# AMI(s) pruned"
