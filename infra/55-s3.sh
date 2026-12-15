#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# S3 bucket for scheme B releases (LOCAL): $PREFIX-$ACCOUNT-$REGION, tagged Project=$PREFIX, Block Public Access all on,
# versioning enabled, bucket policy denying non-TLS requests. (Tagging right after create-bucket: the lp ops policy
# scopes s3:PutBucketTagging by the bucket name, not by a request tag.) Idempotent (an existing bucket of ours is reused; settings are (re)applied).
# State B_BUCKET (baked into the scheme B image as apps.json "bucket").
source "$(dirname "$0")/lib.sh"
B="$PREFIX-$ACCOUNT-$REGION"
if aws s3api head-bucket --bucket "$B" --expected-bucket-owner "$ACCOUNT" 2>/dev/null; then
  aws s3api get-bucket-tagging --bucket "$B" --query "TagSet[?Key=='Project'].Value" --output text 2>/dev/null | grep -qx "$PREFIX" \
    || die "bucket $B exists but is not tagged Project=$PREFIX; refusing to touch it"
  log "bucket $B exists"
else
  aws s3api create-bucket --bucket "$B" --create-bucket-configuration "LocationConstraint=$REGION" >/dev/null
  log "created bucket $B"
fi
aws s3api put-bucket-tagging --bucket "$B" --tagging "TagSet=[{Key=Project,Value=$PREFIX}]"
aws s3api put-public-access-block --bucket "$B" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-versioning --bucket "$B" --versioning-configuration Status=Enabled
POL=$(jq -nc --arg b "$B" '{Version:"2012-10-17",Statement:[{Sid:"DenyNonTLS",Effect:"Deny",Principal:"*",Action:"s3:*",
  Resource:["arn:aws:s3:::\($b)","arn:aws:s3:::\($b)/*"],Condition:{Bool:{"aws:SecureTransport":"false"}}}]}')
aws s3api put-bucket-policy --bucket "$B" --policy "$POL"
state_set B_BUCKET "$B"
echo "B_BUCKET=$B"
aws s3api get-public-access-block --bucket "$B" --query PublicAccessBlockConfiguration --output json
aws s3api get-bucket-versioning --bucket "$B" --output json
aws s3api get-bucket-tagging --bucket "$B" --output json
aws s3api get-bucket-policy --bucket "$B" --query Policy --output text | jq -c .
