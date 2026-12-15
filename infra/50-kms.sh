#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# KMS keys (LOCAL).  usage: infra/50-kms.sh sign | release <a|b>
#   sign:        ECC_NIST_P256 SIGN_VERIFY key alias/$PREFIX-sign (cosign signing key of scheme B releases), policy from
#                infra/policies/sign-key-policy.json.tpl (root kms:*; Sign/GetPublicKey/DescribeKey for the operator;
#                DenySignExceptSigner). Writes .state/cosign.pub (baked into the scheme B image); state SIGN_KEY_ARN.
#   release <s>: SYMMETRIC_DEFAULT key alias/$PREFIX-<s>-release, created with a BOOTSTRAP policy that allows nobody to
#                Decrypt (root kms:* + operator Encrypt/DescribeKey only). The attested policy is put by
#                infra/70-release-key.sh once the PCRs are known. State <S>_RELEASE_KEY_ARN.
# Operator = the caller, resolved by operator_arn (infra/lib.sh: IAM user ARN as is; assumed role -> the role's ARN incl.
# its path, from iam get-role).
# Idempotent: an existing alias is reused only if its key is tagged Project=$PREFIX (key is not recreated, its policy is
# not changed). Keys are tagged at creation (create-key --tags; the lp ops policy requires aws:RequestTag/Project); the
# alias is created right after with retry_denied (the tag takes a few seconds to count for aws:ResourceTag).
# The lockout safety check is never bypassed (root keeps kms:*).
source "$(dirname "$0")/lib.sh"

sha256_of() { (sha256sum "$@" 2>/dev/null || shasum -a 256 "$@") | awk '{print $1}'; }

sign_key() {
  local alias="alias/$PREFIX-sign" key_id op pol="$STATE/sign-key-policy.json"
  if key_id=$(aws kms describe-key --key-id "$alias" --query KeyMetadata.KeyId --output text 2>/dev/null); then
    log "$alias exists ($key_id)"; require_project_tag "$key_id" kms
  else
    op=$(operator_arn); log "operator (signer) principal: $op"
    sed -e "s|__ACCOUNT__|$ACCOUNT|g" -e "s|__OPERATOR_ARN__|$op|g" "$ROOT/infra/policies/sign-key-policy.json.tpl" > "$pol"
    jq -e . "$pol" >/dev/null || die "rendered sign-key policy is not valid JSON"
    key_id=$(aws kms create-key --key-spec ECC_NIST_P256 --key-usage SIGN_VERIFY \
               --description "$PREFIX cosign release signing key (scheme B)" --tags "TagKey=Project,TagValue=$PREFIX" \
               --policy "file://$pol" --query KeyMetadata.KeyId --output text)
    retry_denied aws kms create-alias --alias-name "$alias" --target-key-id "$key_id"   # (key tag authz of a new key: retried on AccessDenied)
    log "created $alias -> $key_id"
  fi
  SIGN_KEY_ARN=$(retry_denied aws kms describe-key --key-id "$key_id" --query KeyMetadata.Arn --output text)   # (ReadKmsOwn: tag of a new key)
  state_set SIGN_KEY_ARN "$SIGN_KEY_ARN"
  retry_denied "$COSIGN" public-key --key "awskms:///$SIGN_KEY_ARN" > "$STATE/cosign.pub.tmp" || die "cosign public-key failed"   # (key policy of a new key)
  mv "$STATE/cosign.pub.tmp" "$STATE/cosign.pub"
  echo "SIGN_KEY_ARN=$SIGN_KEY_ARN"
  retry_denied aws kms describe-key --key-id "$SIGN_KEY_ARN" --query 'KeyMetadata.[KeySpec,KeyUsage,KeyState]' --output text
  echo ".state/cosign.pub sha256=$(sha256_of "$STATE/cosign.pub")"
  cat "$STATE/cosign.pub"
}

release_key() {
  local s="$1" S alias key_id op pol
  case "$s" in a|b) ;; *) die "usage: $0 release <a|b>" ;; esac
  S=$(tr a-z A-Z <<<"$s"); alias="alias/$PREFIX-$s-release"; pol="$STATE/$s-release-bootstrap-policy.json"
  if key_id=$(aws kms describe-key --key-id "$alias" --query KeyMetadata.KeyId --output text 2>/dev/null); then
    log "$alias exists ($key_id)"; require_project_tag "$key_id" kms
  else
    op=$(operator_arn); log "operator principal: $op"
    jq -n --arg a "$ACCOUNT" --arg op "$op" '{Version:"2012-10-17",Statement:[
      {Sid:"Admin",Effect:"Allow",Principal:{AWS:"arn:aws:iam::\($a):root"},Action:"kms:*",Resource:"*"},
      {Sid:"AllowEncryptByKeyAdmin",Effect:"Allow",Principal:{AWS:$op},Action:["kms:Encrypt","kms:DescribeKey"],Resource:"*"},
      {Sid:"BootstrapDenyAllDecrypt",Effect:"Deny",Principal:"*",Action:["kms:Decrypt","kms:ReEncryptFrom","kms:ReEncryptTo"],Resource:"*"}]}' > "$pol"
    key_id=$(aws kms create-key --key-spec SYMMETRIC_DEFAULT --key-usage ENCRYPT_DECRYPT \
               --description "$PREFIX scheme $s attested release key (NitroTPM PCR4/PCR12/PCR13 + VPC)" \
               --tags "TagKey=Project,TagValue=$PREFIX" --policy "file://$pol" --query KeyMetadata.KeyId --output text)
    retry_denied aws kms create-alias --alias-name "$alias" --target-key-id "$key_id"   # (key tag authz of a new key: retried on AccessDenied)
    log "created $alias -> $key_id (bootstrap policy: no Decrypt; run infra/70-release-key.sh $s)"
  fi
  local arn; arn=$(retry_denied aws kms describe-key --key-id "$key_id" --query KeyMetadata.Arn --output text)   # (ReadKmsOwn: tag of a new key)
  state_set "${S}_RELEASE_KEY_ARN" "$arn"
  echo "${S}_RELEASE_KEY_ARN=$arn"
  retry_denied aws kms describe-key --key-id "$arn" --query 'KeyMetadata.[KeySpec,KeyUsage,KeyState]' --output text
}

case "${1:-}" in
  sign) sign_key ;;
  release) release_key "${2:-}" ;;
  *) die "usage: $0 sign | release <a|b>" ;;
esac
