#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Variant patch (infra/20-build.sh VARIANT_PATCH) for case 9A / infra/80-release-update.sh: "new release of the image".
#   VARIANT_PATCH=image/variants/a-prod2.sh bash infra/20-build.sh a prod prod2
# Only difference to `a prod`: the demo app of both services prints version "2" (VERSION = "1" -> VERSION = "2" in
# /opt/apps/wallet/bin/demo-app and /opt/apps/web/bin/demo-app; one line each).
set -euo pipefail
D=${1:?usage: a-prod2.sh <staged desc dir>}
for a in wallet web; do
  F="$D/root/opt/apps/$a/bin/demo-app"
  [ "$(grep -cx 'VERSION = "1"' "$F")" = 1 ] || { echo "a-prod2: $F has no single VERSION = \"1\" line" >&2; exit 1; }
  sed 's/^VERSION = "1"$/VERSION = "2"/' "$F" > "$F.tmp" && cat "$F.tmp" > "$F" && rm -f "$F.tmp"   # cat keeps the mode
  [ "$(grep -cx 'VERSION = "2"' "$F")" = 1 ] || { echo "a-prod2: VERSION not set in $F" >&2; exit 1; }
done
