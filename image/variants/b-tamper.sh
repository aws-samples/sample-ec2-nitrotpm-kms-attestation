#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Variant patch (infra/20-build.sh VARIANT_PATCH) for case 7 / scheme B: "image with a different cosign.pub".
#   VARIANT_PATCH=image/variants/b-tamper.sh bash infra/20-build.sh b prod tamper
# Only difference to `b prod`: /etc/<PREFIX>/cosign.pub is the public key of a LOCAL attacker key pair
# ($STATE/tamper/attacker.pub, made by tests/tamper.sh b with cosign generate-key-pair) instead of the CI sign key.
# Launcher code, apps.json (same bucket / releases/ prefix) and everything else are unchanged.
set -euo pipefail
D=${1:?usage: b-tamper.sh <staged desc dir>}
P="${STATE:?STATE not set}/tamper/attacker.pub"
F="$D/root/etc/${PREFIX:?PREFIX not set}/cosign.pub"   # file names are already rendered at this point
[ -s "$P" ] || { echo "b-tamper: $P missing (tests/tamper.sh b creates it)" >&2; exit 1; }
[ -f "$F" ] || { echo "b-tamper: $F missing" >&2; exit 1; }
cmp -s "$P" "$F" && { echo "b-tamper: attacker key equals the baked key" >&2; exit 1; }
cat "$P" > "$F"
