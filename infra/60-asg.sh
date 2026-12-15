#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # shell variables are used by sourced files, remote scripts and heredocs
# Launch template + Auto Scaling group for one image variant (LOCAL).
#   bash infra/60-asg.sh <scheme a|b> <variant> [instance-type]       (instance type default $INSTANCE_TYPE)
#   PROFILE=lab|prod overrides the role choice (default: lab for lab* variants, else prod)
#   ASG_NAME=<$PREFIX-...> overrides the name of the ASG and its launch template (default $PREFIX-<s>-<variant>)
# - SG $PREFIX-inst-sg in $VPC: no inbound, default all-outbound
# - launch template $PREFIX-<s>-<variant>: AMI <S>_<V>_AMI, instance profile $PREFIX-<s>[-lab]-role, IMDSv2 required,
#   hop limit 1, root /dev/xvda gp3 8 GiB from <S>_<V>_SNAP, data disk /dev/sdb gp3 20 GiB encrypted
#   DeleteOnTermination, no user data, tags (Name, Project) on instance + volumes + network interface (tag on create: the
#   lp ops policy authorises RunInstances / the ASG's RunInstances dry run only for tagged new resources). An existing template gets a new
#   version (made the default). Existing SG / launch template / ASG are reused only if tagged Project=$PREFIX
#   (require_project_tag, infra/lib.sh).
# - ASG $PREFIX-<s>-<variant>: min = desired = max = 1 across $SUBNETS, launch template version = the NUMBER just
#   created (never $Latest / $Default: the lp ops policy allows Create/UpdateAutoScalingGroup only with
#   autoscaling:LaunchTemplateVersionSpecified=true, so Auto Scaling checks the caller's RunInstances / PassRole for exactly
#   the version it will launch; lp/policy/README.md). An existing ASG is updated to that version; an InService instance that differs from that version in AMI (<S>_<V>_AMI),
#   instance type or instance profile is terminated through the ASG (terminate-instance-in-auto-scaling-group, desired
#   capacity kept), so the ASG launches a replacement from the new template version (KEEP_INSTANCE=1: do not replace).
# - waits for an InService instance with that AMI, type and profile (max 10 min; KEEP_INSTANCE=1: any), state <S>_<V>_IID, then waits (max 10 min) for the boot evidence on
#   the serial console. tests/out/asg-<s>-<variant>.txt: describe-instances (type, AMI, TPM support, metadata options,
#   block devices, profile), the <PREFIX in upper case>-EVIDENCE lines ($EVID) and the app demo lines (sha256 + length only, never plaintext).
source "$(dirname "$0")/lib.sh"
SCHEME=${1:-}; VAR=${2:-}; ITYPE=${3:-$INSTANCE_TYPE}
case "$SCHEME" in a|b) ;; *) die "usage: $0 <scheme a|b> <variant> [instance-type]" ;; esac
[[ "$VAR" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "usage: $0 <scheme a|b> <variant> [instance-type]"
S=$(tr a-z A-Z <<<"$SCHEME"); V=$(tr a-z- A-Z_ <<<"$VAR")
PROFILE=${PROFILE:-$([[ "$VAR" == lab* ]] && echo lab || echo prod)}
case "$PROFILE" in lab) IP="$PREFIX-$SCHEME-lab-role" ;; prod) IP="$PREFIX-$SCHEME-role" ;; *) die "PROFILE must be lab or prod" ;; esac
AV="${S}_${V}_AMI"; SV="${S}_${V}_SNAP"; AMI="${!AV:-}"; SNAP="${!SV:-}"
[[ "$AMI" == ami-* ]] && [[ "$SNAP" == snap-* ]] || die "$AV / $SV not in state (run infra/30-upload.sh $SCHEME $VAR)"
NAME="${ASG_NAME:-$PREFIX-$SCHEME-$VAR}"   # ASG_NAME (lp/10-deploy.sh): one ASG of record whatever the variant
[[ "$NAME" =~ ^$PREFIX-[a-z0-9-]+$ ]] || die "ASG_NAME '$NAME' must be $PREFIX-<lowercase letters, digits, ->"

# ---- security group (no inbound)
SG_NAME="$PREFIX-inst-sg"
SG=$(aws ec2 describe-security-groups --filters Name=group-name,Values="$SG_NAME" Name=vpc-id,Values="$VPC" \
       --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = None ] || [ -z "$SG" ]; then
  SG=$(aws ec2 create-security-group --group-name "$SG_NAME" --vpc-id "$VPC" \
         --description "$PREFIX instances: no inbound, all outbound" \
         --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=$SG_NAME},{Key=Project,Value=$PREFIX}]" \
         --query GroupId --output text)
  log "created SG $SG"
else log "SG $SG exists"; require_project_tag "$SG" sg; fi
state_set INST_SG "$SG"

# ---- launch template
TAGS="[{Key=Name,Value=$NAME},{Key=Project,Value=$PREFIX}]"
LT_DATA=$(jq -nc --arg ami "$AMI" --arg snap "$SNAP" --arg t "$ITYPE" --arg ip "$IP" --arg sg "$SG" --arg n "$NAME" --arg p "$PREFIX" '{
  ImageId:$ami, InstanceType:$t, IamInstanceProfile:{Name:$ip}, SecurityGroupIds:[$sg],
  MetadataOptions:{HttpTokens:"required",HttpPutResponseHopLimit:1,HttpEndpoint:"enabled"},
  BlockDeviceMappings:[
    {DeviceName:"/dev/xvda",Ebs:{SnapshotId:$snap,VolumeSize:8,VolumeType:"gp3",DeleteOnTermination:true}},
    {DeviceName:"/dev/sdb",Ebs:{VolumeSize:20,VolumeType:"gp3",Encrypted:true,DeleteOnTermination:true}}],
  TagSpecifications:[
    {ResourceType:"instance",Tags:[{Key:"Name",Value:$n},{Key:"Project",Value:$p}]},
    {ResourceType:"volume",Tags:[{Key:"Name",Value:$n},{Key:"Project",Value:$p}]},
    {ResourceType:"network-interface",Tags:[{Key:"Name",Value:$n},{Key:"Project",Value:$p}]}]}')
if LT_ID=$(aws ec2 describe-launch-templates --launch-template-names "$NAME" \
             --query 'LaunchTemplates[0].LaunchTemplateId' --output text 2>/dev/null); then
  require_project_tag "$LT_ID" lt
  LT_VER=$(aws ec2 create-launch-template-version --launch-template-id "$LT_ID" --launch-template-data "$LT_DATA" \
             --version-description "$AMI $ITYPE" --query LaunchTemplateVersion.VersionNumber --output text)
  aws ec2 modify-launch-template --launch-template-id "$LT_ID" --default-version "$LT_VER" >/dev/null
  log "launch template $NAME ($LT_ID): new version $LT_VER"
else
  read -r LT_ID LT_VER < <(aws ec2 create-launch-template --launch-template-name "$NAME" --launch-template-data "$LT_DATA" \
            --version-description "$AMI $ITYPE" --tag-specifications "ResourceType=launch-template,Tags=$TAGS" \
            --query 'LaunchTemplate.[LaunchTemplateId,LatestVersionNumber]' --output text)
  log "created launch template $NAME ($LT_ID) version $LT_VER"
fi
state_set "${S}_${V}_LT" "$LT_ID"
[[ "$LT_VER" =~ ^[0-9]+$ ]] || die "launch template $NAME: no numeric version ($LT_VER)"

# ---- ASG
SUBS=$(tr ' ' ',' <<<"$SUBNETS")
if [ "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$NAME" --query 'length(AutoScalingGroups)' --output text)" = 1 ]; then
  require_project_tag "$NAME" asg
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$NAME" \
    --launch-template "LaunchTemplateId=$LT_ID,Version=$LT_VER" --min-size 1 --max-size 1 --desired-capacity 1 \
    --vpc-zone-identifier "$SUBS"
  log "updated ASG $NAME"
  if [ "${KEEP_INSTANCE:-}" != 1 ]; then
    for old in $(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$NAME" \
                   --query 'AutoScalingGroups[0].Instances[?LifecycleState==`InService`].InstanceId' --output text); do
      o=$(aws ec2 describe-instances --instance-ids "$old" \
            --query 'Reservations[0].Instances[0].[ImageId,InstanceType,IamInstanceProfile.Arn]' --output text)
      read -r oami otype oprof <<<"$o"; oprof=${oprof##*/}
      [ "$oami" = "$AMI" ] && [ "$otype" = "$ITYPE" ] && [ "$oprof" = "$IP" ] && continue
      aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$old" --no-should-decrement-desired-capacity \
        --query 'Activity.Description' --output text
      log "replacing $old ($oami / $otype / $oprof): terminated in ASG, waiting for an instance from $AMI / $ITYPE / $IP"
    done
  fi
else
  aws autoscaling create-auto-scaling-group --auto-scaling-group-name "$NAME" \
    --launch-template "LaunchTemplateId=$LT_ID,Version=$LT_VER" --min-size 1 --max-size 1 --desired-capacity 1 \
    --vpc-zone-identifier "$SUBS" --health-check-type EC2 \
    --tags "ResourceId=$NAME,ResourceType=auto-scaling-group,Key=Project,Value=$PREFIX,PropagateAtLaunch=true" \
           "ResourceId=$NAME,ResourceType=auto-scaling-group,Key=Name,Value=$NAME,PropagateAtLaunch=true"
  log "created ASG $NAME ($SUBS)"
fi
T0=$(date +%s); IID=
for i in $(seq 1 60); do
  IID=
  for c in $(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$NAME" \
               --query 'AutoScalingGroups[0].Instances[?LifecycleState==`InService`].InstanceId' --output text); do
    [ "${KEEP_INSTANCE:-}" = 1 ] && { IID=$c; break; }
    o=$(aws ec2 describe-instances --instance-ids "$c" \
          --query 'Reservations[0].Instances[0].[ImageId,InstanceType,IamInstanceProfile.Arn]' --output text)
    read -r cami ctype cprof <<<"$o"
    [ "$cami" = "$AMI" ] && [ "$ctype" = "$ITYPE" ] && [ "${cprof##*/}" = "$IP" ] && { IID=$c; break; }
  done
  [[ "$IID" == i-* ]] && break; IID=; sleep 10
done
[ -n "$IID" ] || die "no InService instance from $AMI / $ITYPE / $IP in $NAME after 10 min"
log "InService: $IID after $(( $(date +%s) - T0 ))s"
state_set "${S}_${V}_IID" "$IID"

# ---- evidence
OUT="$EVD/asg-$SCHEME-$VAR.txt"; mkdir -p "$EVD"; CON=$(mktemp)
for i in $(seq 1 60); do
  # not-found (instance just launched) = no output yet; any other error (AccessDenied, throttling) stops with that error
  rc=0; aws ec2 get-console-output --latest --instance-id "$IID" --query Output --output text > "$CON" 2>"$CON.err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    grep -qE '\(InvalidInstanceID\.NotFound\)' "$CON.err" || { e=$(tr '\n' ' ' < "$CON.err"); rm -f "$CON" "$CON.err"; die "get-console-output $IID: $e"; }
    : > "$CON"
  fi
  grep -q "$EVID end" "$CON" && break; sleep 10
done
{
  echo "== $NAME $(date -u +%FT%TZ) instance $IID (InService after $(( $(date +%s) - T0 ))s incl. console wait)"
  echo "launch template $LT_ID version $LT_VER, AMI $AMI (snapshot $SNAP), profile $IP, SG $SG"
  aws ec2 describe-instances --instance-ids "$IID" --query 'Reservations[0].Instances[0].{InstanceId:InstanceId,InstanceType:InstanceType,
      ImageId:ImageId,AZ:Placement.AvailabilityZone,SubnetId:SubnetId,VpcId:VpcId,TpmSupport:TpmSupport,BootMode:CurrentInstanceBootMode,
      Profile:IamInstanceProfile.Arn,MetadataOptions:MetadataOptions,BlockDevices:BlockDeviceMappings[].{Dev:DeviceName,Vol:Ebs.VolumeId},
      SecurityGroups:SecurityGroups[].GroupId,Tags:Tags}' --output json
  aws ec2 describe-images --image-ids "$AMI" --query 'Images[0].{Name:Name,TpmSupport:TpmSupport,BootMode:BootMode,ImdsSupport:ImdsSupport}' --output json
  aws ec2 describe-instance-types --instance-types "$ITYPE" --query 'InstanceTypes[0].{Type:InstanceType,NitroTpmSupport:NitroTpmSupport}' --output json
  echo "== console: $EVID lines"
  grep -a "$EVID" "$CON" | sed 's/\r$//' || echo "(no evidence lines yet)"
  echo "== console: app demo / launcher lines"
  grep -aE '"event": ?"(demo|deploy)"' "$CON" | sed 's/\r$//' || echo "(no demo lines yet)"
} > "$OUT" 2>&1
rm -f "$CON" "$CON.err"
grep -q "$EVID end" "$OUT" || log "WARN: boot evidence not complete on the console yet (see $OUT)"
echo "${S}_${V}_IID=$IID ${S}_${V}_LT=$LT_ID; $OUT"
