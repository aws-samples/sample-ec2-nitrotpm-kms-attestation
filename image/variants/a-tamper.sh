#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Variant patch (infra/20-build.sh VARIANT_PATCH) for case 7 / scheme A: "tampered business program".
#   VARIANT_PATCH=image/variants/a-tamper.sh bash infra/20-build.sh a prod tamper
# Only difference to `a prod`: /opt/apps/wallet/bin/demo-app gets ONE extra comment line at its end (no behaviour change).
set -euo pipefail
D=${1:?usage: a-tamper.sh <staged desc dir>}
F="$D/root/opt/apps/wallet/bin/demo-app"
[ -f "$F" ] || { echo "a-tamper: $F missing" >&2; exit 1; }
n0=$(wc -l < "$F")
printf '%s\n' '# __PREFIX__ case 7 tamper: one extra comment line (no functional change)' >> "$F"
[ "$(wc -l < "$F")" -eq $((n0 + 1)) ] || { echo "a-tamper: line count not +1" >&2; exit 1; }
