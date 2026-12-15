#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/00-env-check.sh - READ-ONLY check of the ops machine before lp/10-deploy.sh. Changes nothing (only AWS describe / get /
# list / simulate calls; no file is written).
#   lp/00-env-check.sh            (reads lp/lp.env, or $LP_ENV)
#   OPS_ROLE=<role-name> lp/00-env-check.sh
#                                 (administrator, on another machine: check the permissions / quota of that ops role instead
#                                  of the caller's own role)
# Every line is [OK] / [WARN] / [FAIL] with a fix hint. The LAST line is
#   env-check: <n> failure(s), <m> warning(s)
# exit 1 if there is at least one failure, else 0.
# Sections: configuration, tools, identity, network (subnets, NAT), instance types, image source, permissions of the ops
# role (iam:SimulatePrincipalPolicy), managed-policy quota of the ops role, existing <PREFIX>-* resources, endpoints, package.
# Written for bash >= 3.2 and Amazon Linux 2 (bash 4.2, AWS CLI v1 by default, no internet).
set -u
source "$(dirname "$0")/lib-lp.sh"
NFAIL=0; NWARN=0
ok()   { printf '[OK]   %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$1"; shift; for l in "$@"; do printf '         %s\n' "$l"; done; NWARN=$((NWARN + 1)); }
fail() { printf '[FAIL] %s\n' "$1"; shift; for l in "$@"; do printf '         %s\n' "$l"; done; NFAIL=$((NFAIL + 1)); }
sect() { printf '\n== %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
sha256_cmd() { if have sha256sum; then echo sha256sum; elif have shasum; then echo "shasum -a 256"; fi; }
finish() { printf '\nenv-check: %s failure(s), %s warning(s)\n' "$NFAIL" "$NWARN"; [ "$NFAIL" = 0 ]; exit $?; }
oneline() { tr '\n\t' '  ' <<< "$1" | cut -c1-300; }

echo "# lp/00-env-check.sh $(date -u +%FT%TZ) on $(hostname 2>/dev/null) ($( . /etc/os-release 2>/dev/null && echo "$PRETTY_NAME" || uname -s ), bash ${BASH_VERSION%%(*})"

# ---- lp.env -------------------------------------------------------------------------------------------------
sect "configuration (lp/lp.env)"
if ( lp_load_env ) >/dev/null 2>&1; then
  lp_load_env
  ok "lp.env: PREFIX=$PREFIX REGION=$REGION ACCOUNT=$ACCOUNT SCHEME=$SCHEME ENABLE_SSM=$ENABLE_SSM APPS=\"$APPS\""
  grep -qE '^[[:space:]]*SCHEME=' "${LP_ENV:-$LP_DIR/lp.env}" 2>/dev/null \
    || ok "lp.env does not set SCHEME: scheme a (the default; a scheme B deployment must write SCHEME=b)"
  ok "lp.env: VPC=$VPC SUBNETS=\"$SUBNETS\" BUILDER_SUBNET=$BUILDER_SUBNET INSTANCE_TYPE=$INSTANCE_TYPE BUILDER_TYPE=$BUILDER_TYPE${EXTRA_PACKAGES:+ EXTRA_PACKAGES=\"$EXTRA_PACKAGES\"}"
  CONF=1
else
  fail "lp/lp.env missing or invalid" "$( ( lp_load_env ) 2>&1 | tail -1 )" "fix: cp lp/lp.env.example lp/lp.env and edit it"
  CONF=0
fi
if [ "$CONF" = 1 ] && [ "$SCHEME" = a ]; then
  for a in $APPS; do   # scheme A bakes lp/apps/<app>/ into the AMI (infra/20-build.sh staging)
    if [ -s "$LP_DIR/apps/$a/app.env" ] && grep -q '^EXEC=' "$LP_DIR/apps/$a/app.env"; then ok "scheme A app $a: lp/apps/$a/app.env present"
    else fail "scheme A app $a: lp/apps/$a/app.env missing or without EXEC=" "create lp/apps/$a/app.env (EXEC=<path relative to lp/apps/$a/files>) and lp/apps/$a/files/, or remove $a from APPS"; fi
    # app output goes to the journal only unless CONSOLE=true; the smoke test reads the demo apps' console lines
    case "$a" in wallet|web)
      if [ -s "$LP_DIR/apps/$a/app.env" ] && ! grep -qE '^CONSOLE=("?)true\1[[:space:]]*$' "$LP_DIR/apps/$a/app.env"; then
        warn "demo app $a: lp/apps/$a/app.env has no CONSOLE=true (e.g. copied from an older version of this sample)" "lp/10-deploy.sh smoke reads the demo lines on the serial console and would wait 10 min, then stop" "fix: add the line CONSOLE=true to lp/apps/$a/app.env (as shipped in v0.6)"; fi ;;
    esac
  done
fi

# ---- tools --------------------------------------------------------------------------------------------------
sect "tools"
AWS_V2_RECIPE=(
  "AWS CLI v2 (Amazon Linux 2 ships v1 in /usr/bin/aws; v2 goes to /usr/local/bin and must come first in PATH):"
  "  on a machine WITH internet: curl -o awscliv2.zip https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip"
  "                              aws s3 cp awscliv2.zip s3://<your-bucket>/tools/awscliv2.zip"
  "  on the ops machine:         aws s3 cp s3://<your-bucket>/tools/awscliv2.zip . && unzip -q awscliv2.zip"
  "                              sudo ./aws/install -i /usr/local/aws-cli -b /usr/local/bin   (add --update if it exists)"
  "                              hash -r; aws --version   # expect aws-cli/2.x")
HAVE_AWS=0
if have aws; then
  HAVE_AWS=1
  AWSV=$(aws --version 2>&1 | head -1)
  case "$AWSV" in
    aws-cli/2.*) ok "AWS CLI: $AWSV" ;;
    aws-cli/1.*) fail "AWS CLI is v1 ($AWSV); lp/10-deploy.sh needs v2" "${AWS_V2_RECIPE[@]}" ;;
    *) warn "AWS CLI: unrecognised version string '$AWSV'" ;;
  esac
else
  fail "aws CLI not found" "${AWS_V2_RECIPE[@]}"
fi
if have jq; then
  JQV=$(jq --version 2>&1)
  if [[ "$JQV" =~ ^jq-([0-9]+)\.([0-9]+) ]] && { [ "${BASH_REMATCH[1]}" -gt 1 ] || [ "${BASH_REMATCH[2]}" -ge 6 ]; }; then ok "jq: $JQV"
  else warn "jq: $JQV - 1.6 or newer recommended" "1.5 (Amazon Linux 2 default) works: the one 1.6 builtin the scripts use (walk) is defined in infra/70-release-key.sh; a full deploy was run on 1.6, not 1.5 -> install jq 1.6+ if you can"; fi
else
  fail "jq not found" "sudo yum install -y jq   (if the AL2 repositories are reachable)" \
    "else: curl -LO https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-amd64 on a machine with internet, copy via S3, sudo install -m 0755 jq-linux-amd64 /usr/local/bin/jq"
fi
if have python3; then ok "python3: $(python3 --version 2>&1)"
else fail "python3 not found" "sudo yum install -y python3   (Amazon Linux 2: from the AL2 core repository, reachable through the S3 gateway endpoint)"; fi
for t in openssl base64; do if have $t; then ok "$t present"; else fail "$t not found" "sudo yum install -y openssl coreutils"; fi; done
if [ -n "$(sha256_cmd)" ]; then ok "sha256: $(sha256_cmd | cut -d' ' -f1)"; else fail "sha256sum / shasum not found" "sudo yum install -y coreutils"; fi
COSIGN_HINT=("on a machine with internet: curl -LO https://github.com/sigstore/cosign/releases/download/v2.6.5/cosign-linux-amd64 (any v2.6.x)"
             "copy via S3, then: sudo install -m 0755 cosign-linux-amd64 /usr/local/bin/cosign   (or set COSIGN=/path in lp/lp.env)")
if [ "$CONF" = 1 ] && [ "$SCHEME" = b ]; then
  if have "$COSIGN"; then
    CV=$("$COSIGN" version 2>&1 | sed -n 's/^GitVersion: *//p' | head -1)
    case "$CV" in
      v2.6.*) ok "cosign: $CV" ;;
      *) fail "cosign must be v2.6.x (found: ${CV:-unknown})" "the launcher verifies signatures written by this cosign version; other versions are untested" "${COSIGN_HINT[@]}" ;;
    esac
  else
    fail "cosign ($COSIGN) not found (scheme B signs the releases with it)" "${COSIGN_HINT[@]}"
  fi
elif [ "$CONF" = 1 ]; then ok "cosign: not needed (SCHEME=a)"; fi
if have timeout || have curl; then ok "timeout/curl available for the endpoint probes"; else warn "neither timeout nor curl found; endpoint probes will use plain bash /dev/tcp"; fi
[ "$CONF" = 1 ] && [ "$HAVE_AWS" = 1 ] || finish

# ---- identity -----------------------------------------------------------------------------------------------
sect "identity"
CALLER=$(aws sts get-caller-identity --query Arn --output text 2>&1) || CALLER=""
if [[ "$CALLER" == arn:aws*:* ]]; then
  ok "caller: $CALLER"
  ACCT=$(aws sts get-caller-identity --query Account --output text 2>/dev/null)
  if [ "$ACCT" = "$ACCOUNT" ]; then ok "account $ACCT == lp.env ACCOUNT"; else fail "credentials are for account $ACCT but lp.env ACCOUNT=$ACCOUNT"; fi
else
  fail "aws sts get-caller-identity failed" "$(oneline "$CALLER")" "the ops machine needs its instance role (check: curl -s -H 'X-aws-ec2-metadata-token: ...' http://169.254.169.254/latest/meta-data/iam/info)"
  finish
fi
ROLE_NAME="${OPS_ROLE:-}"
if [ -n "$ROLE_NAME" ]; then ok "ops role from OPS_ROLE: $ROLE_NAME"
elif [[ "$CALLER" =~ ^arn:aws[a-z-]*:sts::[0-9]+:assumed-role/([^/]+)/ ]]; then ROLE_NAME="${BASH_REMATCH[1]}"; ok "ops role (from the caller): $ROLE_NAME"
fi
ROLE_ARN=""
if [ -n "$ROLE_NAME" ]; then
  ROLE_ARN=$(aws iam get-role --role-name "$ROLE_NAME" --query Role.Arn --output text 2>&1) || {
    warn "cannot read role $ROLE_NAME (iam:GetRole): $(oneline "$ROLE_ARN")"; ROLE_ARN="arn:aws:iam::$ACCOUNT:role/$ROLE_NAME"; }
fi

# ---- network ------------------------------------------------------------------------------------------------
sect "network (VPC $VPC)"
VV=$(aws ec2 describe-vpcs --vpc-ids "$VPC" --query 'Vpcs[0].[VpcId,CidrBlock]' --output text 2>&1) || VV=""
if [[ "$VV" == "$VPC"* ]]; then ok "VPC $VPC exists ($(awk '{print $2}' <<< "$VV"))"
else fail "cannot describe VPC $VPC" "$(oneline "$VV")" "check VPC / REGION in lp/lp.env"; fi
SUBNET_AZS=""
for sn in $SUBNETS; do
  SV=$(aws ec2 describe-subnets --subnet-ids "$sn" --query 'Subnets[0].[VpcId,AvailabilityZone]' --output text 2>&1) || SV=""
  if [ "$(wc -w <<< "$SV")" -eq 2 ]; then
    read -r SVPC SAZ <<< "$SV"
    SUBNET_AZS="$SUBNET_AZS $sn:$SAZ"
    if [ "$SVPC" = "$VPC" ]; then ok "instance subnet $sn ($SAZ) is in VPC $VPC"
    else fail "instance subnet $sn is in $SVPC, not in VPC $VPC" "SUBNETS must be subnets of VPC (the ops policy and the release key policy are written for VPC)"; fi
  else fail "cannot describe instance subnet $sn" "$(oneline "$SV")"; fi
done
BAZ=""
BV=$(aws ec2 describe-subnets --subnet-ids "$BUILDER_SUBNET" --query 'Subnets[0].[VpcId,AvailabilityZone]' --output text 2>&1) || BV=""
if [ "$(wc -w <<< "$BV")" -eq 2 ]; then
  read -r BVPC BAZ <<< "$BV"
  if [ "$BVPC" = "$VPC" ]; then ok "builder subnet $BUILDER_SUBNET ($BAZ) is in VPC $VPC"
  else fail "BUILDER_SUBNET $BUILDER_SUBNET is in $BVPC, not in VPC $VPC" "the ops policy allows the build host security group only in VPC; pick a subnet of $VPC"; fi
  # read errors -> WARN with the error (cannot tell); only a route table that really has no 0.0.0.0/0 route -> FAIL
  RTERR=""
  RT=$(aws ec2 describe-route-tables --filters "Name=association.subnet-id,Values=$BUILDER_SUBNET" --query 'RouteTables[0].RouteTableId' --output text 2>&1) || { RTERR="$RT"; RT=""; }
  if [ -z "$RTERR" ] && { [ -z "$RT" ] || [ "$RT" = None ]; }; then
    RT=$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$BVPC" "Name=association.main,Values=true" --query 'RouteTables[0].RouteTableId' --output text 2>&1) || { RTERR="$RT"; RT=""; }
    if [ -z "$RTERR" ] && { [ -z "$RT" ] || [ "$RT" = None ]; }; then RTERR="no route table associated with $BUILDER_SUBNET and no main route table found in $BVPC"; fi
  fi
  if [ -z "$RTERR" ]; then
    DEF=$(aws ec2 describe-route-tables --route-table-ids "$RT" --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'] | [0].[NatGatewayId,GatewayId,TransitGatewayId,InstanceId]" --output text 2>&1) || { RTERR="$DEF"; }
  fi
  if [ -n "$RTERR" ]; then warn "cannot read the default route of builder subnet $BUILDER_SUBNET (ec2:DescribeRouteTables)" "$(oneline "$RTERR")" \
    "the build host needs outbound HTTPS to the AL2023 repositories (cdn.amazonlinux.com) through a NAT gateway; check the route table by hand"
  else case "$DEF" in
    nat-*) ok "builder subnet default route -> NAT gateway ${DEF%%[[:space:]]*} (route table $RT)" ;;
    ""|None) fail "builder subnet has no 0.0.0.0/0 route (route table ${RT:-?})" "the build host needs outbound HTTPS to the AL2023 repositories (cdn.amazonlinux.com; no GitHub); pick a subnet whose default route goes to a NAT gateway" ;;
    *) warn "builder subnet default route is not a NAT gateway ($(oneline "$DEF"))" "fine if that path reaches cdn.amazonlinux.com (AL2023 repositories)" ;;
  esac; fi
else fail "cannot describe BUILDER_SUBNET $BUILDER_SUBNET" "$(oneline "$BV")"; fi

# ---- instance types -----------------------------------------------------------------------------------------
sect "instance types"
offered() {   # offered <type> <az>
  [ "$(aws ec2 describe-instance-type-offerings --location-type availability-zone --filters "Name=instance-type,Values=$1" "Name=location,Values=$2" \
        --query 'InstanceTypeOfferings[0].InstanceType' --output text 2>/dev/null)" = "$1" ]
}
IT=$(aws ec2 describe-instance-types --instance-types "$INSTANCE_TYPE" --query 'InstanceTypes[0].[NitroTpmSupport,join(`,`,ProcessorInfo.SupportedArchitectures),join(`,`,SupportedBootModes)]' --output text 2>&1) || IT=""
read -r ITPM IARCH IBOOT <<< "$IT"
if [ "${ITPM:-}" = supported ]; then ok "$INSTANCE_TYPE: NitroTpmSupport=supported (arch ${IARCH:-?}, boot ${IBOOT:-?})"
else fail "$INSTANCE_TYPE: NitroTpmSupport is not 'supported' ($(oneline "${IT:-no answer}"))" "pick an instance type with NitroTPM (not .metal)"; fi
case ",${IARCH:-}," in *,x86_64,*) ok "$INSTANCE_TYPE supports x86_64 (the image is built for x86_64)" ;;
  *) [ -n "${IARCH:-}" ] && fail "$INSTANCE_TYPE does not support x86_64 ($IARCH)" "the image is x86_64: pick an x86_64 instance type" ;; esac
case ",${IBOOT:-}," in *,uefi,*) ok "$INSTANCE_TYPE supports UEFI boot" ;;
  *) [ -n "${IBOOT:-}" ] && fail "$INSTANCE_TYPE does not support UEFI boot ($IBOOT)" "NitroTPM needs UEFI: pick another instance type" ;; esac
for x in $SUBNET_AZS; do
  if offered "$INSTANCE_TYPE" "${x#*:}"; then ok "$INSTANCE_TYPE is offered in ${x#*:} (subnet ${x%%:*})"
  else fail "$INSTANCE_TYPE is not offered in ${x#*:} (subnet ${x%%:*})" "remove that subnet from SUBNETS or pick another INSTANCE_TYPE (the administrator re-runs lp/admin/apply-policies.sh afterwards)"; fi
done
BT=$(aws ec2 describe-instance-types --instance-types "$BUILDER_TYPE" --query 'InstanceTypes[0].join(`,`,ProcessorInfo.SupportedArchitectures)' --output text 2>&1) || BT=""
case ",$BT," in
  *,x86_64,*) ok "build host type $BUILDER_TYPE exists (x86_64)" ;;
  *) fail "build host type $BUILDER_TYPE not found in $REGION or not x86_64 ($(oneline "${BT:-no answer}"))" "set BUILDER_TYPE to an x86_64 type" ;;
esac
if [ -n "$BAZ" ]; then
  if offered "$BUILDER_TYPE" "$BAZ"; then ok "$BUILDER_TYPE is offered in $BAZ (builder subnet)"
  else fail "$BUILDER_TYPE is not offered in $BAZ (builder subnet $BUILDER_SUBNET)" "pick another BUILDER_TYPE or BUILDER_SUBNET"; fi
fi

# ---- image source -------------------------------------------------------------------------------------------
sect "build host image source"
PARAM=/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64
AMI=$(aws ssm get-parameter --name "$PARAM" --query Parameter.Value --output text 2>&1) || AMI=""
if [[ "$AMI" == ami-* ]]; then
  AI=$(aws ec2 describe-images --image-ids "$AMI" --query 'Images[0].[ImageOwnerAlias,Name]' --output text 2>/dev/null)
  if [ "$(awk '{print $1}' <<< "$AI")" = amazon ]; then ok "official AL2023 AMI: $AMI ($(awk '{print $2}' <<< "$AI"), owner amazon)"
  else warn "AL2023 AMI $AMI: owner alias is not 'amazon' ($(oneline "${AI:-cannot describe}"))" "the ops policy allows RunInstances only for images owned by amazon or this account"; fi
else fail "cannot read SSM parameter $PARAM" "$(oneline "$AMI")" "needs the SsmParams statement of the ops policy (ssm:GetParameter on parameter/aws/service/*)"; fi

# ---- permissions --------------------------------------------------------------------------------------------
sect "permissions of the ops role (iam:SimulatePrincipalPolicy)"
P="$PREFIX"; S="$SCHEME"; VAR=prod; IROLE="$P-$S-role"
if [ "$ENABLE_SSM" = true ]; then VAR=lab; IROLE="$P-$S-lab-role"; fi
SIM_FIRST=1; SIM_SKIP=0; SIM_HINT=0
sim() {   # sim <allowed|denied> <label> <action> <resource> [context-entry ...]
  # a simulation call that errors is a FAIL "<label>: simulation error" (counted), except for the FIRST probe when the
  # caller cannot simulate at all (AccessDenied: SIM_SKIP=1, the caller WARNs and skips the section; role not found:
  # one FAIL, section skipped)
  local want="$1" label="$2" act="$3" res="$4" d rc=0 first="$SIM_FIRST"; shift 4
  SIM_FIRST=0
  d=$(aws iam simulate-principal-policy --policy-source-arn "$ROLE_ARN" --action-names "$act" --resource-arns "$res" \
        ${1:+--context-entries "$@"} --query 'EvaluationResults[0].EvalDecision' --output text 2>&1) || rc=$?
  case "$rc:$d" in 0:allowed|0:explicitDeny|0:implicitDeny) ;; *)
    if [ "$first" = 1 ] && grep -qE 'AccessDenied|UnauthorizedOperation|not authorized' <<< "$d"; then SIM_SKIP=1; SIM_MSG="$d"; return 1; fi
    if [ "$first" = 1 ] && grep -q NoSuchEntity <<< "$d"; then SIM_SKIP=2
      fail "$label: simulation error (ops role $ROLE_NAME not found?)" "$(oneline "$d")" "check OPS_ROLE / the instance role of this machine"; return 1; fi
    fail "$label: simulation error" "$(oneline "${d:-no decision returned (exit $rc)}")"; return 1 ;;
  esac
  if [ "$want" = allowed ]; then
    if [ "$d" = allowed ]; then ok "$label -> allowed"
    elif [ "$SIM_HINT" = 0 ]; then SIM_HINT=1
      fail "$label -> $d (expected allowed)" "the ops policy is missing or out of date: the administrator runs lp/admin/apply-policies.sh $ROLE_NAME (with the same lp.env)"
    else fail "$label -> $d (expected allowed)"; fi
  else
    if [ "$d" = allowed ]; then warn "$label -> allowed (expected NOT allowed)" "some policy on role $ROLE_NAME is wider than $P-ops (other policies attached?); review it"
    else ok "$label -> $d (as intended)"; fi
  fi
}
cx() { printf 'ContextKeyName=%s,ContextKeyValues=%s,ContextKeyType=%s' "$1" "$2" "${3:-string}"; }
if [ -z "$ROLE_ARN" ]; then
  warn "caller is not an assumed role ($CALLER); permission and quota checks skipped" \
       "run this script on the ops machine (instance role), or as administrator: OPS_ROLE=<ops role name> lp/00-env-check.sh"
else
  E="arn:aws:ec2:$REGION:$ACCOUNT"; IAMR="arn:aws:iam::$ACCOUNT:role"
  ASG="arn:aws:autoscaling:$REGION:$ACCOUNT:autoScalingGroup:00000000-0000-0000-0000-000000000000:autoScalingGroupName"
  KEY="arn:aws:kms:$REGION:$ACCOUNT:key/00000000-0000-0000-0000-000000000000"
  SEC="arn:aws:secretsmanager:$REGION:$ACCOUNT:secret:$P/$S"; BKT="arn:aws:s3:::$P-$ACCOUNT-$REGION"
  RT=$(cx aws:RequestTag/Project "$P"); RES=$(cx aws:ResourceTag/Project "$P"); RG=$(cx aws:RequestedRegion "$REGION")
  TK=$(cx aws:TagKeys Project stringList); TK2=$(cx aws:TagKeys Project,Name stringList)
  PB=$(cx iam:PermissionsBoundary "$BOUNDARY_ARN"); IMDS=$(cx ec2:MetadataHttpTokens required)
  LTV=$(cx autoscaling:LaunchTemplateVersionSpecified true boolean); LTV0=$(cx autoscaling:LaunchTemplateVersionSpecified false boolean)
  sim allowed "env-check: iam:SimulatePrincipalPolicy" iam:SimulatePrincipalPolicy "$ROLE_ARN" || true
  if [ "$SIM_SKIP" = 1 ]; then
    warn "cannot run iam:SimulatePrincipalPolicy on $ROLE_ARN; permission checks skipped" "$(oneline "${SIM_MSG:-}")" \
         "the deploy will still stop with AccessDenied on the first missing permission"
  elif [ "$SIM_SKIP" = 0 ]; then
    if [ "$S" = b ]; then
      sim allowed "sign-key: kms:CreateKey with tag Project=$P" kms:CreateKey "*" "$RT" "$TK" "$RG"
      sim allowed "sign-key: kms:CreateAlias alias/$P-sign" kms:CreateAlias "arn:aws:kms:$REGION:$ACCOUNT:alias/$P-sign"
      sim allowed "bucket: s3:CreateBucket $P-$ACCOUNT-$REGION" s3:CreateBucket "$BKT"
      sim allowed "release-demo: s3:PutObject releases/wallet/..." s3:PutObject "$BKT/releases/wallet/current.json"
    fi
    sim allowed "release-key: kms:CreateKey with tag Project=$P" kms:CreateKey "*" "$RT" "$TK" "$RG"
    sim allowed "release-key: kms:CreateAlias alias/$P-$S-release" kms:CreateAlias "arn:aws:kms:$REGION:$ACCOUNT:alias/$P-$S-release"
    sim allowed "sign-key / release-key: kms:CreateAlias on the target key (tagged Project=$P)" kms:CreateAlias "$KEY" "$RES" "$RG"
    # read probes (ReadRegional / ReadKmsOwn / ReadKmsAlias / ReadIamOwn / ReadSecretsOwn / ReadOpsSelf). No negative read
    # probes here: another policy on the same role (e.g. the EKS sample's policy) may legitimately read more; policy-selftest.py tests them
    sim allowed "all steps: ec2:DescribeInstances in $REGION" ec2:DescribeInstances "*" "$RG"
    sim allowed "all steps: autoscaling:DescribeAutoScalingGroups in $REGION" autoscaling:DescribeAutoScalingGroups "*" "$RG"
    sim allowed "builder / smoke: ssm:DescribeInstanceInformation in $REGION" ssm:DescribeInstanceInformation "*" "$RG"
    sim allowed "release-key probe: kms:DescribeKey by alias/$P-$S-release" kms:DescribeKey "$KEY" "$(cx kms:RequestAlias "alias/$P-$S-release")"
    sim allowed "release-key probe: kms:ListResourceTags on a key tagged Project=$P" kms:ListResourceTags "$KEY" "$RES"
    sim allowed "approve / drop-old: kms:GetKeyPolicy on a key tagged Project=$P" kms:GetKeyPolicy "$KEY" "$RES"
    sim allowed "cleanup: kms:ListAliases in $REGION" kms:ListAliases "*" "$RG"
    sim allowed "builder: iam:CreateRole $P-builder-role with the boundary" iam:CreateRole "$IAMR/$P-builder-role" "$PB" "$RT" "$TK"
    sim allowed "builder probe: iam:GetRole $P-builder-role (by name)" iam:GetRole "$IAMR/$P-builder-role"
    sim allowed "builder probe: iam:ListRoleTags $P-builder-role" iam:ListRoleTags "$IAMR/$P-builder-role"
    sim allowed "builder probe: iam:GetInstanceProfile $P-builder-role" iam:GetInstanceProfile "arn:aws:iam::$ACCOUNT:instance-profile/$P-builder-role"
    sim allowed "preflight: iam:GetPolicy $P-boundary" iam:GetPolicy "$BOUNDARY_ARN"
    sim allowed "env-check: iam:ListAttachedRolePolicies on the ops role" iam:ListAttachedRolePolicies "$ROLE_ARN"
    sim allowed "builder: iam:PassRole $P-builder-role to ec2" iam:PassRole "$IAMR/$P-builder-role" "$(cx iam:PassedToService ec2.amazonaws.com)"
    sim allowed "builder: ec2:CreateSecurityGroup in $VPC" ec2:CreateSecurityGroup "$E:vpc/$VPC"
    sim allowed "builder: ec2:RunInstances $BUILDER_TYPE with tag Project=$P" ec2:RunInstances "$E:instance/*" "$RT" "$TK2" "$IMDS" "$(cx ec2:InstanceType "$BUILDER_TYPE")"
    sim allowed "builder: ec2:RunInstances network interface in $BUILDER_SUBNET" ec2:RunInstances "$E:network-interface/*" "$RT" "$TK2" "$(cx ec2:Subnet "$E:subnet/$BUILDER_SUBNET")"
    sim allowed "builder: ec2:RunInstances volume with tag Project=$P" ec2:RunInstances "$E:volume/*" "$RT" "$TK2"
    sim allowed "builder: ec2:RunInstances image owned by amazon (AL2023)" ec2:RunInstances "arn:aws:ec2:$REGION::image/ami-xxxxxxxxxxxxxxxxx" "$(cx ec2:Owner amazon)"
    sim allowed "build/upload: ssm:SendCommand to an instance tagged Project=$P" ssm:SendCommand "$E:instance/i-xxxxxxxxxxxxxxxxx" "$RES"
    sim allowed "build/upload: ssm:SendCommand document AWS-RunShellScript" ssm:SendCommand "arn:aws:ssm:$REGION::document/AWS-RunShellScript"
    sim allowed "build/upload: ssm:GetCommandInvocation in $REGION" ssm:GetCommandInvocation "*" "$RG"
    sim allowed "instance-role: iam:CreateRole $IROLE with the boundary" iam:CreateRole "$IAMR/$IROLE" "$PB" "$RT" "$TK"
    sim allowed "instance-role: iam:CreateInstanceProfile $IROLE with tag Project=$P" iam:CreateInstanceProfile "arn:aws:iam::$ACCOUNT:instance-profile/$IROLE" "$RT" "$TK"
    sim allowed "instance-role: iam:AddRoleToInstanceProfile $IROLE (tagged Project=$P)" iam:AddRoleToInstanceProfile "arn:aws:iam::$ACCOUNT:instance-profile/$IROLE" "$RES"
    sim allowed "instance-role: iam:PutRolePolicy on $IROLE" iam:PutRolePolicy "$IAMR/$IROLE" "$RES" "$PB"
    sim allowed "instance-role probe: iam:GetRolePolicy on $IROLE" iam:GetRolePolicy "$IAMR/$IROLE"
    if [ "$ENABLE_SSM" = true ]; then
      sim allowed "instance-role: iam:AttachRolePolicy AmazonSSMManagedInstanceCore on $IROLE" iam:AttachRolePolicy "$IAMR/$IROLE" "$RES" "$PB" \
          "$(cx iam:PolicyARN arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore)"
    fi
    sim allowed "approve / drop-old: kms:PutKeyPolicy on a key tagged Project=$P" kms:PutKeyPolicy "$KEY" "$RES" "$RG"
    sim allowed "asg: ec2:CreateLaunchTemplate with tag Project=$P" ec2:CreateLaunchTemplate "$E:launch-template/*" "$RT" "$TK2"
    sim allowed "asg: ec2:RunInstances $INSTANCE_TYPE (ASG dry run)" ec2:RunInstances "$E:instance/*" "$RT" "$TK2" "$IMDS" "$(cx ec2:InstanceType "$INSTANCE_TYPE")"
    sim allowed "asg: ec2:RunInstances image owned by this account ($ACCOUNT)" ec2:RunInstances "arn:aws:ec2:$REGION::image/ami-xxxxxxxxxxxxxxxxx" "$(cx ec2:Owner "$ACCOUNT")"
    sim allowed "asg: ec2:RunInstances volume with tag Project=$P" ec2:RunInstances "$E:volume/*" "$RT" "$TK2"
    sim allowed "asg: ec2:RunInstances launch template tagged Project=$P" ec2:RunInstances "$E:launch-template/*" "$RES"
    for sn in $SUBNETS; do
      sim allowed "asg: ec2:RunInstances network interface in $sn" ec2:RunInstances "$E:network-interface/*" "$RT" "$TK2" "$(cx ec2:Subnet "$E:subnet/$sn")"
    done
    sim allowed "asg: iam:PassRole $IROLE to ec2" iam:PassRole "$IAMR/$IROLE" "$(cx iam:PassedToService ec2.amazonaws.com)"
    sim allowed "asg: autoscaling:CreateAutoScalingGroup $P-$S-$VAR (pinned launch template version)" autoscaling:CreateAutoScalingGroup "$ASG/$P-$S-$VAR" "$RT" "$TK2" "$LTV"
    sim allowed "asg / release: autoscaling:UpdateAutoScalingGroup (pinned version)" autoscaling:UpdateAutoScalingGroup "$ASG/$P-$S-$VAR" "$RES" "$RG" "$LTV"
    sim allowed "asg / release: autoscaling:TerminateInstanceInAutoScalingGroup" autoscaling:TerminateInstanceInAutoScalingGroup "$ASG/$P-$S-$VAR" "$RES" "$RG"
    sim allowed "verify-pcr / smoke: ec2:GetConsoleOutput on an instance tagged Project=$P" ec2:GetConsoleOutput "$E:instance/i-xxxxxxxxxxxxxxxxx" "$RES" "$RG"
    sim allowed "drop-old: ec2:DeregisterImage on an AMI tagged Project=$P" ec2:DeregisterImage "arn:aws:ec2:$REGION::image/ami-xxxxxxxxxxxxxxxxx" "$RES" "$RG"
    sim allowed "seal: secretsmanager:CreateSecret $P/$S-wallet with tag Project=$P" secretsmanager:CreateSecret "$SEC-wallet-AbCdEf" "$RT" "$TK"
    sim allowed "seal (--reseal): secretsmanager:PutSecretValue on $P/$S-wallet" secretsmanager:PutSecretValue "$SEC-wallet-AbCdEf" "$RES"
    sim allowed "seal probe: secretsmanager:DescribeSecret $P/$S-wallet" secretsmanager:DescribeSecret "$SEC-wallet-AbCdEf"
    sim allowed "cleanup: secretsmanager:ListSecrets in $REGION" secretsmanager:ListSecrets "*" "$RG"
    sim allowed "stop-builder: ec2:StopInstances on an instance tagged Project=$P" ec2:StopInstances "$E:instance/i-xxxxxxxxxxxxxxxxx" "$RES" "$RG"
    sim allowed "cleanup: tag:GetResources in $REGION" tag:GetResources "*" "$RG"
    sim allowed "cleanup: autoscaling:DeleteAutoScalingGroup" autoscaling:DeleteAutoScalingGroup "$ASG/$P-$S-$VAR" "$RES" "$RG"
    if [ "$S" = b ]; then
      sim allowed "lp/biz release: s3:PutObject releases/<app>/current.json" s3:PutObject "$BKT/releases/trade-svc/current.json"
    fi
    # negative probes: the guard rails of the policy (WARN when some other policy of the role is wider)
    sim denied "iam:CreateRole $P-builder-role WITHOUT the boundary" iam:CreateRole "$IAMR/$P-builder-role" "$RT" "$TK"
    sim denied "iam:PutRolePermissionsBoundary (explicit Deny)" iam:PutRolePermissionsBoundary "$IAMR/$P-builder-role"
    sim denied "ec2:RunInstances WITHOUT the Project tag" ec2:RunInstances "$E:instance/*" "$IMDS" "$(cx ec2:InstanceType "$INSTANCE_TYPE")"
    sim denied "autoscaling:CreateAutoScalingGroup with \$Latest / \$Default" autoscaling:CreateAutoScalingGroup "$ASG/$P-$S-$VAR" "$RT" "$TK2" "$LTV0"
    sim denied "autoscaling:CreateAutoScalingGroup with a launch configuration (explicit Deny)" autoscaling:CreateAutoScalingGroup "$ASG/$P-$S-$VAR" "$RT" "$TK2" "$LTV" \
        "$(cx autoscaling:LaunchConfigurationName "$P-lc")"
    sim denied "autoscaling:StartInstanceRefresh" autoscaling:StartInstanceRefresh "$ASG/$P-$S-$VAR" "$RES" "$RG"
    sim denied "kms:Decrypt (only the instances, via the key policy)" kms:Decrypt "$KEY" "$RES"
    sim denied "secretsmanager:GetSecretValue" secretsmanager:GetSecretValue "$SEC-wallet-AbCdEf" "$RES"
  fi
  ok "note: kms:Sign (cosign) and kms:Encrypt (seal) are granted by the key policies (written by lp/10-deploy.sh), not by IAM; not simulated"
fi

# ---- quota --------------------------------------------------------------------------------------------------
sect "policies on the ops role"
if aws iam get-policy --policy-arn "$BOUNDARY_ARN" >/dev/null 2>&1; then ok "permissions boundary policy exists: $BOUNDARY_ARN"
else fail "permissions boundary policy $BOUNDARY_ARN not found (or not readable)" "the administrator runs lp/admin/apply-policies.sh <ops role name>"; fi
if [ -n "$ROLE_NAME" ]; then
  ATT=$(aws iam list-attached-role-policies --role-name "$ROLE_NAME" --query 'AttachedPolicies[].PolicyName' --output text 2>&1) || ATT="ERR $ATT"
  INL=$(aws iam list-role-policies --role-name "$ROLE_NAME" --query PolicyNames --output text 2>&1) || INL="ERR $INL"
  if [[ "$ATT" == ERR* ]] || [[ "$INL" == ERR* ]]; then
    warn "cannot list the policies of role $ROLE_NAME (iam:ListAttachedRolePolicies / ListRolePolicies); quota not checked" "$(oneline "$ATT")" "$(oneline "$INL")"
  else
    ATT_L=$(tr '\t' '\n' <<< "$ATT" | grep -v '^None$' | grep . || true)
    HAVE_N=$(grep -c . <<< "$ATT_L" || true)
    ADD_N=0; ADD_L=""
    if tr '\t' '\n' <<< "$INL" | grep -qx "$P-ops"; then
      ok "ops policy $P-ops is an inline policy of role $ROLE_NAME (apply-policies.sh --inline)"
    else
      # the parts apply-policies.sh installs: the rendered ops policy split by size (lp_render + lp_ops_dedup + lp_ops_split, lib-lp.sh)
      # (__OPS_ROLE__ = this role's name, as apply-policies.sh <ops-role-name> rendered it: same size, same split)
      PARTS_L=$(LP_OPS_ROLE="$ROLE_NAME" lp_render "$LP_DIR/policy/ops-policy.json.tpl" /dev/stdout | lp_ops_dedup | lp_ops_split 2>/dev/null) || PARTS_L=""
      if [ -z "$PARTS_L" ]; then
        PARTS_L=$(grep -E "^$P-ops(-[0-9]+)?$" <<< "$ATT_L" || true); PARTS_L=${PARTS_L:-$P-ops}
        warn "cannot render lp/policy/ops-policy.json.tpl to count the ops policy parts; expecting: $(tr '\n' ' ' <<< "$PARTS_L" | sed "s/ *$//")"
      fi
      for p in $PARTS_L; do
        if grep -qx "$p" <<< "$ATT_L"; then ok "managed policy $p is attached to role $ROLE_NAME"
        else ADD_N=$((ADD_N + 1)); ADD_L="$ADD_L $p"
          fail "managed policy $p is not attached to role $ROLE_NAME" "the administrator runs lp/admin/apply-policies.sh $ROLE_NAME"; fi
      done
      for p in $(grep -E "^$P-ops(-[0-9]+)?$" <<< "$ATT_L" || true); do
        grep -qx "$p" <<< "$PARTS_L" || warn "managed policy $p is attached to role $ROLE_NAME but no longer part of the rendered ops policy ($(tr "\n" " " <<< "$PARTS_L" | sed "s/ *$//"))" \
          "stale from an earlier render (other lp.env / template); lp/admin/apply-policies.sh $ROLE_NAME detaches and deletes it"
      done
    fi
    TOT=$((HAVE_N + ADD_N))
    # IAM quota 'Managed policies per role' (L-0DA4ABF3): default 20, adjustable to 25 (IAM quotas page); older accounts may
    # still have 10. Read the applied value when possible (servicequotas:GetServiceQuota; the ops policy does not have it)
    QV=$(lp_mp_quota)
    QMSG="$ROLE_NAME: $HAVE_N attached + $ADD_N to add${ADD_L:+ (${ADD_L# })} = $TOT managed policies"
    QHINT=("attached now: $(tr '\n' ' ' <<< "$ATT_L")"
      "request a quota increase (region US East (N. Virginia)): Service Quotas console -> AWS Identity and Access Management (IAM) -> 'Managed policies per role'"
      "  or: aws service-quotas request-service-quota-increase --service-code iam --quota-code L-0DA4ABF3 --desired-value 25 --region us-east-1   (requests up to the maximum are approved automatically)"
      "  or detach a policy that is not needed (do NOT detach the policies nitrotpmpoc-* of the EKS sample if that deployment is in use)")
    if [ -n "$QV" ]; then
      if [ "$TOT" -le "$QV" ]; then ok "$QMSG, quota of this account $QV (Service Quotas L-0DA4ABF3)"
      else fail "$QMSG, over the quota of this account ($QV, Service Quotas L-0DA4ABF3)" "${QHINT[@]}"; fi
    elif [ "$TOT" -le 10 ]; then ok "$QMSG (fits any account: the quota is 20 by default, 10 in older accounts)"
    elif [ "$TOT" -le 20 ]; then warn "$QMSG: fits the default quota of 20 (current IAM docs), but older accounts may still have 10" \
      "cannot read the quota here (servicequotas:GetServiceQuota); ask the administrator to check: aws service-quotas get-service-quota --service-code iam --quota-code L-0DA4ABF3 --region us-east-1"
    else fail "$QMSG, over the default IAM quota of 20 per role" "${QHINT[@]}"; fi
  fi
else
  warn "no ops role (caller is not an assumed role); managed-policy count not checked" "as administrator: OPS_ROLE=<ops role name> lp/00-env-check.sh"
fi

# ---- existing resources -------------------------------------------------------------------------------------
sect "existing $PREFIX-* resources (must carry Project=$PREFIX)"
NRES=0
chk_tag() {   # chk_tag <kind> <name/id> <Project tag value or empty>
  NRES=$((NRES + 1))
  if [ "$3" = "$PREFIX" ]; then ok "$1 $2: Project=$PREFIX"
  else fail "$1 $2 has Project=${3:-<none>}, not $PREFIX" "lp/10-deploy.sh refuses to reuse it (require_project_tag) and would stop; it belongs to someone else:" \
    "use another PREFIX in lp/lp.env (the administrator re-runs lp/admin/apply-policies.sh), or have its owner remove / rename it"; fi
}
nores() { warn "cannot list $1" "$(oneline "$2")"; }
tagchk() {   # tagchk <kind> <name> <command printing the Project tag value (or None) ...>: read error -> WARN, else chk_tag
  local k="$1" nm="$2" v; shift 2
  if v=$("$@" 2>&1); then chk_tag "$k" "$nm" "$(sed 's/^None$//' <<< "$v")"
  elif [ "$k" = kms-key ] && grep -qE 'AccessDenied|not authorized' <<< "$v"; then
    # the ops policy reads only keys tagged Project=$PREFIX (ReadKmsOwn): AccessDenied = another / no Project tag
    chk_tag "$k" "$nm" "<not readable: AccessDenied, i.e. not Project=$PREFIX; a key created in the last minutes: run again>"
  else NRES=$((NRES + 1)); warn "cannot read the tags of $k $nm" "$(oneline "$v")" "it exists; lp/10-deploy.sh reuses it only if it carries Project=$PREFIX"; fi
}
# EC2 instances (Name tag), security groups, launch templates, AMIs
if OUT=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=$P-*" Name=instance-state-name,Values=pending,running,stopping,stopped \
        --query 'Reservations[].Instances[].[InstanceId, Tags[?Key==`Project`].Value | [0], Tags[?Key==`Name`].Value | [0]]' --output text 2>&1); then
  while read -r id pv nm; do [ -z "$id" ] || chk_tag instance "$id ($nm)" "${pv/None/}"; done <<< "$OUT"
else nores "EC2 instances" "$OUT"; fi
if OUT=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$P-*" \
        --query 'SecurityGroups[].[GroupId, Tags[?Key==`Project`].Value | [0], GroupName, VpcId]' --output text 2>&1); then
  while read -r id pv nm vp; do [ -z "$id" ] || chk_tag security-group "$id ($nm, $vp)" "${pv/None/}"; done <<< "$OUT"
else nores "security groups" "$OUT"; fi
if OUT=$(aws ec2 describe-launch-templates --filters "Name=launch-template-name,Values=$P-*" \
        --query 'LaunchTemplates[].[LaunchTemplateId, Tags[?Key==`Project`].Value | [0], LaunchTemplateName]' --output text 2>&1); then
  while read -r id pv nm; do [ -z "$id" ] || chk_tag launch-template "$id ($nm)" "${pv/None/}"; done <<< "$OUT"
else nores "launch templates" "$OUT"; fi
if OUT=$(aws ec2 describe-images --owners self --filters "Name=name,Values=$P-*" \
        --query 'Images[].[ImageId, Tags[?Key==`Project`].Value | [0], Name]' --output text 2>&1); then
  while read -r id pv nm; do [ -z "$id" ] || chk_tag ami "$id ($nm)" "${pv/None/}"; done <<< "$OUT"
else nores "AMIs" "$OUT"; fi
if OUT=$(aws autoscaling describe-auto-scaling-groups \
        --query "AutoScalingGroups[?starts_with(AutoScalingGroupName, '$P-')].[AutoScalingGroupName, Tags[?Key=='Project'].Value | [0]]" --output text 2>&1); then
  while read -r nm pv; do [ -z "$nm" ] || chk_tag asg "$nm" "${pv/None/}"; done <<< "$OUT"
else nores "Auto Scaling groups" "$OUT"; fi
# IAM roles + instance profiles: fixed names (the ops policy has no iam:ListRoles)
for r in "$P-builder-role" "$P-a-role" "$P-b-role" "$P-a-lab-role" "$P-b-lab-role"; do
  if OUT=$(aws iam get-role --role-name "$r" --query 'Role.[RoleName, PermissionsBoundary.PermissionsBoundaryArn]' --output text 2>&1); then
    tagchk role "$r" aws iam list-role-tags --role-name "$r" --query "Tags[?Key=='Project'].Value | [0]" --output text
    BND=$(awk '{print $2}' <<< "$OUT")
    [ "$BND" = "$BOUNDARY_ARN" ] || fail "role $r has the permissions boundary ${BND:-<none>}, not $BOUNDARY_ARN" "lp/10-deploy.sh refuses a role with another boundary (ensure_role_bounded); the administrator deletes the role (lp/90-cleanup.sh cannot, ops may not change boundaries)"
  elif ! grep -q NoSuchEntity <<< "$OUT"; then nores "role $r" "$OUT"; fi
  if OUT=$(aws iam get-instance-profile --instance-profile-name "$r" --query InstanceProfile.InstanceProfileName --output text 2>&1); then
    tagchk instance-profile "$r" aws iam list-instance-profile-tags --instance-profile-name "$r" --query "Tags[?Key=='Project'].Value | [0]" --output text
  elif ! grep -q NoSuchEntity <<< "$OUT"; then nores "instance profile $r" "$OUT"; fi
done
# KMS aliases alias/<P>-* -> tag of the target key
if OUT=$(aws kms list-aliases --query "Aliases[?starts_with(AliasName, 'alias/$P-')].[AliasName, TargetKeyId]" --output text 2>&1); then
  while read -r al kid; do
    [ -n "$al" ] || continue
    if [ -z "$kid" ] || [ "$kid" = None ]; then NRES=$((NRES + 1))
      warn "KMS alias $al has no target key" "lp/10-deploy.sh would create a new key and then fail on kms:CreateAlias (AlreadyExists); delete the alias (aws kms delete-alias --alias-name $al) or have its owner fix it"; continue; fi
    tagchk kms-key "$al ($kid)" aws kms list-resource-tags --key-id "$kid" --query "Tags[?TagKey=='Project'].TagValue | [0]" --output text
  done <<< "$OUT"
else nores "KMS aliases" "$OUT"; fi
# secrets <P>/*
if OUT=$(aws secretsmanager list-secrets --filters "Key=name,Values=$P/" \
        --query "SecretList[?starts_with(Name, '$P/')].[Name, Tags[?Key=='Project'].Value | [0]]" --output text 2>&1); then
  while read -r nm pv; do [ -z "$nm" ] || chk_tag secret "$nm" "${pv/None/}"; done <<< "$OUT"
  SECRET_NAMES=$(awk '{print $1}' <<< "$OUT")
else nores "secrets" "$OUT"; SECRET_NAMES="?"; fi
# S3 bucket (scheme B only: scheme A has no bucket and its ops policy no S3 permission, so no S3 call is made)
B="$P-$ACCOUNT-$REGION"
if [ "$SCHEME" = b ]; then
  if OUT=$(aws s3api get-bucket-tagging --bucket "$B" --output text --query "TagSet[?Key=='Project'].Value | [0]" 2>&1); then chk_tag bucket "$B" "${OUT/None/}"
  elif grep -q NoSuchTagSet <<< "$OUT"; then chk_tag bucket "$B" ""
  elif ! grep -q NoSuchBucket <<< "$OUT"; then nores "bucket $B (s3:GetBucketTagging)" "$OUT"; fi
fi
[ "$NRES" = 0 ] && ok "no $PREFIX-* resources yet (first deployment)"

# ---- secrets of the own apps (scheme A) ------------------------------------------------------------------
# An own app that reads a secret at start and finds none exits; systemd restarts it every 5 s (keyd: internal /
# ResourceNotFoundException). Seal BEFORE deploying: from zero lp/10-deploy.sh --only release-key, lp/biz/seal.sh, then
# lp/10-deploy.sh. Recorded seals: .state/sealed-a.list ("<secret> <app>", lp/biz/seal.sh); Secrets Manager <P>/a-<app>.*
# (the naming rule <app>.<key>) when the list above was readable. WARN only: an app may read no secret at all.
if [ "$SCHEME" = a ]; then
  sect "secrets of the own apps (scheme A)"
  NCA=0
  for a in $APPS; do
    case "$a" in wallet|web) continue ;; esac   # demo apps: lp/10-deploy.sh seals their secrets itself (step seal)
    NCA=$((NCA + 1))
    rec=$(awk -v a="$a" '$2 == a {print $1}' "$LP_ROOT/.state/sealed-a.list" 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')
    sm=""; [ "${SECRET_NAMES:-}" = "?" ] || sm=$(grep -E "^$P/a-$a\." <<< "${SECRET_NAMES:-}" | sed "s|^$P/a-||" | tr '\n' ' ' | sed 's/ *$//')
    if [ -n "$rec" ]; then ok "app $a: sealed secret(s) recorded in .state/sealed-a.list: $rec"
    elif [ -n "$sm" ]; then ok "app $a: secret(s) in Secrets Manager: $sm"
    else warn "app $a has no sealed secret yet; seal before deploying if it reads one" \
      "lp/biz/seal.sh --app $a --secret <name>   (it reads it as GET /v1/secrets/<name>; name e.g. $a.datasource.credential)" \
      "from zero: lp/10-deploy.sh --only release-key first (seal needs the release key), then seal, then lp/10-deploy.sh" \
      "$([ "${SECRET_NAMES:-}" = "?" ] && echo "(Secrets Manager could not be listed, see above; only .state/sealed-a.list was checked)" || echo "(checked: .state/sealed-a.list and Secrets Manager $P/a-$a.*)")"; fi
  done
  [ "$NCA" -gt 0 ] || ok "APPS has only demo apps ($APPS): their secrets are sealed by lp/10-deploy.sh"
fi

# ---- endpoints ----------------------------------------------------------------------------------------------
sect "endpoints (TCP 443 from this machine)"
tcp443() {
  if have timeout; then timeout 5 bash -c "exec 3<>/dev/tcp/$1/443" 2>/dev/null
  elif have curl; then curl -s -m 5 -o /dev/null "https://$1/" 2>/dev/null; rc=$?; [ $rc -ne 7 ] && [ $rc -ne 28 ] && [ $rc -ne 6 ]
  else bash -c "exec 3<>/dev/tcp/$1/443" 2>/dev/null; fi
}
S3H=""; [ "$SCHEME" = b ] && S3H="s3.$REGION.amazonaws.com"   # S3: scheme B only
for h in "sts.$REGION.amazonaws.com" "ec2.$REGION.amazonaws.com" "autoscaling.$REGION.amazonaws.com" "kms.$REGION.amazonaws.com" \
         "secretsmanager.$REGION.amazonaws.com" "ssm.$REGION.amazonaws.com" $S3H "iam.amazonaws.com" \
         "tagging.$REGION.amazonaws.com"; do
  if tcp443 "$h"; then ok "$h:443 reachable"
  else fail "$h:443 NOT reachable" "needs a route to the service (VPC interface/gateway endpoint with private DNS, or a proxy)"; fi
done

# ---- package ------------------------------------------------------------------------------------------------
sect "package files"
for d in infra/lib.sh infra/10-builder.sh infra/20-build.sh infra/30-upload.sh infra/60-asg.sh infra/70-release-key.sh \
         ci/seal-secret.sh keyd image/upload-raw.sh "image/$SCHEME"; do
  if [ -e "$LP_ROOT/$d" ]; then ok "package file present: $d"; else fail "package file missing: $d" "unpack the complete delivered archive"; fi
done
if [ "$SCHEME" = b ]; then
  for d in ci/sign-release.sh launcher; do
    if [ -e "$LP_ROOT/$d" ]; then ok "package file present: $d"; else fail "package file missing: $d" "unpack the complete delivered archive"; fi
  done
fi
finish
