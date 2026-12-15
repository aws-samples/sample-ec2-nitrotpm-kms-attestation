#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Client example (curl): read secret <name> from keyd and print only sha256 + length (never the plaintext).
# Must run inside an app-<app>.service unit (keyd refuses other callers). Usage: curl.sh [name]  (default $SECRET/$APP)
set -euo pipefail
NAME=${1:-${SECRET:-${APP:-}}}
[ -n "$NAME" ] || { echo "usage: $0 <secret-name> (or set SECRET / APP)" >&2; exit 2; }
SOCK=${KEYD_SOCKET:-/run/keyd/sock/keyd.sock}
TMP=$(mktemp); trap 'rm -f "$TMP"' EXIT
CODE=$(curl -s -o "$TMP" -w '%{http_code}' --unix-socket "$SOCK" "http://localhost/v1/secrets/$NAME")
if [ "$CODE" = 200 ]; then
  echo "{\"secret\":\"$NAME\",\"status\":200,\"sha256\":\"$(sha256sum "$TMP" | cut -d' ' -f1)\",\"len\":$(stat -c %s "$TMP")}"
else
  ERR=$(cat "$TMP")   # keyd error body is JSON {"reason","detail"}
  echo "{\"secret\":\"$NAME\",\"status\":$CODE,\"error\":${ERR:-null}}"
  exit 1
fi
