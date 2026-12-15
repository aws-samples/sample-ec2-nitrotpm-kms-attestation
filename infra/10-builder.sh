#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# IAM role/instance profile + security group + build host $PREFIX-builder (runs LOCALLY).
# Idempotent: existing role / profile / SG / running instance (by Name tag) are reused, but only if they are tagged
# Project=$PREFIX (require_project_tag, infra/lib.sh; otherwise the script exits); inline policy is (re)put.
# The role is created with the permissions boundary $PERMISSIONS_BOUNDARY (config.env, set by lp/lib-lp.sh); an existing
# role with another (or no) boundary is refused (ensure_role_bounded, infra/lib.sh). Everything is tagged at creation.
source "$(dirname "$0")/lib.sh"
ROLE="$PREFIX-builder-role"; SG_NAME="$PREFIX-builder-sg"; NAME="$PREFIX-builder"
# subnet: BUILDER_SUBNET from config.env, default the first of SUBNETS (needs NAT egress: dnf / AL2023 repo downloads)
SUBNET=${BUILDER_SUBNET:-${SUBNETS%% *}}; TYPE=${BUILDER_TYPE:-c7i.2xlarge}
[ -n "$SUBNET" ] || die "set BUILDER_SUBNET or SUBNETS in config.env"

# ---- IAM role + instance profile
TRUST='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
ensure_role_bounded "$ROLE" "$TRUST" "$PREFIX build host"
retry_denied aws iam attach-role-policy --role-name "$ROLE" --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore   # (tag-based IAM authz: retried on AccessDenied)
# Volume / snapshot / image actions are scoped to Project=$PREFIX tags (request tag on create, resource tag afterwards);
# each action that creates a resource is authorised separately for the NEW resource (request tag, tag keys Project/Name)
# and for its SOURCE (tagged volume / snapshot), so a request tag never makes a foreign source usable. CreateTags is
# allowed ONLY as tag-on-create (ec2:CreateAction in CreateVolume/CreateSnapshot/RegisterImage) and with Project=$PREFIX
# in the request, so the role cannot re-tag existing (foreign) resources into scope. Same shape as the builder statements
# of lp/policy/boundary-policy.json.tpl (the boundary is the upper limit; lp/admin/policy-selftest.py tests both together).
POLICY=$(sed -e "s|__P__|$PREFIX|g" -e "s|__R__|$REGION|g" -e "s|__A__|$ACCOUNT|g" <<'JSON'
{"Version":"2012-10-17","Statement":[
 {"Sid":"Describe","Effect":"Allow","Action":["ec2:DescribeVolumes","ec2:DescribeSnapshots","ec2:DescribeImages"],"Resource":"*",
  "Condition":{"StringEquals":{"aws:RequestedRegion":"__R__"}}},
 {"Sid":"CreateVolumeTagged","Effect":"Allow","Action":"ec2:CreateVolume","Resource":"arn:aws:ec2:__R__:__A__:volume/*",
  "Condition":{"StringEquals":{"aws:RequestTag/Project":"__P__"},"ForAllValues:StringEquals":{"aws:TagKeys":["Project","Name"]}}},
 {"Sid":"CreateVolumeFromTaggedSnapshot","Effect":"Allow","Action":"ec2:CreateVolume","Resource":"arn:aws:ec2:__R__::snapshot/*",
  "Condition":{"StringEquals":{"aws:ResourceTag/Project":"__P__"}}},
 {"Sid":"VolumeOpsOnTagged","Effect":"Allow","Action":["ec2:AttachVolume","ec2:DetachVolume","ec2:DeleteVolume"],
  "Resource":"arn:aws:ec2:__R__:__A__:volume/*","Condition":{"StringEquals":{"aws:ResourceTag/Project":"__P__"}}},
 {"Sid":"AttachToTaggedInstance","Effect":"Allow","Action":["ec2:AttachVolume","ec2:DetachVolume"],
  "Resource":"arn:aws:ec2:__R__:__A__:instance/*","Condition":{"StringEquals":{"aws:ResourceTag/Project":"__P__"}}},
 {"Sid":"SnapshotFromTaggedVolume","Effect":"Allow","Action":"ec2:CreateSnapshot",
  "Resource":"arn:aws:ec2:__R__:__A__:volume/*","Condition":{"StringEquals":{"aws:ResourceTag/Project":"__P__"}}},
 {"Sid":"SnapshotTagged","Effect":"Allow","Action":"ec2:CreateSnapshot","Resource":"arn:aws:ec2:__R__::snapshot/*",
  "Condition":{"StringEquals":{"aws:RequestTag/Project":"__P__"},"ForAllValues:StringEquals":{"aws:TagKeys":["Project","Name"]}}},
 {"Sid":"RegisterImageTagged","Effect":"Allow","Action":"ec2:RegisterImage","Resource":"arn:aws:ec2:__R__::image/*",
  "Condition":{"StringEquals":{"aws:RequestTag/Project":"__P__"},"ForAllValues:StringEquals":{"aws:TagKeys":["Project","Name"]}}},
 {"Sid":"RegisterImageFromTaggedSnapshot","Effect":"Allow","Action":"ec2:RegisterImage","Resource":"arn:aws:ec2:__R__::snapshot/*",
  "Condition":{"StringEquals":{"aws:ResourceTag/Project":"__P__"}}},
 {"Sid":"TagOnCreateOnly","Effect":"Allow","Action":"ec2:CreateTags",
  "Resource":["arn:aws:ec2:__R__:__A__:volume/*","arn:aws:ec2:__R__::snapshot/*","arn:aws:ec2:__R__::image/*"],
  "Condition":{"StringEquals":{"aws:RequestTag/Project":"__P__","ec2:CreateAction":["CreateVolume","CreateSnapshot","RegisterImage"]}}}]}
JSON
)
retry_denied aws iam put-role-policy --role-name "$ROLE" --policy-name "$PREFIX-builder" --policy-document "$POLICY"
log "inline policy $PREFIX-builder put on $ROLE"
if aws iam get-instance-profile --instance-profile-name "$ROLE" >/dev/null 2>&1; then
  log "instance profile $ROLE exists"; require_project_tag "$ROLE" instance-profile
else
  aws iam create-instance-profile --instance-profile-name "$ROLE" --tags "$(tags)" >/dev/null
  retry_denied aws iam add-role-to-instance-profile --instance-profile-name "$ROLE" --role-name "$ROLE"
  log "created instance profile $ROLE"; sleep 15   # IAM propagation before run-instances
fi
state_set BUILDER_ROLE "$ROLE"

# ---- security group: no inbound, default all-outbound
VPC=$(aws ec2 describe-subnets --subnet-ids "$SUBNET" --query 'Subnets[0].VpcId' --output text)
SG=$(aws ec2 describe-security-groups --filters Name=group-name,Values="$SG_NAME" Name=vpc-id,Values="$VPC" \
       --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = None ] || [ -z "$SG" ]; then
  SG=$(aws ec2 create-security-group --group-name "$SG_NAME" --vpc-id "$VPC" \
         --description "$PREFIX build host: no inbound, all outbound" \
         --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=$SG_NAME},{Key=Project,Value=$PREFIX}]" \
         --query GroupId --output text)
  log "created SG $SG"
else log "SG $SG exists"; require_project_tag "$SG" sg; fi
state_set BUILDER_SG "$SG"

# ---- instance
ID=$(aws ec2 describe-instances --filters Name=tag:Name,Values="$NAME" Name=instance-state-name,Values=pending,running,stopping,stopped \
       --query 'Reservations[0].Instances[0].InstanceId' --output text)
if [ "$ID" = None ] || [ -z "$ID" ]; then
  AMI=$(aws ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
          --query Parameter.Value --output text)
  log "AL2023 AMI $AMI"
  ID=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$TYPE" --subnet-id "$SUBNET" --security-group-ids "$SG" \
         --iam-instance-profile Name="$ROLE" \
         --metadata-options HttpTokens=required,HttpEndpoint=enabled,HttpPutResponseHopLimit=1 \
         --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=60,VolumeType=gp3,DeleteOnTermination=true}' \
         --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME},{Key=Project,Value=$PREFIX}]" \
                              "ResourceType=volume,Tags=[{Key=Name,Value=$NAME},{Key=Project,Value=$PREFIX}]" \
                              "ResourceType=network-interface,Tags=[{Key=Name,Value=$NAME},{Key=Project,Value=$PREFIX}]" \
         --query 'Instances[0].InstanceId' --output text)
  log "launched $ID ($TYPE, $AMI)"
else
  log "instance $ID exists"; require_project_tag "$ID" instance
  st=$(aws ec2 describe-instances --instance-ids "$ID" --query 'Reservations[0].Instances[0].State.Name' --output text)
  [ "$st" = stopped ] && { aws ec2 start-instances --instance-ids "$ID" >/dev/null; log "started $ID"; }
fi
state_set BUILDER_ID "$ID"
aws ec2 wait instance-running --instance-ids "$ID"
p=$(wait_ssm_online "$ID") || die "SSM not Online for $ID (last status '${p:-none}')"
log "SSM Online: $ID"
echo "BUILDER_ID=$ID BUILDER_SG=$SG BUILDER_ROLE=$ROLE"
