#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# tests/lp-lib-selftest.sh - offline self-test of lp/lib-lp.sh (no AWS). Prints PASS/FAIL per case; exit 1 on failure.
# Works on a copy of lp/lib-lp.sh in a temporary tree, so the repo's config.env is never touched.
set -u
SRC="$(cd "$(dirname "$0")/.." && pwd)/lp/lib-lp.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/lp"; cp "$SRC" "$T/lp/lib-lp.sh"
fails=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; fails=$((fails + 1)); }

base() {   # minimal valid lp.env
  cat <<'EOF'
REGION=ap-northeast-1
ACCOUNT=12345678""9012
VPC=vpc-xxxxxxxxxxxxxxxxx
SUBNETS="subnet-xxxxxxxx subnet-yyyyyyyy"
BUILDER_SUBNET=subnet-xxxxxxxx
EOF
}
# load <envfile> [cmd]: source the lib, run lp_load_env and cmd in a fresh bash (cwd = temp tree)
load() { (cd "$T" && LP_ENV="$1" bash -c 'source lp/lib-lp.sh; lp_load_env; '"${2:-true}" 2>&1); }

# 1. defaults
base > "$T/ok.env"
o=$(load "$T/ok.env" 'echo "$PREFIX|$SCHEME|$ENABLE_SSM|$APPS|$INSTANCE_TYPE|$BUILDER_TYPE|$COSIGN|$BOUNDARY_ARN"')
[ "$o" = "nitrotpmec2|a|false|wallet web|m8a.large|c7i.2xlarge|cosign|arn:aws:iam::123456789012:policy/nitrotpmec2-boundary" ] \
  && pass "defaults applied" || fail "defaults applied (got: $o)"

# 2. bad values rejected with lp_fatal (exit 1 and a FAIL: line)
bad() {   # bad <name> <lp.env line>
  { base; echo "$2"; } > "$T/bad.env"
  o=$(load "$T/bad.env"); rc=$?
  if [ "$rc" -eq 1 ] && grep -q 'FAIL: ' <<<"$o"; then pass "rejected $1"; else fail "rejected $1 (rc=$rc: $o)"; fi
}
bad 'PREFIX=Bad'          'PREFIX=Bad'
bad 'PREFIX=x'            'PREFIX=x'
bad 'SCHEME=c'            'SCHEME=c'
bad 'ENABLE_SSM=yes'      'ENABLE_SSM=yes'
bad 'APPS=""'             'APPS=""'
bad 'APPS="  "'           'APPS="  "'
bad 'APPS="../x"'         'APPS="../x"'
bad 'SUBNETS="   "'       'SUBNETS="   "'
bad 'SUBNETS=bogus'       'SUBNETS="subnet-xxxxxxxx bogus"'
bad 'COSIGN with space'   'COSIGN="/opt/my cosign"'
bad 'COSIGN with ;'       'COSIGN="cosign;id"'
bad 'COSIGN with $()'     "COSIGN='\$(id)'"
bad 'COSIGN with backtick' "COSIGN='\`id\`'"
bad 'COSIGN with quote'   "COSIGN=\"co'sign\""
bad 'COSIGN with |'       'COSIGN="cosign|id"'
bad 'COSIGN with backslash' 'COSIGN="co\\sign"'
bad 'EXTRA_PACKAGES with ;' 'EXTRA_PACKAGES="java-21-amazon-corretto-headless;id"'
bad 'EXTRA_PACKAGES leading -' 'EXTRA_PACKAGES="-y"'
bad 'EXTRA_PACKAGES with /'  'EXTRA_PACKAGES="../x"'
{ base; echo 'EXTRA_PACKAGES="  java-21-amazon-corretto-headless   gcc-c++ "'; } > "$T/xp.env"; rm -f "$T/config.env"
o=$(load "$T/xp.env" 'lp_gen_config; echo "$EXTRA_PACKAGES|$(grep ^EXTRA_PACKAGES= "$LP_ROOT/config.env")"')
[ "$o" = 'java-21-amazon-corretto-headless gcc-c++|EXTRA_PACKAGES="java-21-amazon-corretto-headless gcc-c++"' ] \
  && pass "EXTRA_PACKAGES accepted, normalised, written to config.env" || fail "EXTRA_PACKAGES accepted, normalised, written to config.env (got: $o)"
rm -f "$T/config.env"

# 2b. only known variable names (LP_ENV_KEYS): an unknown key or a typo stops lp_load_env; all keys of lp.env.example
# (commented optional ones uncommented) are accepted
unk() {   # unk <label> <lp.env line> <name expected in the message>
  { base; echo "$2"; } > "$T/unk.env"
  o=$(load "$T/unk.env"); rc=$?
  if [ "$rc" -eq 1 ] && grep -q "FAIL: unknown variable(s) in .*: $3 (allowed: PREFIX " <<<"$o"; then pass "rejected $1"; else fail "rejected $1 (rc=$rc: $o)"; fi
}
unk 'unknown key FOO=1' 'FOO=1' FOO
unk 'typo SHEME=b' 'SHEME=b' SHEME
unk 'typo with export / indentation' '  export APS="wallet"' APS
{ base; echo '# SHEME=b is only a comment'; echo 'SCHEME=b   # trailing comment'; } > "$T/cmt.env"
o=$(load "$T/cmt.env" 'echo "$SCHEME"'); [ "$o" = b ] && pass "comment lines are not assignments" || fail "comment lines are not assignments (got: $o)"
sed -E 's/^#([A-Z_]+=)/\1/; s/<your-12-digit-account-id>/12345678""9012/' "$(dirname "$SRC")/lp.env.example" > "$T/example.env"   # the example holds a placeholder instead of an account id
n=$(grep -cE '^[A-Z_]+=' "$T/example.env")
o=$(load "$T/example.env" 'echo "$SCHEME|$EXTRA_PACKAGES|$COSIGN"'); rc=$?
[ "$rc" -eq 0 ] && [ "$o" = "a|java-17-amazon-corretto-headless|cosign" ] && [ "$n" -ge 13 ] \
  && pass "all $n keys of lp.env.example accepted" || fail "all keys of lp.env.example accepted (rc=$rc n=$n: $o)"
{ base; echo 'MATRIX_TYPES="c8a.large m8i.large"'; } > "$T/mx.env"
o=$(load "$T/mx.env" 'echo "$MATRIX_TYPES"'); [ "$o" = "c8a.large m8i.large" ] && pass "MATRIX_TYPES accepted" || fail "MATRIX_TYPES accepted (got: $o)"

# 3. a valid COSIGN path is accepted and round-trips through config.env (sourced like infra/lib.sh does)
{ base; echo 'COSIGN=/usr/local/bin/cosign-v2.4'; } > "$T/cos.env"
rm -f "$T/config.env"
o=$(load "$T/cos.env" 'lp_gen_config; set -a; . "$LP_ROOT/config.env"; set +a; echo "$COSIGN|$SUBNETS|$APPS"')
[ "$o" = "/usr/local/bin/cosign-v2.4|subnet-xxxxxxxx subnet-yyyyyyyy|wallet web" ] \
  && pass "COSIGN path accepted, config.env sources back" || fail "COSIGN path accepted, config.env sources back (got: $o)"

# 4. LP_ENV (relative) kept, absolute, across a nested lp script
{ base; echo 'PREFIX=nitrotpmec2a'; } > "$T/lp/second.env"
o=$(cd "$T" && T="$T" LP_ENV=lp/second.env LP_FOO=x bash -c \
  'source lp/lib-lp.sh; lp_load_env; echo "$PREFIX|$LP_ENV|${LP_FOO-unset}"; cd /; bash -c "source $T/lp/lib-lp.sh; lp_load_env; echo \$PREFIX"' 2>&1)
[ "$o" = "nitrotpmec2a|$(cd "$T" && pwd)/lp/second.env|unset
nitrotpmec2a" ] && pass "LP_ENV preserved across nested lp_load_env" || fail "LP_ENV preserved across nested lp_load_env (got: $o)"

# 5. lp_gen_config: refuses a hand-written config.env; no-op when unchanged
echo 'PREFIX=hand' > "$T/config.env"
o=$(load "$T/ok.env" 'lp_gen_config'); rc=$?
{ [ "$rc" -eq 1 ] && grep -q 'not generated by lp' <<<"$o" && [ "$(cat "$T/config.env")" = 'PREFIX=hand' ]; } \
  && pass "lp_gen_config refuses hand-written config.env" || fail "lp_gen_config refuses hand-written config.env (rc=$rc: $o)"
rm -f "$T/config.env"
load "$T/ok.env" 'lp_gen_config' >/dev/null
touch -t 0001010000 "$T/config.env"; before=$(ls -l "$T/config.env")
o=$(load "$T/ok.env" 'lp_gen_config'); rc=$?
[ "$rc" -eq 0 ] && [ "$(ls -l "$T/config.env")" = "$before" ] \
  && pass "lp_gen_config is a no-op when unchanged" || fail "lp_gen_config is a no-op when unchanged (rc=$rc: $o)"

# 6. deployment evidence goes to lp/out/run, never into tests/out (the evidence of the test scripts); infra/lib.sh honours it
mkdir -p "$T/infra"; cp "$(dirname "$SRC")/../infra/lib.sh" "$T/infra/lib.sh"
o=$(load "$T/ok.env" 'source infra/lib.sh; echo "$EVIDENCE_DIR|$EVD"')
R="$(cd "$T" && pwd)"
[ "$o" = "$R/lp/out/run|$R/lp/out/run" ] && pass "EVIDENCE_DIR=lp/out/run, infra EVD follows it" || fail "EVIDENCE_DIR=lp/out/run, infra EVD follows it (got: $o)"
o=$(cd "$T" && env -u EVIDENCE_DIR bash -c 'source infra/lib.sh; echo "$EVD"' 2>&1)
[ "$o" = "$R/tests/out" ] && pass "infra EVD defaults to tests/out outside lp" || fail "infra EVD defaults to tests/out outside lp (got: $o)"

# 7. lp_render is scheme-aware (lp/policy/*.tpl markers "LpScheme" / "[a]" "[b]"): SCHEME=a (the default) renders no S3
# action, no sign-key alias and no scheme B instance statement; SCHEME=b renders them and no scheme A instance statement
PD="$(dirname "$SRC")/policy"
rend() {   # rend <SCHEME or ""> <template>: rendered JSON, compact
  { base; [ -z "$1" ] || echo "SCHEME=$1"; } > "$T/sc.env"
  load "$T/sc.env" "lp_render '$PD/$2' /dev/stdout | jq -c ."
}
for sc in "" a b; do
  o=$(rend "$sc" ops-policy.json.tpl); bo=$(rend "$sc" boundary-policy.json.tpl)
  got="$(jq -r '[.Statement[].Action] | flatten | map(select(startswith("s3:"))) | length' <<<"$o" 2>&1)"
  got="$got $(grep -c 'alias/nitrotpmec2-sign' <<<"$o") $(jq -r '[.Statement[].Sid | select(startswith("InstA") or startswith("InstB"))] | join(",")' <<<"$bo" 2>&1)"
  got="$got $(grep -cE 'LpScheme|"\[[ab]\]' <<<"$o$bo")"
  case "${sc:-a}" in a) want="0 0 InstASecrets,InstADecrypt 0" ;; b) want="16 1 InstBSecrets,InstBDecrypt,InstBReleases 0" ;; esac
  [ "$got" = "$want" ] && pass "lp_render SCHEME=${sc:-<unset>}: s3 actions / sign alias / instance statements / markers = $got" \
    || fail "lp_render SCHEME=${sc:-<unset>} (got: $got, want: $want)"
done

[ "$fails" -eq 0 ] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
