#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC1090  # lp.env is a file of the user, sourced by name
# lp/lib-lp.sh - helpers shared by lp/*.sh and lp/admin/*.sh. Source it; sourcing does not touch AWS.
# Written for bash >= 3.2 (macOS) and 4.2 (Amazon Linux 2 ops machine).
LP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LP_ROOT="$(cd "$LP_DIR/.." && pwd)"
lp_err()   { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
lp_fatal() { lp_err "FAIL: $*"; exit 1; }

# LP_NOTFOUND_RE (grep -E): error codes that mean "the resource does not exist", matched on the code in
# "An error occurred (<code>) ..." (never on free text): EC2 <Thing>.NotFound (InvalidInstanceID.NotFound,
# InvalidAMIID.NotFound, InvalidLaunchTemplateId.NotFound, ...), the two launch-template codes that do not end in .NotFound,
# InvalidAMIID.Unavailable (deregistered), IAM NoSuchEntity, KMS NotFoundException, Secrets Manager
# ResourceNotFoundException, SSM ParameterNotFound, S3 NoSuch* and head-* (404). Anything else (AccessDenied, Throttling,
# *.Malformed, validation errors) is an error, never "absent". The one definition: lp/10-deploy.sh, lp/90-cleanup.sh, lp/biz/*.
# shellcheck disable=SC2034  # (used by the scripts that source this file)
LP_NOTFOUND_RE='\(([A-Za-z0-9]+\.)+NotFound\)|\(InvalidLaunchTemplateName\.NotFoundException\)|\(InvalidLaunchTemplateId\.VersionNotFound\)|\(InvalidAMIID\.Unavailable\)|\((NoSuchEntity|NotFoundException|ResourceNotFoundException|ParameterNotFound|NoSuchBucket|NoSuchKey|NoSuchTagSet|NoSuchBucketPolicy|NoSuchPublicAccessBlockConfiguration|404)\)'

# LP_ENV_KEYS: the only variable names lp.env may set (lp_load_env stops on any other name: typos, unknown settings).
# MATRIX_TYPES: read by infra/00-preflight.sh (instance-type matrix test).
LP_ENV_KEYS="PREFIX REGION ACCOUNT VPC SUBNETS BUILDER_SUBNET INSTANCE_TYPE BUILDER_TYPE COSIGN SCHEME ENABLE_SSM APPS EXTRA_PACKAGES MATRIX_TYPES"

# lp_load_env: read lp/lp.env (or $LP_ENV), apply defaults, validate. Exports PREFIX REGION ACCOUNT VPC SUBNETS
# BUILDER_SUBNET INSTANCE_TYPE BUILDER_TYPE COSIGN SCHEME ENABLE_SSM APPS EXTRA_PACKAGES BOUNDARY_ARN AWS_REGION AWS_DEFAULT_REGION.
lp_load_env() {
  local f="${LP_ENV:-$LP_DIR/lp.env}" keep="${LP_ENV:+1}" v s a re
  [ -f "$f" ] || lp_fatal "no $f (copy lp/lp.env.example to lp/lp.env and edit it)"
  f="$(cd "$(dirname "$f")" && pwd)/$(basename "$f")"   # absolute, so nested lp scripts read the same file
  # lp.env and .state/state.env are the only sources: drop same-named variables that happen to be exported in the
  # caller's shell (e.g. left over from an earlier `load` of another deployment)
  unset PREFIX REGION ACCOUNT VPC SUBNETS BUILDER_SUBNET INSTANCE_TYPE BUILDER_TYPE COSIGN SCHEME ENABLE_SSM APPS EXTRA_PACKAGES \
        MATRIX_TYPES PERMISSIONS_BOUNDARY BOUNDARY_ARN 2>/dev/null || true
  # (SS is not unset: it is the caller's override of the SSM helper, see infra/20-build.sh)
  unset BUILDER_ID BUILDER_ROLE BUILDER_SG B_BUCKET INST_SG SIGN_KEY_ARN 2>/dev/null || true
  for v in $(compgen -e); do case "$v" in A_*|B_*|LP_*) unset "$v" ;; esac; done
  # only known names may be set in lp.env: a typo (SHEME=b) or a variable this version does not read must not be
  # ignored silently (assignment names parsed from the file, comments and blank lines skipped)
  local bad="" n
  for n in $(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=.*/\2/p' "$f"); do
    case " $LP_ENV_KEYS " in *" $n "*) ;; *) case " $bad " in *" $n "*) ;; *) bad="$bad $n" ;; esac ;; esac
  done
  [ -z "$bad" ] || lp_fatal "unknown variable(s) in $f:$bad (allowed: $LP_ENV_KEYS)"
  set -a; . "$f"; set +a
  # LP_ENV is the one LP_ variable kept: a second lp.env (other PREFIX) must stay selected in nested lp scripts
  if [ -n "$keep" ]; then LP_ENV="$f"; export LP_ENV; fi
  PREFIX="${PREFIX:-nitrotpmec2}"; INSTANCE_TYPE="${INSTANCE_TYPE:-m8a.large}"; BUILDER_TYPE="${BUILDER_TYPE:-c7i.2xlarge}"
  COSIGN="${COSIGN:-cosign}"; SCHEME="${SCHEME:-a}"; ENABLE_SSM="${ENABLE_SSM:-false}"; APPS="${APPS-wallet web}"
  SUBNETS=$(set -f; echo ${SUBNETS:-}); APPS=$(set -f; echo $APPS)   # normalise whitespace (single spaces), no globbing
  EXTRA_PACKAGES=$(set -f; echo ${EXTRA_PACKAGES:-})
  for v in ACCOUNT REGION VPC SUBNETS BUILDER_SUBNET; do
    [ -n "${!v:-}" ] || lp_fatal "$v is not set (or empty) in $f"
  done
  [[ "$PREFIX" =~ ^[a-z][a-z0-9-]{1,19}$ ]] || lp_fatal "PREFIX '$PREFIX': lowercase letters/digits/'-', start with a letter, 2-20 chars"
  [[ "$ACCOUNT" =~ ^[0-9]{12}$ ]] || lp_fatal "ACCOUNT '$ACCOUNT' is not a 12-digit account id"
  [[ "$REGION" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]$ ]] || lp_fatal "REGION '$REGION' does not look like a region name"
  [[ "$VPC" =~ ^vpc-[0-9a-z]{8,17}$ ]] || lp_fatal "VPC '$VPC' does not look like a VPC id (vpc-...)"
  [[ "$BUILDER_SUBNET" =~ ^subnet-[0-9a-z]{8,17}$ ]] || lp_fatal "BUILDER_SUBNET '$BUILDER_SUBNET' does not look like a subnet id"
  for s in $SUBNETS; do
    [[ "$s" =~ ^subnet-[0-9a-z]{8,17}$ ]] || lp_fatal "SUBNETS: '$s' does not look like a subnet id (subnet-...)"
  done
  for v in INSTANCE_TYPE BUILDER_TYPE; do
    [[ "${!v}" =~ ^[a-z][a-z0-9-]*\.[a-z0-9-]+$ ]] || lp_fatal "$v '${!v}' does not look like an instance type"
  done
  case "$INSTANCE_TYPE" in *.metal*) lp_fatal "INSTANCE_TYPE '$INSTANCE_TYPE': .metal types have no NitroTPM" ;; esac
  [[ "$SCHEME" =~ ^(a|b)$ ]] || lp_fatal "SCHEME '$SCHEME' must be a or b"
  [[ "$ENABLE_SSM" =~ ^(true|false)$ ]] || lp_fatal "ENABLE_SSM '$ENABLE_SSM' must be true or false"
  re='^[^[:space:]"$`'"'"'\\;&|<>()]+$'   # COSIGN: a command name or path, no whitespace / shell metacharacters
  [[ "$COSIGN" =~ $re ]] || lp_fatal "COSIGN '$COSIGN' must be a command name or path without whitespace or shell metacharacters"
  [ -n "$APPS" ] || lp_fatal "APPS is empty (at least one app name, e.g. APPS=\"wallet web\")"
  for a in $APPS; do   # same rule as the launcher (launcher/ec2poc_launcher/manifest.py APP_RE)
    [[ "$a" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || lp_fatal "APPS: '$a' is not a valid app name ([a-z0-9][a-z0-9-]{0,62})"
  done
  for a in $EXTRA_PACKAGES; do   # AL2023 package names baked into the image (infra/20-build.sh: appliance.kiwi)
    [[ "$a" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || lp_fatal "EXTRA_PACKAGES: '$a' is not a package name ([A-Za-z0-9][A-Za-z0-9._+-]*)"
  done
  export PREFIX REGION ACCOUNT VPC SUBNETS BUILDER_SUBNET INSTANCE_TYPE BUILDER_TYPE COSIGN SCHEME ENABLE_SSM APPS EXTRA_PACKAGES
  export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
  BOUNDARY_ARN="arn:aws:iam::$ACCOUNT:policy/$PREFIX-boundary"; export BOUNDARY_ARN
  # infra/*.sh evidence of this deployment (build, upload, ASG, key policy): not tests/out, which holds the evidence of the test scripts
  EVIDENCE_DIR="$LP_ROOT/lp/out/run"; export EVIDENCE_DIR
}

# lp_gen_config: write <repo>/config.env (read by infra/lib.sh load_config and the reused infra/ci/tests scripts) from
# lp.env. Overwrites only a file it generated itself (marker line); never a hand-written config.env.
# SCHEME / APPS are written too; every infra script that takes a scheme argument sets SCHEME from it.
lp_gen_config() {
  local cfg="$LP_ROOT/config.env" tmp
  if [ -f "$cfg" ] && ! grep -q '^# generated by lp/lib-lp.sh' "$cfg"; then
    lp_fatal "$cfg exists and was not generated by lp (move it away; lp writes its own from lp/lp.env)"
  fi
  tmp="$(mktemp)"
  {
    echo "# generated by lp/lib-lp.sh from lp/lp.env - do not edit (edit lp/lp.env)"
    echo "PREFIX=$PREFIX"
    echo "REGION=$REGION"
    echo "ACCOUNT=\"$ACCOUNT\""
    echo "VPC=\"$VPC\""
    echo "SUBNETS=\"$SUBNETS\""
    echo "BUILDER_SUBNET=$BUILDER_SUBNET"
    echo "INSTANCE_TYPE=$INSTANCE_TYPE"
    echo "BUILDER_TYPE=$BUILDER_TYPE"
    printf 'COSIGN=%q\n' "$COSIGN"
    echo "SCHEME=$SCHEME"
    echo "ENABLE_SSM=$ENABLE_SSM"
    echo "APPS=\"$APPS\""
    echo "EXTRA_PACKAGES=\"$EXTRA_PACKAGES\""
    echo "PERMISSIONS_BOUNDARY=$BOUNDARY_ARN"
  } > "$tmp"
  if [ -f "$cfg" ] && cmp -s "$tmp" "$cfg"; then rm -f "$tmp"; else mv "$tmp" "$cfg"; fi
}

# lp_render <template> <out>: substitute __ACCOUNT__ __REGION__ __PREFIX__ __VPC__ __BUILDER_SUBNET__
# __SUBNETS_ARN_LIST__ __INSTANCE_TYPE__ __BUILDER_TYPE__. __SUBNETS_ARN_LIST__ becomes the comma-separated, quoted
# subnet ARNs of SUBNETS (write it inside a JSON array: "Resource": [__SUBNETS_ARN_LIST__]). A placeholder that is
# left over is caught by the caller. __OPS_ROLE__ (ops policy, statement ReadOpsSelf) becomes LP_OPS_ROLE, the NAME of the
# ops role (lp/admin/apply-policies.sh: its <ops-role-name> argument; lp/00-env-check.sh: OPS_ROLE / the caller's role, so
# that both render the same policy and split it into the same parts); left as is while LP_OPS_ROLE is empty.
# Scheme markers (lp/policy/README.md): a statement with "LpScheme":"a"|"b" is kept only when SCHEME is that scheme; an
# array element string that starts with "[a]" / "[b]" (a Resource or a condition value) likewise. The marker key / prefix
# is removed from what is kept (lp_scheme_filter). SCHEME unset: a (the lp_load_env default).
lp_render() {
  local s list=""
  for s in $SUBNETS; do list="${list:+$list, }\"arn:aws:ec2:$REGION:$ACCOUNT:subnet/$s\""; done
  sed -e "s|__ACCOUNT__|$ACCOUNT|g" -e "s|__REGION__|$REGION|g" -e "s|__PREFIX__|$PREFIX|g" -e "s|__VPC__|$VPC|g" \
      -e "s|__BUILDER_SUBNET__|$BUILDER_SUBNET|g" -e "s|__SUBNETS_ARN_LIST__|$list|g" \
      -e "s|__INSTANCE_TYPE__|$INSTANCE_TYPE|g" -e "s|__BUILDER_TYPE__|$BUILDER_TYPE|g" \
      ${LP_OPS_ROLE:+-e "s|__OPS_ROLE__|$LP_OPS_ROLE|g"} "$1" | lp_scheme_filter "${SCHEME:-a}" > "$2"
}
# lp_scheme_filter <a|b>: filter (stdin -> stdout) on a policy document: drop the statements / array entries marked for the
# other scheme and remove the markers (see lp_render). Own recursive walk (jq 1.5 on Amazon Linux 2 has no walk/1).
lp_scheme_filter() {
  jq --arg s "$1" '
    def w(f): if type == "object" then with_entries(.value |= w(f)) | f elif type == "array" then map(w(f)) | f else f end;
    .Statement |= map(select((.LpScheme // $s) == $s) | del(.LpScheme))
    | w(if type == "array"
        then map(select(type != "string" or (test("^\\[[ab]\\]") | not) or startswith("[" + $s + "]"))
                 | if type == "string" then sub("^\\[[ab]\\]"; "") else . end)
        else . end)'
}

# lp_ops_dedup: filter (stdin -> stdout) on the rendered ops policy: drop duplicate ARNs inside a Resource list
# (BUILDER_SUBNET is usually one of SUBNETS; validate-policy REDUNDANT_RESOURCE)
lp_ops_dedup() {
  jq '.Statement |= map(if (.Resource | type) == "array" then .Resource |= reduce .[] as $r ([]; if index([$r]) then . else . + [$r] end) else . end)'
}

# lp_ops_split [<outdir>] < ops-full.json: split the rendered (deduplicated) ops policy into the customer managed policies
# <PREFIX>-ops, <PREFIX>-ops-2, ... of at most LP_OPS_SPLIT_LIMIT characters each (statement order kept). Prints the part
# names, one per line; with <outdir> also writes <outdir>/<name>.json. Used by lp/admin/apply-policies.sh (which installs
# them) and lp/00-env-check.sh (which expects exactly these on the ops role).
LP_OPS_SPLIT_LIMIT=6000   # managed policy limit is 6144 non-whitespace characters; keep headroom when splitting
lp_ops_split() {
  local dir="${1:-}" n=1 cur="" curlen=40 st l
  while IFS= read -r st; do
    l=$(printf '%s' "$st" | tr -d ' \t\r\n' | wc -c | tr -d ' ')
    if [ $((curlen + l + 1)) -gt "$LP_OPS_SPLIT_LIMIT" ]; then _lp_ops_flush; fi
    cur="$cur$st"$'\n'; curlen=$((curlen + l + 1))
  done < <(jq -c '.Statement[]')
  _lp_ops_flush
}
_lp_ops_flush() {   # (uses the locals of lp_ops_split)
  [ -n "$cur" ] || return 0
  local name="$PREFIX-ops"; [ "$n" -eq 1 ] || name="$PREFIX-ops-$n"
  [ -z "$dir" ] || printf '%s' "$cur" | jq -s '{Version:"2012-10-17",Statement:.}' > "$dir/$name.json"
  echo "$name"; n=$((n + 1)); cur=""; curlen=40
}

# lp_build_fp: print the build fingerprint (16 hex) of the image the current lp.env asks for: SCHEME, profile
# (ENABLE_SSM=true -> lab, false -> prod), APPS, EXTRA_PACKAGES, PREFIX, REGION and the content of the build inputs (image description,
# keyd, A: lp/apps/<app> of every app in APPS, B: launcher + .state/cosign.pub + B_BUCKET). No AWS call. Needs
# lp_load_env + lp_gen_config first (infra/20-build.sh reads config.env and .state/state.env). Exit 3: no fingerprint yet
# (scheme B without .state/cosign.pub or B_BUCKET); exit 1 on an error (a build input that cannot be hashed, a scheme A
# app without lp/apps/<app>/app.env). The computation itself is build_fp in infra/20-build.sh (file content + mode).
lp_build_fp() {
  local profile=prod
  [ "$ENABLE_SSM" = true ] && profile=lab
  BUILD_FP_ONLY=1 bash "$LP_ROOT/infra/20-build.sh" "$SCHEME" "$profile"
}

# lp_evidence_last <EVID> (filter: serial console text -> stdout): the lines of the LAST complete boot evidence block
# ("<EVID> begin ..." to "<EVID> end"), each starting with "<EVID> " (whatever the console put in front of it: the
# "[ts] unit[pid]: " prefix or the end of a line that another console writer cut). The evidence is printed at boot and
# re-printed every 3 min (seq=<n> in the begin line); an older image prints one block per boot. A block
# whose begin line is not in the output any more (console buffer flushed) or whose end is not there yet does not count;
# nothing is printed when there is no complete block. Lines of other writers between the evidence lines are dropped.
lp_evidence_last() {
  awk -v ev="$1 " '
    index($0, ev) { l = $0; sub(".*" ev, ev, l); sub(/\r$/, "", l)
      if (index(l, ev "begin ") == 1) { buf = l "\n"; on = 1; next }
      if (!on) next
      if (l ~ ("^" ev "end([^A-Za-z0-9_].*)?$")) { last = buf ev "end\n"; on = 0; next }
      buf = buf l "\n" }
    END { printf "%s", last }'
}

# lp_mp_quota: print the applied IAM quota 'Managed policies per role' (L-0DA4ABF3, Service Quotas, us-east-1) of this
# account, or nothing when it cannot be read (no servicequotas:GetServiceQuota, no route to us-east-1). Read-only; short
# timeouts. The IAM default is 20 (adjustable to 25); older accounts may still have 10.
lp_mp_quota() {
  local q
  q=$(AWS_MAX_ATTEMPTS=1 aws --cli-connect-timeout 5 --cli-read-timeout 10 service-quotas get-service-quota --service-code iam \
        --quota-code L-0DA4ABF3 --region us-east-1 --query Quota.Value --output text 2>/dev/null) || q=""
  q=${q%%.*}
  if [[ "$q" =~ ^[0-9]+$ ]]; then echo "$q"; fi
  return 0
}
