#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# usage: ci/seal-secret.sh <scheme a|b> <name> <app> <plaintext-file>
# Encrypts <plaintext-file> under the scheme's release key with encryption context app=<app> and stores the
# ciphertext as Secrets Manager secret $PREFIX/<scheme>-<name> (an existing secret must be tagged Project=$PREFIX).
# SEAL_KEY_ARN=<key> overrides the key.
source "$(dirname "$0")/../infra/lib.sh"
[ $# -eq 4 ] || die "usage: $0 <scheme a|b> <name> <app> <plaintext-file>"
SCHEME="$1"; NAME="$2"; APP="$3"; PT="$4"
case "$SCHEME" in
  a) DEFAULT_KEY="${A_RELEASE_KEY_ARN:-}" ;;
  b) DEFAULT_KEY="${B_RELEASE_KEY_ARN:-}" ;;
  *) die "scheme must be a or b: $SCHEME" ;;
esac
[[ "$APP" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "bad app name: $APP"
# same rule as keyd secret_prefix mapping (keyd/keyd/server.py): letters, digits, ".", "_", "-", max 128, no ".."
[[ "$NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ && "$NAME" != *..* ]] || die "bad secret name: $NAME"
[ -f "$PT" ] || die "no plaintext file: $PT"
KEY="${SEAL_KEY_ARN:-$DEFAULT_KEY}"; [ -n "$KEY" ] || die "no release key for scheme $SCHEME (run infra/50-kms.sh release $SCHEME)"
SID="$PREFIX/$SCHEME-$NAME"; CT="$STATE/$SCHEME-$NAME.ct"
aws kms encrypt --key-id "$KEY" --encryption-context app="$APP" --plaintext "fileb://$PT" \
    --query CiphertextBlob --output text | base64 -d > "$CT"
if aws secretsmanager describe-secret --secret-id "$SID" >/dev/null 2>&1; then
  require_project_tag "$SID" secret   # an existing secret of the same name is overwritten only if it is ours
  aws secretsmanager put-secret-value --secret-id "$SID" --secret-binary "fileb://$CT" >/dev/null
else
  aws secretsmanager create-secret --name "$SID" --secret-binary "fileb://$CT" --tags "$(tags)" >/dev/null
fi
log "sealed $NAME for app=$APP into secret $SID under $KEY (ciphertext only)"
