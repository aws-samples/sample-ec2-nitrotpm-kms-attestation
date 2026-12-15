#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Preflight (LOCAL, read-only): AWS identity + region, local tools, subnets of $VPC with a NAT default route,
# NitroTPM support of $INSTANCE_TYPE and $MATRIX_TYPES (config.env, default "c8a.large m8i.large"), the resolved operator
# principal (operator_arn, infra/lib.sh: it is written into the key policies). Prints OK/FAIL/INFO per item into tests/out/00-preflight.txt (and stdout);
# last line "preflight: <n> failure(s)"; exit 1 if any FAIL.
source "$(dirname "$0")/lib.sh"
set +e   # keep going after a failed check; failures are tallied
OUT="$EVD/00-preflight.txt"; mkdir -p "$EVD"
FAILS=0
ok()   { printf 'OK    %-30s %s\n' "$1" "$2"; }
fail() { printf 'FAIL  %-30s %s\n' "$1" "$2"; FAILS=$((FAILS+1)); }
info() { printf 'INFO  %-30s %s\n' "$1" "$2"; }
{
  echo "== $PREFIX preflight $(date -u +%FT%TZ)"
  # --- AWS identity / region
  id=$(aws sts get-caller-identity --output json 2>&1)
  acct=$(jq -r .Account <<<"$id" 2>/dev/null)
  [ "$acct" = "$ACCOUNT" ] && ok account "$acct" || fail account "got '$acct', want $ACCOUNT"
  arn=$(jq -r .Arn <<<"$id" 2>/dev/null); [ -n "$arn" ] && ok caller "$arn" || fail caller "$id"
  op=$(operator_arn 2>&1) && ok operator-principal "$op (written into the key policies)" || fail operator-principal "$op"
  r=$(aws configure get region 2>/dev/null); ok region "AWS_REGION=$AWS_REGION (cli default: ${r:-none})"
  az=$(aws ec2 describe-availability-zones --query 'AvailabilityZones[0].RegionName' --output text 2>&1)
  [ "$az" = "$REGION" ] && ok region-reachable "$az" || fail region-reachable "$az"
  # --- local tools
  for t in jq python3 openssl; do
    p=$(command -v "$t") && ok "tool $t" "$p $("$t" --version 2>&1 | head -1)" || fail "tool $t" "not found"
  done
  [ "$(openssl version 2>/dev/null)" ] && info openssl-version "$(openssl version)"
  cv=$("$COSIGN" version 2>&1 | grep -i gitversion)
  grep -qE 'v2\.6\.' <<<"$cv" && ok cosign "$(tr -s ' ' <<<"$cv")" || fail cosign "need v2.6.x, got: ${cv:-not found ($COSIGN)}"
  # --- subnets in $VPC, default route via a NAT gateway
  for s in $SUBNETS; do
    v=$(aws ec2 describe-subnets --subnet-ids "$s" --query 'Subnets[0].[VpcId,AvailabilityZone,CidrBlock]' --output text 2>&1)
    if [ "$(cut -f1 <<<"$v")" = "$VPC" ]; then ok "subnet $s" "$(tr '\t' ' ' <<<"$v")"
    else fail "subnet $s" "not in $VPC: $v"; continue; fi
    rt=$(aws ec2 describe-route-tables --filters Name=association.subnet-id,Values="$s" \
           --query 'RouteTables[0].Routes[?DestinationCidrBlock==`0.0.0.0/0`] | [0].NatGatewayId' --output text 2>&1)
    if [ "$rt" = None ] || [ -z "$rt" ]; then   # no explicit association -> the VPC main route table
      rt=$(aws ec2 describe-route-tables --filters Name=vpc-id,Values="$VPC" Name=association.main,Values=true \
             --query 'RouteTables[0].Routes[?DestinationCidrBlock==`0.0.0.0/0`] | [0].NatGatewayId' --output text 2>&1)
    fi
    [[ "$rt" == nat-* ]] && ok "nat-route $s" "0.0.0.0/0 -> $rt" || fail "nat-route $s" "no 0.0.0.0/0 route to a NAT gateway ($rt)"
  done
  # --- NitroTPM support
  for t in "$INSTANCE_TYPE" ${MATRIX_TYPES:-c8a.large m8i.large}; do
    v=$(aws ec2 describe-instance-types --instance-types "$t" --query 'InstanceTypes[0].[NitroTpmSupport,join(`,`,NitroTpmInfo.SupportedVersions||`[]`)]' --output text 2>&1)
    [ "$(cut -f1 <<<"$v")" = supported ] && ok "nitrotpm $t" "$(tr '\t' ' ' <<<"$v")" || fail "nitrotpm $t" "$v"
  done
  v=$(aws ec2 describe-instance-types --instance-types m8a.metal-24xl --query 'InstanceTypes[0].NitroTpmSupport' --output text 2>&1)
  info "nitrotpm m8a.metal-24xl" "$v (expected unsupported; informational)"
  info builder-type "$BUILDER_TYPE"
  echo "preflight: $FAILS failure(s)"
} 2>&1 | tee "$OUT"
grep -q '^preflight: 0 failure(s)$' "$OUT"
