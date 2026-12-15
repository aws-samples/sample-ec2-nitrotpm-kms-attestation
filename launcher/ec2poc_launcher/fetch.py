# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# launcher/ec2poc_launcher/fetch.py
"""Release objects from S3. Any failure (missing key, access denied, network) -> LaunchError('fetch-failed')."""
from .manifest import LaunchError


class S3Fetch:
    def __init__(self, s3_client, bucket: str):
        self.s3, self.bucket = s3_client, bucket

    def get(self, key: str) -> bytes:
        try:
            return self.s3.get_object(Bucket=self.bucket, Key=key)["Body"].read()
        except Exception as e:  # botocore ClientError / BotoCoreError; keep the module importable without boto3
            code = getattr(e, "response", {}).get("Error", {}).get("Code", type(e).__name__)
            raise LaunchError("fetch-failed", f"s3://{self.bucket}/{key}: {code}")
