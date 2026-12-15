#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Instance roles + instance profiles (LOCAL). For each scheme s in a b:
#   $PREFIX-<s>-role      (prod images)  trust ec2.amazonaws.com, instance profile of the same name
#   $PREFIX-<s>-lab-role  (LAB images)   same inline policy + AmazonSSMManagedInstanceCore
# Inline policy $PREFIX-<s>-instance (the only permissions):
#   secretsmanager:GetSecretValue on arn:aws:secretsmanager:$REGION:$ACCOUNT:secret:$PREFIX/<s>-*
#   kms:Decrypt on <S>_RELEASE_KEY_ARN (infra/50-kms.sh release <s>), or, while that is not known yet, on keys tagged
#     Project=$PREFIX (re-run this script after 50-kms.sh release to narrow it)
#   scheme B only: s3:GetObject on arn:aws:s3:::$B_BUCKET/releases/*  (B_BUCKET from infra/55-s3.sh; without B_BUCKET
#   scheme B is skipped with a warning, so scheme A alone needs no bucket)
# Idempotent: existing roles / profiles are reused, the inline policy is (re)put. State <S>_ROLE_ARN, <S>_LAB_ROLE_ARN.
# Roles are created with the permissions boundary $PERMISSIONS_BOUNDARY (config.env, set by lp/lib-lp.sh); an existing role
# that is not tagged Project=$PREFIX or has another (or no) boundary is refused (ensure_role_bounded, infra/lib.sh).
# IAM_ONLY=<s>:<prod|lab> (lp/10-deploy.sh): only that ONE role of scheme <s> (prod: $PREFIX-<s>-role, lab:
# $PREFIX-<s>-lab-role + AmazonSSMManagedInstanceCore); state only its ARN variable.
source "$(dirname "$0")/lib.sh"
TRUST='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
SSM_POLICY=arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
ensure_role() {   # <role-name>
  local r="$1"
  ensure_role_bounded "$r" "$TRUST" "$PREFIX EC2 instance role"
  if aws iam get-instance-profile --instance-profile-name "$r" >/dev/null 2>&1; then
    log "instance profile $r exists"; require_project_tag "$r" instance-profile
  else
    aws iam create-instance-profile --instance-profile-name "$r" --tags "$(tags)" >/dev/null
    retry_denied aws iam add-role-to-instance-profile --instance-profile-name "$r" --role-name "$r"
    log "created instance profile $r"; NEW_PROFILE=1
  fi
}
NEW_PROFILE=0; ONLY_S=; ONLY_P=
if [ -n "${IAM_ONLY:-}" ]; then
  [[ "$IAM_ONLY" =~ ^(a|b):(prod|lab)$ ]] || die "IAM_ONLY must be <a|b>:<prod|lab> (got '$IAM_ONLY')"
  ONLY_S=${IAM_ONLY%%:*}; ONLY_P=${IAM_ONLY##*:}
fi
for s in a b; do
  [ -z "$ONLY_S" ] || [ "$s" = "$ONLY_S" ] || continue
  if [ "$s" = b ] && [ -z "${B_BUCKET:-}" ]; then
    log "WARN: B_BUCKET not in state: scheme B roles skipped (run infra/55-s3.sh, then this script again)"; continue
  fi
  S=$(tr a-z A-Z <<<"$s"); KEYVAR="${S}_RELEASE_KEY_ARN"; KEY="${!KEYVAR:-}"
  if [ -n "$KEY" ]; then
    KMS=$(jq -nc --arg k "$KEY" '{Sid:"DecryptReleaseKey",Effect:"Allow",Action:"kms:Decrypt",Resource:$k}')
  else
    log "WARN: $KEYVAR not in state: kms:Decrypt scoped to keys tagged Project=$PREFIX (re-run after infra/50-kms.sh release $s)"
    KMS=$(jq -nc --arg r "$REGION" --arg a "$ACCOUNT" --arg p "$PREFIX" '{Sid:"DecryptProjectKeys",Effect:"Allow",
      Action:"kms:Decrypt",Resource:"arn:aws:kms:\($r):\($a):key/*",Condition:{StringEquals:{"aws:ResourceTag/Project":$p}}}')
  fi
  POL=$(jq -nc --arg r "$REGION" --arg a "$ACCOUNT" --arg p "$PREFIX" --arg s "$s" --argjson kms "$KMS" \
    '{Version:"2012-10-17",Statement:[{Sid:"ReadSchemeSecrets",Effect:"Allow",Action:"secretsmanager:GetSecretValue",
      Resource:"arn:aws:secretsmanager:\($r):\($a):secret:\($p)/\($s)-*"}, $kms]}')
  if [ "$s" = b ]; then
    POL=$(jq -c --arg b "$B_BUCKET" '.Statement += [{Sid:"GetReleases",Effect:"Allow",Action:"s3:GetObject",
      Resource:"arn:aws:s3:::\($b)/releases/*"}]' <<<"$POL")
  fi
  if [ -n "$ONLY_P" ]; then
    if [ "$ONLY_P" = lab ]; then r="$PREFIX-$s-lab-role"; RV="${S}_LAB_ROLE_ARN"; else r="$PREFIX-$s-role"; RV="${S}_ROLE_ARN"; fi
    ensure_role "$r"
    retry_denied aws iam put-role-policy --role-name "$r" --policy-name "$PREFIX-$s-instance" --policy-document "$POL"   # (tag-based IAM authz)
    log "inline policy $PREFIX-$s-instance put on $r: $POL"
    [ "$ONLY_P" != lab ] || retry_denied aws iam attach-role-policy --role-name "$r" --policy-arn "$SSM_POLICY"
    state_set "$RV" "$(aws iam get-role --role-name "$r" --query Role.Arn --output text)"
    echo "$RV=${!RV}"
    continue
  fi
  for r in "$PREFIX-$s-role" "$PREFIX-$s-lab-role"; do
    ensure_role "$r"
    retry_denied aws iam put-role-policy --role-name "$r" --policy-name "$PREFIX-$s-instance" --policy-document "$POL"   # (tag-based IAM authz)
    log "inline policy $PREFIX-$s-instance put on $r: $POL"
  done
  retry_denied aws iam attach-role-policy --role-name "$PREFIX-$s-lab-role" --policy-arn "$SSM_POLICY"
  state_set "${S}_ROLE_ARN" "$(aws iam get-role --role-name "$PREFIX-$s-role" --query Role.Arn --output text)"
  state_set "${S}_LAB_ROLE_ARN" "$(aws iam get-role --role-name "$PREFIX-$s-lab-role" --query Role.Arn --output text)"
  echo "${S}_ROLE_ARN=$(eval echo \$${S}_ROLE_ARN) ${S}_LAB_ROLE_ARN=$(eval echo \$${S}_LAB_ROLE_ARN)"
done
[ "$NEW_PROFILE" = 0 ] || { log "waiting 15 s for IAM propagation of new instance profiles"; sleep 15; }
