#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/10-deploy.sh - idempotent, resumable deployment of one EC2 NitroTPM attested-key-release scheme (SCHEME=a|b from
# lp/lp.env), run on the ops machine with ONLY the <PREFIX>-ops policies (no admin rights).
#   lp/10-deploy.sh [--dry-run] [--from <step>] [--only <step>]
#   --dry-run      probe every step with read-only calls and print the plan (SKIP / CREATE / FIX / RESUME); changes nothing
#   --from <step>  start at <step> (earlier steps are not looked at)
#   --only <step>  run just that step
# Steps, in order (B = scheme B only):
#   sign-key       B: KMS signing key alias/<P>-sign (ECC P-256), .state/cosign.pub              [infra/50-kms.sh sign]
#   bucket         B: bucket <P>-<account>-<region> (BPA, versioning, TLS-only policy, tag)      [infra/55-s3.sh]
#   release-demo   B, APPS has wallet/web: signed demo releases 1.0.0, current.json last          [ci/sign-release.sh]
#   release-key    KMS release key alias/<P>-<s>-release with the no-Decrypt bootstrap policy    [infra/50-kms.sh release]
#   builder        build host <P>-builder (role with the permissions boundary), SSM Online       [infra/10-builder.sh]
#   build          KIWI build of the image (ENABLE_SSM=false: prod, true: lab) on the build host  [infra/20-build.sh]
#   upload         raw image -> EBS volume -> snapshot -> AMI (TPM v2.0, UEFI)                    [infra/30-upload.sh]
#   instance-role  the ONE instance role of the deployment: <P>-<s>-role (prod) or <P>-<s>-lab-role (lab, + SSM policy)
#                                                                                                 [IAM_ONLY= infra/40-iam.sh]
#   approve        release key policy: PCR4 of the new image (+ the old one while it still runs), PCR12 = PCR13 = 0,
#                  instance role(s), VPC; then 60 s for the policy to take effect               [ROLE_ARNS= infra/70-release-key.sh]
#   asg            launch template + ASG <P>-<s>-asg (1/1/1, version NUMBER pinned); an image change = new template
#                  version -> UpdateAutoScalingGroup to it -> TerminateInstanceInAutoScalingGroup for every instance
#                  whose AMI, instance type or instance profile differs from that version
#                                                                                                 [ASG_NAME= infra/60-asg.sh]
#   verify-pcr     serial console evidence of the new instance: PCR4/12/13 == build-time reference (B: cosign.pub too)
#   drop-old       after an image change: old PCR4 (and old role) out of the key policy, old AMI deregistered + its
#                  snapshot deleted, the role of the other profile deleted                       [infra/70-release-key.sh, 95-prune-amis.sh]
#   seal           demo secrets <P>/<s>-wallet, <P>/<s>-web (only the demo apps in APPS)         [ci/seal-secret.sh]
#   smoke          console: every demo app got 200 with the sealed sha256; ENABLE_SSM=true: also over SSM. Own
#                  apps (APPS without wallet / web): unit state, restarts and keyd results from the boot evidence ->
#                  WARN with the likely cause and the fix (e.g. a secret not sealed yet); never fails the deploy, shown
#                  again in the final summary (also on a run where smoke SKIPs)
#   stop-builder   stop the build host (not terminate: its root volume is kept for the next build)
# Each step: probe the real state -> SKIP (already right) | FIX (exists but wrong / not recorded) | CREATE | RESUME (a long
# job is already running: wait for it, do not restart it). Output: "<RESULT> <step> <message>", then "DONE <step>" when
# the step did its work. Results go to .state/state.env; a second run changes nothing. Log: lp/out/deploy-<UTC>.log.
# Image of record: built from lp.env (SCHEME, ENABLE_SSM, APPS) + the build inputs; its fingerprint (lp_build_fp,
# infra/20-build.sh) is recorded as LP_AMI_FP. Any change -> build, upload, approve (old + new PCR4), asg (roll),
# verify-pcr, drop-old do work; every other step SKIPs. On failure the script says which step stopped; fix the cause and
# run again (or --from <step>).
# Config: lp/lp.env (lp/lp.env.example). Needs AWS CLI v2, jq, python3, openssl; scheme B: cosign 2.6.x.
set -euo pipefail
LPD="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lp/lib-lp.sh
source "$LPD/lib-lp.sh"
STEPS="sign-key bucket release-demo release-key builder build upload instance-role approve asg verify-pcr drop-old seal smoke stop-builder"
DRY=0; FROM=""; ONLY=""
usage() { sed -n '6,9p' "$0" | sed 's/^# \{0,1\}//'; echo "steps: $STEPS"; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --from) [ $# -ge 2 ] || usage; FROM="$2"; shift 2 ;;
    --only) [ $# -ge 2 ] || usage; ONLY="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "unknown argument $1" >&2; usage ;;
  esac
done
valid_step() { case " $STEPS " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
[ -z "$FROM" ] || valid_step "$FROM" || { echo "unknown step '$FROM'" >&2; usage; }
[ -z "$ONLY" ] || valid_step "$ONLY" || { echo "unknown step '$ONLY'" >&2; usage; }
[ -z "$FROM" ] || [ -z "$ONLY" ] || { echo "--from and --only exclude each other" >&2; usage; }

lp_load_env
lp_gen_config
# shellcheck source=infra/lib.sh
source "$LP_ROOT/infra/lib.sh"      # config.env + .state/state.env, log, die, state_set, state_unset, EVID, require_project_tag
SS=${SS:-$ROOT/infra/ssm-run.sh}    # SSM helper (tests: a stub with the same arguments)
# die from inside a command substitution must stop the deploy too (q runs in $(...) in some helpers): kill the main shell
MAIN_PID=$$
die() { log "FAIL: $*"; [ "$(exec sh -c 'echo $PPID')" = "$MAIN_PID" ] || kill -TERM "$MAIN_PID" 2>/dev/null; exit 1; }
trap 'exit 1' TERM
SC="$SCHEME"; S=$(tr a-z A-Z <<<"$SC")
# ENABLE_SSM selects the image profile AND the one instance role: false = prod (no operator access), true = lab
if [ "$ENABLE_SSM" = true ]; then PROFILE=lab; else PROFILE=prod; fi
VAR="$PROFILE"; V=$(tr a-z A-Z <<<"$VAR")
role_name() { if [ "$1" = lab ]; then echo "$PREFIX-$SC-lab-role"; else echo "$PREFIX-$SC-role"; fi; }
role_arn() { echo "arn:aws:iam::$ACCOUNT:role/$(role_name "$1")"; }
ROLE_NAME=$(role_name "$VAR"); OTHER_VAR=$([ "$VAR" = lab ] && echo prod || echo lab); OTHER_ROLE=$(role_name "$OTHER_VAR")
RV=$([ "$VAR" = lab ] && echo "${S}_LAB_ROLE_ARN" || echo "${S}_ROLE_ARN")          # state variable of the role ARN
ASG="$PREFIX-$SC-asg"                         # the one ASG (and launch template) of this deployment, whatever the profile
KEYVAR="${S}_RELEASE_KEY_ARN"
BUCKET_NAME="$PREFIX-$ACCOUNT-$REGION"
W="/root/$PREFIX"; N="$SC-$VAR"               # work dir / build name on the build host (infra/20-build.sh, 30-upload.sh)
DEMO_APPS=""; for a in $APPS; do case "$a" in wallet|web) DEMO_APPS="$DEMO_APPS $a" ;; esac; done; DEMO_APPS="${DEMO_APPS# }"
CUST_APPS=""; for a in $APPS; do case "$a" in wallet|web) ;; *) CUST_APPS="$CUST_APPS $a" ;; esac; done; CUST_APPS="${CUST_APPS# }"
DEMO_VERSION=1.0.0
P_RESULT=""; P_MSG=""; BOUT=""; CURRENT_STEP=""
# "the resource does not exist": LP_NOTFOUND_RE (lp/lib-lp.sh; error codes only, anything else is an error)
HEX96='^[0-9a-f]{96}$'
ZERO96=$(printf '0%.0s' $(seq 1 96))

# ---- helpers -----------------------------------------------------------------------------------------------
say() { printf '%s\n' "$*"; }
val() { printf '%s' "${!1:-}"; }               # value of the variable named $1 ("" if unset)
reload_state() { set -a; [ -f "$STATE/state.env" ] && . "$STATE/state.env"; set +a; AMI_OK=""; FP_CACHE=""; }
sset() { [ "$DRY" = 1 ] || state_set "$1" "$2"; }
# q <var> <command...>: store stdout in <var>; "" if the resource does not exist ("None" / "null" too); die on any
# other error (AccessDenied, throttling, ...: never taken as "absent")
q() {
  local __v="$1" __o __rc=0; shift
  __o=$("$@" 2>"$STATE/.q.err") || __rc=$?
  if [ "$__rc" -ne 0 ]; then
    if grep -qE "$LP_NOTFOUND_RE" "$STATE/.q.err"; then __o=""
    else die "$* -> $(tr '\n' ' ' < "$STATE/.q.err" | cut -c1-400)"; fi
  fi
  case "$__o" in None|null) __o="" ;; esac
  printf -v "$__v" '%s' "$__o"
}
# qt <var> <command...>: like q, for a TAG READ of a resource that might not be ours. The ops policy lets ops read the
# tags of a KMS key only when the key carries Project=<P> (ReadKmsOwn) and IAM only under our names (ReadIamOwn), so
# AccessDenied here means "not tagged Project=<P>" (or not one of our names): <var> = "" and the caller refuses the
# resource. A new key's tag needs a few seconds to count for aws:ResourceTag, so AccessDenied is retried first
# (RETRY_DENIED_N x RETRY_DENIED_SLEEP, default 10 x 6 s, logged; RETRY_DENIED_N=1: no retry).
qt() {
  local __v="$1" __o __rc __i=1 __n="${RETRY_DENIED_N:-10}"; shift
  while :; do
    __rc=0; __o=$("$@" 2>"$STATE/.q.err") || __rc=$?
    [ "$__rc" -ne 0 ] && [ "$__i" -lt "$__n" ] && grep -qE 'AccessDenied|not authorized' "$STATE/.q.err" || break
    log "AccessDenied for '$1 $2 $3' - tag authorization of a new resource can take a few seconds; retry $__i/$((__n - 1)) in ${RETRY_DENIED_SLEEP:-6}s"
    __i=$((__i + 1)); sleep "${RETRY_DENIED_SLEEP:-6}"
  done
  if [ "$__rc" -ne 0 ]; then
    if grep -qE "$LP_NOTFOUND_RE" "$STATE/.q.err"; then __o=""
    elif grep -qE 'AccessDenied|not authorized' "$STATE/.q.err"; then log "$1 $2 $3: AccessDenied - not readable for ops, i.e. not tagged Project=$PREFIX"; __o=""
    else die "$* -> $(tr '\n' ' ' < "$STATE/.q.err" | cut -c1-400)"; fi
  fi
  case "$__o" in None|null) __o="" ;; esac
  printf -v "$__v" '%s' "$__o"
}
sha_file() { (sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") | cut -d' ' -f1; }
lower() { tr '[:upper:]' '[:lower:]'; }

# fp_get: FP = build fingerprint of the image lp.env asks for (lp_build_fp -> infra/20-build.sh BUILD_FP_ONLY=1); "" while
# it cannot exist yet (scheme B before sign-key / bucket); a hashing failure stops the deploy. Computed once per run
# (FP_CACHE; call it in the main shell, not in $(...)): only a value is cached, "" is computed again; reload_state (after
# a step changed the state, e.g. sign-key exported .state/cosign.pub) clears the cache.
FP_CACHE=""; FP=""
fp_get() {
  local o rc=0
  if [ -n "$FP_CACHE" ]; then FP="$FP_CACHE"; return 0; fi
  o=$(lp_build_fp 2>"$STATE/.fp.err") || rc=$?
  case "$rc" in
    0) [[ "$o" =~ ^[0-9a-f]{16}$ ]] || die "build fingerprint is not 16 hex: '$o'"; FP="$o"; FP_CACHE="$o" ;;
    3) FP="" ;;
    *) die "build fingerprint failed: $(tr '\n' ' ' < "$STATE/.fp.err" | cut -c1-300)" ;;
  esac
}
fp_why() { sed -n 's/.*no build fingerprint yet: //p' "$STATE/.fp.err" 2>/dev/null | head -1; }
cur_ami() { val "${S}_${V}_AMI"; }
# image registry: LP_IMG_<ami id with _> = "<variant> <snapshot> <pcr4>" for every AMI this script uploaded and has not
# pruned yet (the PCR4 of the image an old instance still runs, after the build of the next image overwrote <S>_<V>_PCR4)
reg_key() { echo "LP_IMG_${1//-/_}"; }
reg_get() { val "$(reg_key "$1")"; }
reg_pcr4() { local r; r=$(reg_get "$1"); [ -n "$r" ] || { echo ""; return 0; }; echo "${r##* }"; }
reg_var() { local r; r=$(reg_get "$1"); echo "${r%% *}"; }
reg_amis() { grep -E '^LP_IMG_ami_[0-9a-f]+=' "$STATE/state.env" 2>/dev/null | sed -E 's/^LP_IMG_ami_([0-9a-f]+)=.*/ami-\1/' || true; }
# ami_current: the AMI of record exists, is available and was built from exactly what lp.env asks for now
AMI_OK=""
ami_current() {
  local a st="" f
  a=$(cur_ami); [ -n "$a" ] || return 1
  [ "${LP_AMI_VAR:-}" = "$VAR" ] || return 1
  fp_get; f=$FP; [ -n "$f" ] && [ "${LP_AMI_FP:-}" = "$f" ] || return 1
  if [ "$AMI_OK" != "$a" ]; then
    q st aws ec2 describe-images --image-ids "$a" --query 'Images[0].State' --output text
    [ "$st" = available ] || return 1
    AMI_OK="$a"
  fi
}
# --dry-run only: an image change is due (an image of record exists but lp.env / the build inputs ask for another one).
# The steps after upload cannot see the AMI that does not exist yet: they report what the real run will do after upload.
img_pending() { [ "$DRY" = 1 ] && [ -n "${LP_AMI_FP:-}" ] && ! ami_current; }

# build host -----------------------------------------------------------------------------------------------
builder_state() {   # sets B_STATE = instance state of the build host ("" if none); finds it by tag when the state lost its id
  local id=""
  B_STATE=""
  if [ -z "${BUILDER_ID:-}" ]; then
    q id aws ec2 describe-instances --filters "Name=tag:Name,Values=$PREFIX-builder" "Name=tag:Project,Values=$PREFIX" \
        Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[0].Instances[0].InstanceId' --output text
    [ -n "$id" ] || return 0
    BUILDER_ID="$id"; sset BUILDER_ID "$id"
  fi
  q B_STATE aws ec2 describe-instances --instance-ids "$BUILDER_ID" --query 'Reservations[0].Instances[0].State.Name' --output text
}
builder_running() { builder_state; [ "$B_STATE" = running ]; }
need_builder() {
  local p=""
  builder_state
  [ "$B_STATE" = running ] || die "build host ${BUILDER_ID:-?} is '${B_STATE:-absent}', not running (run: lp/10-deploy.sh --only builder)"
  q p aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$BUILDER_ID" --query 'InstanceInformationList[0].PingStatus' --output text
  [ "$p" = Online ] || die "build host $BUILDER_ID is not SSM Online (is '${p:-unknown}')"
}
bsh_cmd() {   # bsh_cmd '<script text>' [polls]: run on the build host via infra/ssm-run.sh (SSM Run Command, base64)
  local f rc=0; f=$(mktemp); printf '%s\n' "$1" > "$f"
  BOUT=$(sh "$SS" "$BUILDER_ID" "$f" "${2:-4}" 2>&1) || rc=$?
  rm -f "$f"; return $rc
}
# remote_query: one SSM round trip; sets R_BFP R_BDONE (rc|none) R_BALIVE R_UFP R_UAMI R_USNAP R_UALIVE R_LOG
remote_query() {
  local rc=0
  bsh_cmd "W=$W; N=$N
echo \"LP_BFP=\$(cat \$W/\$N.fp 2>/dev/null)\"
if [ -f \$W/\$N.done ]; then echo \"LP_BDONE=\$(cat \$W/\$N.done)\"; else echo LP_BDONE=none; fi
if pgrep -f \"\$W/build.sh \$N \" >/dev/null 2>&1; then echo LP_BALIVE=1; else echo LP_BALIVE=0; fi
echo \"LP_UFP=\$(cat \$W/upload-\$N.fp 2>/dev/null)\"
grep -E '^(AMI|SNAP)=' \$W/upload-\$N.log 2>/dev/null | tail -2 | sed 's/^/LP_U/'
if pgrep -f \"upload-raw.sh \$W/\$N/\" >/dev/null 2>&1; then echo LP_UALIVE=1; else echo LP_UALIVE=0; fi
tail -n 1 \$W/\$N.log 2>/dev/null | sed 's/^/LP_LOG build: /'
tail -n 1 \$W/upload-\$N.log 2>/dev/null | sed 's/^/LP_LOG upload: /'" 4 || rc=$?
  R_BFP=$(sed -n 's/^LP_BFP=//p' <<<"$BOUT" | tail -1); R_BDONE=$(sed -n 's/^LP_BDONE=//p' <<<"$BOUT" | tail -1)
  R_BALIVE=$(sed -n 's/^LP_BALIVE=//p' <<<"$BOUT" | tail -1); R_UFP=$(sed -n 's/^LP_UFP=//p' <<<"$BOUT" | tail -1)
  R_UAMI=$(sed -n 's/^LP_UAMI=//p' <<<"$BOUT" | tail -1); R_USNAP=$(sed -n 's/^LP_USNAP=//p' <<<"$BOUT" | tail -1)
  R_UALIVE=$(sed -n 's/^LP_UALIVE=//p' <<<"$BOUT" | tail -1); R_LOG=$(sed -n 's/^LP_LOG //p' <<<"$BOUT")
  [ -n "$R_BALIVE" ] && [ -n "$R_UALIVE" ] || die "cannot query the build host (ssm-run rc=$rc): $(tail -n 5 <<<"$BOUT")"
}

# ASG -----------------------------------------------------------------------------------------------------------
# asg_instances: "<instance-id> <lifecycle state> <ami> <instance type> <instance profile name>" for every instance the
# ASG lists ("" if no ASG / no instance; the profile name is the last part of IamInstanceProfile.Arn)
asg_instances() {
  local l="" m="" id st
  q l aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
      --query 'AutoScalingGroups[0].Instances[].[InstanceId,LifecycleState]' --output text
  [ -n "$l" ] || return 0
  # shellcheck disable=SC2046
  q m aws ec2 describe-instances --instance-ids $(awk '{print $1}' <<<"$l") \
      --query 'Reservations[].Instances[].[InstanceId,ImageId,InstanceType,IamInstanceProfile.Arn]' --output text
  while read -r id st; do
    [ -n "$id" ] || continue
    echo "$id $st $(awk -v i="$id" '$1 == i {p = $4; sub(/.*\//, "", p); print $2, $3, p}' <<<"$m")"
  done <<<"$l"
}
# An instance is CURRENT when it runs what the pinned launch-template version of record says: the AMI of record,
# INSTANCE_TYPE and the instance profile ROLE_NAME (probe_asg only passes when the pinned version has exactly these).
# Any other Pending / InService instance is STALE (old AMI, old type or old profile) and is replaced by the roll.
# cur_iid: a CURRENT InService instance of the ASG ("" if none)
cur_iid() {
  local a; a=$(cur_ami); [ -n "$a" ] || { echo ""; return 0; }
  asg_instances | awk -v a="$a" -v t="$INSTANCE_TYPE" -v p="$ROLE_NAME" '$2 == "InService" && $3 == a && $4 == t && $5 == p {print $1; exit}'
}
# stale_instances: "<id> <ami> <type> <profile>" of every STALE Pending / InService instance of the ASG
stale_instances() {
  local a; a=$(cur_ami)
  asg_instances | awk -v a="$a" -v t="$INSTANCE_TYPE" -v p="$ROLE_NAME" \
    '($2 ~ /^Pending/ || $2 == "InService") && ($3 != a || $4 != t || $5 != p) {print $1, $3, $4, $5}'
}
# old_running_amis: AMIs (not the AMI of record) of instances the ASG still lists as Pending / InService
old_running_amis() {
  local a; a=$(cur_ami)
  asg_instances | awk -v a="$a" '($2 ~ /^Pending/ || $2 == "InService") && $3 != a {print $3}' | sort -u
}
key_policy() { local k p=""; k=$(val "$KEYVAR"); [ -n "$k" ] || { echo ""; return 0; }
  q p aws kms get-key-policy --key-id "$k" --policy-name default --query Policy --output text; echo "$p"; }

# ====================================================================================================== sign-key (B)
not_b() { [ "$SC" = b ] && return 1; P_RESULT=SKIP; P_MSG="not needed for scheme $SC"; }
probe_sign_key() {
  local al="alias/$PREFIX-sign" kid="" tg="" arn=""
  not_b && return
  q kid aws kms describe-key --key-id "$al" --query KeyMetadata.KeyId --output text
  if [ -z "$kid" ]; then P_RESULT=CREATE; P_MSG="KMS key $al absent: create (ECC_NIST_P256 SIGN_VERIFY, tag Project=$PREFIX), export .state/cosign.pub"; return; fi
  qt tg aws kms list-resource-tags --key-id "$kid" --query "Tags[?TagKey=='Project'].TagValue | [0]" --output text
  [ "$tg" = "$PREFIX" ] || die "$al exists but its key is not tagged Project=$PREFIX (not ours; refusing to use it)"
  q arn aws kms describe-key --key-id "$kid" --query KeyMetadata.Arn --output text
  if [ "${SIGN_KEY_ARN:-}" != "$arn" ]; then P_RESULT=FIX; P_MSG="$al exists ($arn) but is not recorded in state: record it, export .state/cosign.pub"; return; fi
  if [ ! -s "$STATE/cosign.pub" ]; then P_RESULT=FIX; P_MSG=".state/cosign.pub missing: export it from $al"; return; fi
  if [ "$DRY" = 1 ] || cmp -s <("$COSIGN" public-key --key "awskms:///$arn" 2>/dev/null) "$STATE/cosign.pub"; then
    P_RESULT=SKIP; P_MSG="$al ($arn), .state/cosign.pub$([ "$DRY" = 1 ] || echo " matches")"
  else P_RESULT=FIX; P_MSG=".state/cosign.pub differs from the public key of $al: export it again"; fi
}
do_sign_key() { bash "$ROOT/infra/50-kms.sh" sign >&2; reload_state; }

# ====================================================================================================== bucket (B)
bucket_exists() {   # prints the name if head-bucket succeeds (exit code only: older CLI v2 print nothing on success)
  aws s3api head-bucket --bucket "$1" --expected-bucket-owner "$ACCOUNT" >/dev/null && echo "$1"
}
probe_bucket() {
  local b="$BUCKET_NAME" r="" tg="" pab="" ver="" pol=""
  not_b && return
  q r bucket_exists "$b"
  if [ -z "$r" ]; then P_RESULT=CREATE; P_MSG="bucket $b absent: create (tag Project=$PREFIX, Block Public Access, versioning, deny non-TLS)"; return; fi
  q tg aws s3api get-bucket-tagging --bucket "$b" --query "TagSet[?Key=='Project'].Value | [0]" --output text
  [ "$tg" = "$PREFIX" ] || die "bucket $b exists but is not tagged Project=$PREFIX (not ours; refusing to use it)"
  q pab aws s3api get-public-access-block --bucket "$b" --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,IgnorePublicAcls,BlockPublicPolicy,RestrictPublicBuckets]' --output text
  q ver aws s3api get-bucket-versioning --bucket "$b" --query Status --output text
  q pol aws s3api get-bucket-policy --bucket "$b" --query Policy --output text
  [ -n "$pol" ] || pol='{"Statement":[]}'
  if [ "$(echo $pab)" = "True True True True" ] && [ "$ver" = Enabled ] && jq -e 'any(.Statement[]; .Sid == "DenyNonTLS")' <<<"$pol" >/dev/null 2>&1 \
     && [ "${B_BUCKET:-}" = "$b" ]; then
    P_RESULT=SKIP; P_MSG="bucket $b: tagged, Block Public Access, versioning Enabled, DenyNonTLS"
  else P_RESULT=FIX; P_MSG="bucket $b exists (ours): (re)apply Block Public Access / versioning / TLS policy, record it (BPA '$(echo $pab)', versioning '${ver:-off}')"; fi
}
do_bucket() { bash "$ROOT/infra/55-s3.sh" >&2; reload_state; }

# ====================================================================================================== release-demo (B)
REL_TODO=""
probe_release_demo() {
  local a c=""
  REL_TODO=""
  not_b && return
  if [ -z "$DEMO_APPS" ]; then P_RESULT=SKIP; P_MSG="not needed: APPS ($APPS) has no demo app (wallet, web)"; return; fi
  if [ -z "${B_BUCKET:-}" ] || [ -z "${SIGN_KEY_ARN:-}" ]; then
    P_RESULT=CREATE; P_MSG="sign + upload demo releases $DEMO_APPS $DEMO_VERSION (demo/app), current.json last (needs sign-key + bucket)"; return; fi
  for a in $DEMO_APPS; do
    q c aws s3api head-object --bucket "$B_BUCKET" --key "releases/$a/current.json" --query ContentLength --output text
    [ -n "$c" ] || REL_TODO="$REL_TODO $a"
  done
  if [ -z "$REL_TODO" ]; then P_RESULT=SKIP; P_MSG="releases/{${DEMO_APPS// /,}}/current.json exist in $B_BUCKET (a newer release is never overwritten)"
  else P_RESULT=CREATE; P_MSG="sign (alias/$PREFIX-sign) + upload demo release(s)$REL_TODO $DEMO_VERSION to s3://$B_BUCKET/releases/, current.json last"; fi
}
do_release_demo() {
  local a c=""
  for a in $REL_TODO; do
    bash "$ROOT/ci/sign-release.sh" "$a" "$DEMO_VERSION" "$ROOT/demo/app" bin/demo-app >&2
    q c aws s3api head-object --bucket "$B_BUCKET" --key "releases/$a/current.json" --query ContentLength --output text
    [ -n "$c" ] || die "releases/$a/current.json not in $B_BUCKET after ci/sign-release.sh"
  done
}

# ====================================================================================================== release-key
probe_release_key() {
  local al="alias/$PREFIX-$SC-release" kid="" tg="" arn=""
  q kid aws kms describe-key --key-id "$al" --query KeyMetadata.KeyId --output text
  if [ -z "$kid" ]; then P_RESULT=CREATE; P_MSG="KMS key $al absent: create (SYMMETRIC_DEFAULT, tag Project=$PREFIX) with the bootstrap policy (nobody may Decrypt)"; return; fi
  qt tg aws kms list-resource-tags --key-id "$kid" --query "Tags[?TagKey=='Project'].TagValue | [0]" --output text
  [ "$tg" = "$PREFIX" ] || die "$al exists but its key is not tagged Project=$PREFIX (not ours; refusing to use it)"
  q arn aws kms describe-key --key-id "$kid" --query KeyMetadata.Arn --output text
  if [ "$(val "$KEYVAR")" = "$arn" ]; then P_RESULT=SKIP; P_MSG="$al ($arn)"
  else P_RESULT=FIX; P_MSG="$al exists ($arn) but is not recorded in state: record it"; fi
}
do_release_key() { bash "$ROOT/infra/50-kms.sh" release "$SC" >&2; reload_state; }

# ====================================================================================================== builder
builder_role_ok() {   # role with our boundary + inline policy <P>-builder + instance profile; dies on a foreign / unbounded role
  local b="" pol="" ip=""
  q b aws iam get-role --role-name "$PREFIX-builder-role" --query Role.PermissionsBoundary.PermissionsBoundaryArn --output text
  q pol aws iam get-role-policy --role-name "$PREFIX-builder-role" --policy-name "$PREFIX-builder" --query PolicyName --output text
  [ -n "$pol" ] || return 1
  [ "$b" = "$BOUNDARY_ARN" ] || die "role $PREFIX-builder-role has permissions boundary '${b:-none}', not $BOUNDARY_ARN (delete it: lp/90-cleanup.sh)"
  q ip aws iam get-instance-profile --instance-profile-name "$PREFIX-builder-role" --query 'InstanceProfile.Roles[0].RoleName' --output text
  [ "$ip" = "$PREFIX-builder-role" ]
}
probe_builder() {
  local p=""
  if ami_current; then P_RESULT=SKIP; P_MSG="not needed: AMI $(cur_ami) is built from the current inputs (fingerprint $LP_AMI_FP)"; return; fi
  builder_state
  if [ -z "$B_STATE" ]; then P_RESULT=CREATE; P_MSG="role $PREFIX-builder-role (boundary $PREFIX-boundary), SG $PREFIX-builder-sg, build host $PREFIX-builder ($BUILDER_TYPE) in $BUILDER_SUBNET, wait SSM Online"; return; fi
  if [ "$B_STATE" = running ] && builder_role_ok; then
    q p aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$BUILDER_ID" --query 'InstanceInformationList[0].PingStatus' --output text
    if [ "$p" = Online ]; then P_RESULT=SKIP; P_MSG="build host $BUILDER_ID running, SSM Online, role $PREFIX-builder-role complete"; return; fi
  fi
  P_RESULT=FIX; P_MSG="build host $BUILDER_ID is $B_STATE / role incomplete / not SSM Online: (re)apply role policy, start it, wait SSM Online"
}
do_builder() { bash "$ROOT/infra/10-builder.sh" >&2; reload_state; }

# ====================================================================================================== build
probe_build() {
  local f
  if ami_current; then P_RESULT=SKIP; P_MSG="not needed: AMI $(cur_ami) is built from the current inputs (fingerprint $LP_AMI_FP)"; return; fi
  fp_get; f=$FP
  if [ -z "$f" ]; then P_RESULT=CREATE; P_MSG="KIWI build ($SC/$PROFILE, APPS=$APPS) on the build host ($(fp_why); after sign-key + bucket)"; return; fi
  if [ "${LP_BUILD_FP:-}" = "$f" ] && [[ "$(val "${S}_${V}_PCR4")" =~ $HEX96 ]]; then
    P_RESULT=SKIP; P_MSG="image $N built from fingerprint $f (PCR4 $(val "${S}_${V}_PCR4" | cut -c1-16)...), waiting for upload"; return; fi
  if [ "$DRY" = 1 ] || ! builder_running; then
    P_RESULT=CREATE; P_MSG="KIWI build $N (fingerprint $f$([ -n "${LP_AMI_FP:-}" ] && echo ", image of record ${LP_AMI_FP}${LP_AMI_VAR:+ ($LP_AMI_VAR)}" || :)) on the build host (remote state not queried in --dry-run / build host not running)"; return; fi
  remote_query
  if [ "$R_BFP" = "$f" ] && [ "$R_BDONE" = 0 ]; then P_RESULT=FIX; P_MSG="build $N (fingerprint $f) finished on the build host: collect the PCR reference values"
  elif [ "$R_BFP" = "$f" ] && [ "$R_BDONE" = none ] && [ "$R_BALIVE" = 1 ]; then P_RESULT=RESUME; P_MSG="build $N (fingerprint $f) is running on the build host: wait for it"
  else P_RESULT=CREATE; P_MSG="KIWI build $N, fingerprint $f (on the build host: fingerprint '${R_BFP:-none}', result '${R_BDONE}')"; fi
}
do_build() {
  local f t0=$SECONDS
  fp_get; f=$FP; [ -n "$f" ] || die "no build fingerprint: $(fp_why)"
  need_builder
  remote_query
  if [ "$R_BFP" = "$f" ] && { [ "$R_BDONE" = 0 ] || { [ "$R_BDONE" = none ] && [ "$R_BALIVE" = 1 ]; }; }; then
    log "build $N with fingerprint $f already on the build host (result: $R_BDONE)"
  else
    NO_WAIT=1 SS="$SS" bash "$ROOT/infra/20-build.sh" "$SC" "$PROFILE" >&2
  fi
  while :; do
    remote_query
    [ "$R_BFP" = "$f" ] || die "the build on the build host has fingerprint '${R_BFP:-none}', expected $f (another build was started meanwhile?)"
    [ "$R_BDONE" = none ] || break
    [ "$R_BALIVE" = 1 ] || die "build $N vanished without a result (log $W/$N.log on $BUILDER_ID): $R_LOG"
    [ $((SECONDS - t0)) -lt 3600 ] || die "build $N still running after 60 min; run lp/10-deploy.sh again to keep waiting"
    log "build $N running ($(( (SECONDS - t0) / 60 )) min): $(head -1 <<<"$R_LOG" | cut -c1-150)"
    sleep 30
  done
  [ "$R_BDONE" = 0 ] || die "build $N failed (KIWI rc=$R_BDONE): $R_LOG (log $W/$N.log on $BUILDER_ID)"
  COLLECT_ONLY=1 SS="$SS" bash "$ROOT/infra/20-build.sh" "$SC" "$PROFILE" >&2
  reload_state
  [[ "$(val "${S}_${V}_PCR4")" =~ $HEX96 ]] && [ "$(val "${S}_${V}_PCR12")" = "$ZERO96" ] || die "build $N: PCR4 / PCR12 reference values missing or PCR12 != 0"
  state_set LP_BUILD_FP "$f"; reload_state
  log "build $N ok: fingerprint $f, PCR4 $(val "${S}_${V}_PCR4" | cut -c1-16)..."
}

# ====================================================================================================== upload
# ami_usable <ami>: 0 if the AMI exists and is available or still pending (an interrupted run: the upload registered it,
# the AMI is still being created - reuse it, never upload again and orphan it). An upload recorded on the build host can
# name an AMI that drop-old has deregistered since (e.g. ENABLE_SSM true -> false: the prod raw image is still on the host,
# its AMI is gone: empty / None / NotFound / deregistered) or one that failed: such an upload is not reused; the raw image
# is uploaded again.
ami_usable() {
  local st=""
  [[ "${1:-}" == ami-* ]] || return 1
  q st aws ec2 describe-images --image-ids "$1" --query 'Images[0].State' --output text
  [ "$st" = available ] || [ "$st" = pending ]
}
probe_upload() {
  local f
  if ami_current; then P_RESULT=SKIP; P_MSG="AMI $(cur_ami) available, built from fingerprint $LP_AMI_FP"; return; fi
  fp_get; f=$FP
  if [ -z "$f" ] || [ "${LP_BUILD_FP:-}" != "$f" ]; then P_RESULT=CREATE; P_MSG="dd the raw image to an EBS volume, snapshot, register AMI $PREFIX-$N-<time> (after build)"; return; fi
  if [ "$DRY" = 1 ] || ! builder_running; then
    P_RESULT=CREATE; P_MSG="upload $N (fingerprint $f) as AMI $PREFIX-$N-<time> (remote state not queried in --dry-run / build host not running)"; return; fi
  remote_query
  if [ "$R_UFP" = "$f" ] && [[ "$R_UAMI" == ami-* ]] && ami_usable "$R_UAMI"; then P_RESULT=FIX; P_MSG="upload of $N (fingerprint $f) finished on the build host ($R_UAMI): collect and record it"
  elif [ "$R_UFP" = "$f" ] && [[ "$R_UAMI" == ami-* ]]; then P_RESULT=CREATE; P_MSG="the earlier upload of $N (fingerprint $f) registered $R_UAMI, which is gone (deregistered by drop-old) or failed: upload the raw image again"
  elif [ "$R_UFP" = "$f" ] && [ "$R_UALIVE" = 1 ]; then P_RESULT=RESUME; P_MSG="upload of $N (fingerprint $f) is running on the build host: wait for it"
  else P_RESULT=CREATE; P_MSG="upload $N (fingerprint $f) as AMI $PREFIX-$N-<time>"; fi
}
do_upload() {
  local f t0=$SECONDS a st="" chk="" i
  fp_get; f=$FP; [ "${LP_BUILD_FP:-}" = "$f" ] || die "the collected build has fingerprint '${LP_BUILD_FP:-none}', not $f (run step build)"
  need_builder
  remote_query
  if [ "$R_UFP" = "$f" ] && { { [[ "$R_UAMI" == ami-* ]] && ami_usable "$R_UAMI"; } || [ "$R_UALIVE" = 1 ]; }; then
    log "upload of $N with fingerprint $f already on the build host (${R_UAMI:-running})"
  else
    [ "$R_BFP" = "$f" ] && [ "$R_BDONE" = 0 ] || die "the raw image on the build host is not the build $f (fingerprint '${R_BFP:-none}', result '$R_BDONE'): run step build"
    NO_WAIT=1 SS="$SS" bash "$ROOT/infra/30-upload.sh" "$SC" "$VAR" >&2
  fi
  while :; do
    remote_query
    [ "$R_UFP" = "$f" ] || die "the upload on the build host has fingerprint '${R_UFP:-none}', expected $f"
    [[ "$R_UAMI" == ami-* ]] && [[ "$R_USNAP" == snap-* ]] && break
    [ "$R_UALIVE" = 1 ] || die "upload of $N exited without AMI= (log $W/upload-$N.log on $BUILDER_ID): $R_LOG"
    [ $((SECONDS - t0)) -lt 2700 ] || die "upload of $N still running after 45 min; run lp/10-deploy.sh again to keep waiting"
    log "upload $N running ($(( (SECONDS - t0) / 60 )) min): $(tail -1 <<<"$R_LOG" | cut -c1-150)"
    sleep 30
  done
  COLLECT_ONLY=1 SS="$SS" bash "$ROOT/infra/30-upload.sh" "$SC" "$VAR" >&2
  reload_state
  a=$(cur_ami); [ "$a" = "$R_UAMI" ] || die "${S}_${V}_AMI is '$a' after collecting, expected $R_UAMI"
  local miss=0
  for i in $(seq 1 40); do
    q st aws ec2 describe-images --image-ids "$a" --query 'Images[0].State' --output text
    [ "$st" = available ] && break
    if [ -z "$st" ] || [ "$st" = None ]; then   # right after register-image the AMI can be invisible for a moment
      miss=$((miss + 1))
      [ "$miss" -le 3 ] || die "AMI $a not found in 4 reads (~45 s; deregistered?); run lp/10-deploy.sh again to upload the raw image again"
    else miss=0; fi
    case "$st" in failed|deregistered|invalid|error) die "AMI $a is '$st'; run lp/10-deploy.sh again to upload the raw image again" ;; esac
    sleep 15
  done
  [ "$st" = available ] || die "AMI $a is '$st', not available"
  q chk aws ec2 describe-images --image-ids "$a" --query "Images[0].[TpmSupport,BootMode,Tags[?Key=='Project'].Value | [0]]" --output text
  [ "$(echo $chk)" = "v2.0 uefi $PREFIX" ] || die "AMI $a: expected TpmSupport v2.0 / BootMode uefi / tag Project=$PREFIX, got '$chk'"
  state_set "$(reg_key "$a")" "$VAR $(val "${S}_${V}_SNAP") $(val "${S}_${V}_PCR4")"
  state_set LP_AMI_FP "$f"; state_set LP_AMI_VAR "$VAR"
  [ "$SC" != b ] || state_set B_APPS "$APPS"    # the app list baked into the B image of record (lp/biz/release.sh)
  reload_state
  log "AMI of record: $a (snapshot $(val "${S}_${V}_SNAP"), fingerprint $f, profile $VAR)"
}

# ====================================================================================================== instance-role
SSM_POLICY_ARN=arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
role_problem() {   # role_problem <name> <profile>: "" if complete for this deployment, else what is missing; dies on a foreign role
  local r="$1" prof="$2" k b="" tg="" pol="" att="" ip="" arn=""
  k=$(val "$KEYVAR")
  q arn aws iam get-role --role-name "$r" --query Role.Arn --output text
  [ -n "$arn" ] || { echo "absent"; return 0; }
  q tg aws iam list-role-tags --role-name "$r" --query "Tags[?Key=='Project'].Value | [0]" --output text
  [ "$tg" = "$PREFIX" ] || die "role $r exists but is not tagged Project=$PREFIX (not ours)"
  q b aws iam get-role --role-name "$r" --query Role.PermissionsBoundary.PermissionsBoundaryArn --output text
  [ "$b" = "$BOUNDARY_ARN" ] || die "role $r has permissions boundary '${b:-none}', not $BOUNDARY_ARN (delete it: lp/90-cleanup.sh, then run again)"
  q pol aws iam get-role-policy --role-name "$r" --policy-name "$PREFIX-$SC-instance" --query PolicyDocument --output json
  [ -n "$pol" ] || { echo "no inline policy $PREFIX-$SC-instance"; return 0; }
  jq -e --arg k "$k" --arg sec "arn:aws:secretsmanager:$REGION:$ACCOUNT:secret:$PREFIX/$SC-*" --arg b "${B_BUCKET:-}" --arg sc "$SC" '
    any(.Statement[]; .Sid == "DecryptReleaseKey" and .Resource == $k)
    and any(.Statement[]; .Sid == "ReadSchemeSecrets" and .Resource == $sec)
    and ($sc != "b" or any(.Statement[]; .Sid == "GetReleases" and .Resource == "arn:aws:s3:::\($b)/releases/*"))' <<<"$pol" >/dev/null \
    || { echo "inline policy not scoped to the release key / bucket of record"; return 0; }
  q att aws iam list-attached-role-policies --role-name "$r" --query 'AttachedPolicies[].PolicyArn' --output text
  if [ "$prof" = lab ]; then grep -qF "$SSM_POLICY_ARN" <<<"$att" || { echo "AmazonSSMManagedInstanceCore not attached"; return 0; }
  else ! grep -qF "$SSM_POLICY_ARN" <<<"$att" || { echo "AmazonSSMManagedInstanceCore attached to the prod role"; return 0; }; fi
  q ip aws iam get-instance-profile --instance-profile-name "$r" --query 'InstanceProfile.Roles[0].RoleName' --output text
  [ "$ip" = "$r" ] || { echo "instance profile $r missing / without the role"; return 0; }
  echo ""
}
probe_instance_role() {
  local pr arn
  if [ -z "$(val "$KEYVAR")" ] || { [ "$SC" = b ] && [ -z "${B_BUCKET:-}" ]; }; then
    P_RESULT=CREATE; P_MSG="role + instance profile $ROLE_NAME (boundary $PREFIX-boundary)$([ "$PROFILE" = lab ] && echo ", AmazonSSMManagedInstanceCore" || :), inline policy for the release key (needs release-key$([ "$SC" = b ] && echo " + bucket" || :))"; return; fi
  pr=$(role_problem "$ROLE_NAME" "$PROFILE")
  arn=$(role_arn "$VAR")
  if [ "$pr" = absent ]; then P_RESULT=CREATE; P_MSG="role + instance profile $ROLE_NAME (boundary $PREFIX-boundary)$([ "$PROFILE" = lab ] && echo ", AmazonSSMManagedInstanceCore" || :), inline policy: secrets $PREFIX/$SC-*, kms:Decrypt on $(val "$KEYVAR")$([ "$SC" = b ] && echo ", s3:GetObject $B_BUCKET/releases/*" || :)"
  elif [ -n "$pr" ]; then P_RESULT=FIX; P_MSG="role $ROLE_NAME: $pr"
  elif [ "$(val "$RV")" != "$arn" ]; then P_RESULT=FIX; P_MSG="role $ROLE_NAME complete; record $RV"
  else P_RESULT=SKIP; P_MSG="role $ROLE_NAME (boundary, inline policy for $(val "$KEYVAR" | sed 's|.*/||'), instance profile$([ "$PROFILE" = lab ] && echo ", SSM policy" || :))"; fi
}
do_instance_role() {
  local att=""
  IAM_ONLY="$SC:$PROFILE" bash "$ROOT/infra/40-iam.sh" >&2
  if [ "$PROFILE" = prod ]; then
    q att aws iam list-attached-role-policies --role-name "$ROLE_NAME" --query 'AttachedPolicies[].PolicyArn' --output text
    if grep -qF "$SSM_POLICY_ARN" <<<"$att"; then
      aws iam detach-role-policy --role-name "$ROLE_NAME" --policy-arn "$SSM_POLICY_ARN"; log "detached AmazonSSMManagedInstanceCore from the prod role $ROLE_NAME"
    fi
  fi
  reload_state
  [ -z "$(role_problem "$ROLE_NAME" "$PROFILE")" ] || die "role $ROLE_NAME still incomplete: $(role_problem "$ROLE_NAME" "$PROFILE")"
}

# ====================================================================================================== approve
# want_approval: sets A_PCR4 (PCR4 of the image of record), A_OLD (PCR4 of every older image this script uploaded and
# drop-old has not removed yet: an instance may still run it, or it is the way back if the new image fails verify-pcr),
# A_ROLES (role of the image of record + the roles of those older images). An ASG instance on an AMI that is not in the
# registry stops the deploy (its PCR4 is unknown, so it could not stay approved during the roll).
want_approval() {
  local a o p r
  a=$(cur_ami); A_PCR4=$(reg_pcr4 "$a"); [ -n "$A_PCR4" ] || A_PCR4=$(val "${S}_${V}_PCR4")
  A_OLD=""; A_ROLES=$(role_arn "$VAR")
  for o in $(old_running_amis); do
    [ -n "$(reg_get "$o")" ] || die "ASG $ASG still runs AMI $o, whose PCR4 is not recorded (LP_IMG_*): cannot keep it approved during the roll"
  done
  for o in $(old_amis); do
    p=$(reg_pcr4 "$o"); [[ "$p" =~ $HEX96 ]] || die "registry entry $(reg_key "$o") has no valid PCR4"
    case " $A_OLD " in *" $p "*) ;; *) [ "$p" = "$A_PCR4" ] || A_OLD="${A_OLD:+$A_OLD }$p" ;; esac
    r=$(role_arn "$(reg_var "$o")")
    case " $A_ROLES " in *" $r "*) ;; *) A_ROLES="$A_ROLES $r" ;; esac
  done
}
# policy_matches <policy json> <pcr4 list> <role list>: the attested policy approves exactly these PCR4 values and roles
policy_matches() {
  jq -e --arg p4 "$2" --arg roles "$3" --arg z "$ZERO96" --arg vpc "$VPC" '
    def L: [.] | flatten | map(ascii_downcase) | sort;
    def W($s): $s | split(" ") | map(select(. != "")) | map(ascii_downcase) | sort;
    (.Statement[] | select(.Sid == "AllowAttestedDecryptByInstance")) as $a
    | ($a.Principal.AWS | L) == W($roles)
    and ($a.Condition.StringEqualsIgnoreCase["kms:RecipientAttestation:NitroTPMPCR4"] | L) == W($p4)
    and ($a.Condition.StringEqualsIgnoreCase["kms:RecipientAttestation:NitroTPMPCR12"] | L) == [$z]
    and ($a.Condition.StringEqualsIgnoreCase["kms:RecipientAttestation:NitroTPMPCR13"] | L) == [$z]
    and ($a.Condition.StringEquals["aws:Ec2InstanceSourceVpc"] | L) == [$vpc]
    and ((.Statement[] | select(.Sid == "DenyDecryptWithoutApprovedPCR4") | .Condition.StringNotEqualsIgnoreCase["kms:RecipientAttestation:NitroTPMPCR4"] | L) == W($p4))
    and ((.Statement[] | select(.Sid == "DenyDecryptExceptInstanceRole") | .Condition.ArnNotEquals["aws:PrincipalArn"] | L) == W($roles))
    and ([.Statement[] | select(.Sid == "DenyDecryptOutsideVpc")] | length == 1)' <<<"$1" >/dev/null 2>&1
}
probe_approve() {
  local pol
  if img_pending; then P_RESULT=FIX; P_MSG="approve the PCR4 of the new image next to the old one (old instance still running; after upload), role $ROLE_NAME"; return; fi
  if [ -z "$(val "$KEYVAR")" ] || [ -z "$(cur_ami)" ] || [ -z "$(val "$RV")" ]; then
    P_RESULT=CREATE; P_MSG="attested policy on alias/$PREFIX-$SC-release: PCR4 of the image, PCR12 = PCR13 = 0, role $ROLE_NAME, VPC $VPC (needs release-key, upload, instance-role)"; return; fi
  want_approval
  pol=$(key_policy); [ -n "$pol" ] || pol='{"Statement":[]}'
  if policy_matches "$pol" "$A_PCR4 $A_OLD" "$A_ROLES"; then
    P_RESULT=SKIP; P_MSG="key policy approves PCR4 ${A_PCR4:0:16}...${A_OLD:+ + old $(for p in $A_OLD; do printf '%s... ' "${p:0:16}"; done)}, PCR12/13 = 0, role(s) $(echo "$A_ROLES" | sed 's|arn:aws:iam::[0-9]*:role/||g'), VPC $VPC"
  elif jq -e 'any(.Statement[]; .Sid == "BootstrapDenyAllDecrypt")' <<<"$pol" >/dev/null 2>&1; then
    P_RESULT=CREATE; P_MSG="replace the bootstrap policy: PCR4 ${A_PCR4:0:16}..., PCR12/13 = 0, role $ROLE_NAME, VPC $VPC"
  else P_RESULT=FIX; P_MSG="key policy differs: approve PCR4 ${A_PCR4:0:16}...${A_OLD:+ and the PCR4 of the older image(s) not dropped yet}, role(s) $(echo "$A_ROLES" | sed 's|arn:aws:iam::[0-9]*:role/||g')"; fi
}
do_approve() {
  want_approval
  [ "$A_PCR4" = "$(val "${S}_${V}_PCR4")" ] || die "the last build (${S}_${V}_PCR4) is not the uploaded image of record (PCR4 ${A_PCR4:0:16}...): run step upload first"
  ROLE_ARNS="$A_ROLES" EXTRA_PCR4="$A_OLD" bash "$ROOT/infra/70-release-key.sh" "$SC" "$VAR" >&2
  if [ -n "$A_OLD" ]; then state_set "${S}_OLD_PCR4" "$A_OLD"; else state_unset "${S}_OLD_PCR4"; fi
  policy_matches "$(key_policy)" "$A_PCR4 $A_OLD" "$A_ROLES" || die "the key policy after infra/70-release-key.sh does not match what was approved"
  log "waiting 60 s for the key policy to take effect"; sleep 60
}

# ====================================================================================================== asg
ASG_ACT=""
probe_asg() {
  local a j="" lt ver ltd="" stale
  ASG_ACT=""
  if img_pending; then ASG_ACT=roll; P_RESULT=FIX; P_MSG="roll $ASG to the new image (after upload): new launch template version (AMI, $ROLE_NAME), UpdateAutoScalingGroup to that version number, TerminateInstanceInAutoScalingGroup for the old instance, wait for the replacement InService"; return; fi
  a=$(cur_ami)
  if [ -z "$a" ]; then ASG_ACT=create; P_RESULT=CREATE; P_MSG="launch template + ASG $ASG (1/1/1 over $SUBNETS, $INSTANCE_TYPE, IMDSv2 hop 1, encrypted data disk, no user data, SG $PREFIX-inst-sg without inbound; needs upload)"; return; fi
  q j aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" --query 'AutoScalingGroups[0]' --output json
  if [ -z "$j" ]; then ASG_ACT=create; P_RESULT=CREATE; P_MSG="launch template + ASG $ASG on $a (1/1/1, $INSTANCE_TYPE, profile $ROLE_NAME, launch template version number pinned)"; return; fi
  [ "$(jq -r '[.Tags[]? | select(.Key == "Project") | .Value][0] // ""' <<<"$j")" = "$PREFIX" ] || die "ASG $ASG exists but is not tagged Project=$PREFIX (not ours)"
  lt=$(jq -r '.LaunchTemplate.LaunchTemplateId // ""' <<<"$j"); ver=$(jq -r '.LaunchTemplate.Version // ""' <<<"$j")
  [ -n "$lt" ] || die "ASG $ASG has no plain launch template (mixed instances policy / launch configuration): not created by lp"
  if ! [[ "$ver" =~ ^[0-9]+$ ]]; then ASG_ACT=roll; P_RESULT=FIX; P_MSG="ASG $ASG uses launch template version '$ver': pin it to a new version number"; return; fi
  q ltd aws ec2 describe-launch-template-versions --launch-template-id "$lt" --versions "$ver" --query 'LaunchTemplateVersions[0].LaunchTemplateData' --output json
  [ -n "$ltd" ] || ltd='{}'
  if [ "$(jq -r '[.ImageId, .IamInstanceProfile.Name, .InstanceType] | join(" ")' <<<"$ltd")" != "$a $ROLE_NAME $INSTANCE_TYPE" ]; then
    ASG_ACT=roll; P_RESULT=FIX; P_MSG="ASG $ASG launch template v$ver = $(jq -r '[.ImageId, .IamInstanceProfile.Name, .InstanceType] | join(" / ")' <<<"$ltd"): roll to $a / $ROLE_NAME / $INSTANCE_TYPE (new version, pin, terminate the old instance in the ASG)"; return; fi
  stale=$(stale_instances)
  if [ -n "$stale" ]; then ASG_ACT=roll; P_RESULT=FIX; P_MSG="ASG $ASG still has instance(s) that differ from launch template v$ver ($a / $INSTANCE_TYPE / $ROLE_NAME) in AMI, type or profile ($(tr '\n' ';' <<<"$stale" | sed 's/;$//')): replace them"; return; fi
  if [ -z "$(cur_iid)" ]; then ASG_ACT="wait"; P_RESULT=RESUME; P_MSG="ASG $ASG on launch template v$ver ($a): no InService instance yet, wait for it"; return; fi
  if [ "$(val "${S}_ASG")" != "$ASG" ]; then ASG_ACT=record; P_RESULT=FIX; P_MSG="ASG $ASG is complete: record ${S}_ASG"; return; fi
  P_RESULT=SKIP; P_MSG="ASG $ASG: launch template $lt v$ver ($a, $ROLE_NAME, $INSTANCE_TYPE), InService $(cur_iid)"
}
wait_inservice() {   # wait (max 15 min) until the ASG has a CURRENT InService instance and no STALE one (see cur_iid)
  local i
  for i in $(seq 1 60); do
    [ -n "$(cur_iid)" ] && [ -z "$(stale_instances)" ] && return 0
    log "ASG $ASG: waiting for an InService instance on $(cur_ami) / $INSTANCE_TYPE / $ROLE_NAME and no other ($i/60): $(asg_instances | tr '\n' ';')"
    sleep 15
  done
  die "ASG $ASG: no InService instance on $(cur_ami) / $INSTANCE_TYPE / $ROLE_NAME (or a stale one still there) after 15 min"
}
do_asg() {
  case "$ASG_ACT" in
    create|roll) ASG_NAME="$ASG" PROFILE="$PROFILE" bash "$ROOT/infra/60-asg.sh" "$SC" "$VAR" >&2; reload_state ;;
  esac
  wait_inservice
  state_set "${S}_ASG" "$ASG"
  log "ASG $ASG: InService $(cur_iid) on $(cur_ami)"
}

# ====================================================================================================== verify-pcr
probe_verify_pcr() {
  local iid
  if img_pending; then P_RESULT=CREATE; P_MSG="compare PCR4/12/13 of the new instance (console $EVID) with the build-time reference (after asg)"; return; fi
  iid=$(cur_iid)
  if [ -z "$iid" ]; then P_RESULT=CREATE; P_MSG="compare the boot-time PCR4/12/13 of the instance (serial console, $EVID) with the build-time reference (needs asg)"; return; fi
  if [ "${LP_PCR_VERIFIED:-}" = "$iid" ]; then P_RESULT=SKIP; P_MSG="instance $iid: PCR4/12/13 == build-time reference (verified earlier)"
  else P_RESULT=CREATE; P_MSG="compare PCR4/12/13 of instance $iid (console $EVID) with the build-time reference of $(cur_ami)"; fi
}
# console_read <var> <iid>: serial console output (--latest, CR removed) into <var>; "" while there is none yet or the
# instance is not found (yet); any other error (AccessDenied, throttling, ...) stops the deploy with that error (q)
console_read() {
  local __c=""
  q __c aws ec2 get-console-output --instance-id "$2" --latest --query Output --output text
  printf -v "$1" '%s' "${__c//$'\r'/}"
}
# rollback_hint <iid>: the exact manual rollback commands (previous launch template version = the newest version below the
# pinned one whose AMI is an older image still recorded; read-only lookups, a failed lookup leaves a placeholder)
rollback_hint() {
  local lt="" pin="" prev="" pami="" o v im
  read -r lt pin < <(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
      --query 'AutoScalingGroups[0].LaunchTemplate.[LaunchTemplateId,Version]' --output text 2>/dev/null || true) || true
  if [[ "$lt" == lt-* ]] && [[ "$pin" =~ ^[0-9]+$ ]]; then
    while read -r v im; do
      [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -lt "$pin" ] || continue
      for o in $(old_amis); do [ "$im" = "$o" ] && { prev=$v; pami=$im; }; done
    done < <(aws ec2 describe-launch-template-versions --launch-template-id "$lt" \
               --query 'LaunchTemplateVersions[].[VersionNumber,LaunchTemplateData.ImageId]' --output text 2>/dev/null | sort -n || true)
  fi
  printf '%s' "aws autoscaling update-auto-scaling-group --auto-scaling-group-name $ASG --launch-template LaunchTemplateId=${lt:-<launch template id of $ASG>},Version=${prev:-<previous version number>}"
  printf '%s' " ; then aws autoscaling terminate-instance-in-auto-scaling-group --instance-id $1 --no-should-decrement-desired-capacity"
  printf '%s' " (the ASG relaunches from that version${pami:+, AMI $pami}; the old image and its role are still approved). A later lp/10-deploy.sh run rolls forward to the AMI of record again."
}
# vp_fail <iid> <what failed> <can it decrypt>: stop verify-pcr; nothing is recorded, drop-old will refuse
vp_fail() {
  die "verify-pcr FAILED on $1: $2. $3 Both PCR4 values (old and new image) stay approved in the key policy until a later run passes verify-pcr (drop-old refuses until then; no automatic rollback). Recovery: (1) fix the cause and run lp/10-deploy.sh again (it rebuilds / rolls as needed and repeats verify-pcr), or (2) roll back by hand: $(rollback_hint "$1")"
}
# evidence_block <iid>: the last complete $EVID block on the serial console, lines starting with "$EVID " (polls max 15 min;
# lp_evidence_last: the image re-prints the block every 3 min, so a console flushed by other output gets a new one)
evidence_block() {
  local out blk i
  for i in $(seq 1 60); do
    console_read out "$1"
    blk=$(lp_evidence_last "$EVID" <<<"$out")
    grep -q "^$EVID end" <<<"$blk" && { printf '%s\n' "$blk"; return 0; }
    log "waiting for the boot evidence on the console of $1 ($i/60)"; sleep 15
  done
  return 1
}
do_verify_pcr() {
  local iid a blk p4 p12 p13 want pub
  iid=$(cur_iid); a=$(cur_ami); [ -n "$iid" ] || die "no InService instance of $ASG on the AMI of record $a"
  blk=$(evidence_block "$iid") || die "no complete $EVID block on the console of $iid after 15 min"
  pcr() { sed -n "s/^$EVID  *$1 *: 0x\([0-9A-Fa-f]*\).*/\1/p" <<<"$blk" | tail -1 | lower; }
  p4=$(pcr 4); p12=$(pcr 12); p13=$(pcr 13)
  want=$(reg_pcr4 "$a"); [ -n "$want" ] || want=$(val "${S}_${V}_PCR4")
  log "live ($iid): PCR4 ${p4:0:16}... PCR12 ${p12:0:8}... PCR13 ${p13:0:8}...; reference PCR4 ${want:0:16}..."
  [[ "$want" =~ $HEX96 ]] || die "no build-time PCR4 reference for $a"
  want_approval
  if [ "$p4" != "$want" ]; then
    case " $A_OLD " in
      *" $p4 "*) vp_fail "$iid" "PCR4 mismatch: live $p4, build-time reference $want" "WARNING: its live PCR4 is the PCR4 of an older image that the key policy still approves, so this instance CAN decrypt." ;;
      *) vp_fail "$iid" "PCR4 mismatch: live $p4, build-time reference $want (the instance does not run the image that was built)" "The new instance cannot decrypt (fail-safe: KMS releases the key only to an approved PCR4)." ;;
    esac
  fi
  [ "$p12" = "$ZERO96" ] || vp_fail "$iid" "PCR12 is not all-zero ($p12)" "The new instance cannot decrypt (fail-safe: the key policy requires PCR12 = 0)."
  [ "$p13" = "$ZERO96" ] || vp_fail "$iid" "PCR13 is not all-zero ($p13)" "The new instance cannot decrypt (fail-safe: the key policy requires PCR13 = 0)."
  grep -qE "^$EVID git=[^ ]+ scheme=$SC profile=$PROFILE\$" <<<"$blk" \
    || vp_fail "$iid" "the build-info does not say scheme=$SC profile=$PROFILE: $(grep "^$EVID git=" <<<"$blk")" "Its PCR4/12/13 match the approved new image, so it CAN decrypt; the image is not the one lp.env asks for."
  if [ "$SC" = b ]; then
    pub=$(sed -n "s/^$EVID cosign_pub_sha256=//p" <<<"$blk" | head -1)
    [ -n "$pub" ] && [ "$pub" = "$(sha_file "$STATE/cosign.pub")" ] \
      || vp_fail "$iid" "the image carries cosign_pub_sha256 '${pub:-none}', not the sha256 of .state/cosign.pub" "Its PCR4/12/13 match the approved new image, so it CAN decrypt, but its launcher will not accept releases signed with alias/$PREFIX-sign."
  fi
  state_set LP_PCR_VERIFIED "$iid"
  log "instance $iid: PCR4/12/13 == build-time reference of $a"
}

# ====================================================================================================== drop-old
# old_amis: AMIs this script uploaded (registry) that are not the AMI of record
old_amis() { local a; a=$(cur_ami); reg_amis | grep -vxF "${a:-none}" || true; }
other_role_present() { local x=""; q x aws iam get-role --role-name "$OTHER_ROLE" --query Role.RoleName --output text; [ -n "$x" ]; }
probe_drop_old() {
  local a pol olds extra=0 other=0 iid
  if img_pending; then P_RESULT=CREATE; P_MSG="after verify-pcr: drop the old PCR4 (image ${LP_AMI_VAR:-?}, fingerprint $LP_AMI_FP) from the key policy, deregister the old AMI $(cur_ami), delete its snapshot$([ "${LP_AMI_VAR:-$VAR}" != "$VAR" ] && echo ", delete the role $OTHER_ROLE" || :)"; return; fi
  a=$(cur_ami)
  if [ -z "$a" ]; then P_RESULT=SKIP; P_MSG="not needed: first deployment (no earlier image to drop)"; return; fi
  olds=$(old_amis | tr '\n' ' '); olds="${olds% }"
  pol=$(key_policy)
  if [ -n "$pol" ] && ! jq -e 'any(.Statement[]; .Sid == "BootstrapDenyAllDecrypt")' <<<"$pol" >/dev/null 2>&1; then
    want_approval
    policy_matches "$pol" "$A_PCR4" "$(role_arn "$VAR")" || extra=1
  fi
  other_role_present && other=1
  if [ -z "$olds" ] && [ "$extra" = 0 ] && [ "$other" = 0 ]; then
    P_RESULT=SKIP; P_MSG="no old image: key policy approves only the image of record, no older AMI recorded, no $OTHER_ROLE"; return; fi
  iid=$(cur_iid)
  P_RESULT=CREATE
  P_MSG="$([ "$extra" = 1 ] && echo "key policy back to PCR4 ${A_PCR4:0:16}... + role $ROLE_NAME only; " || :)$([ -n "$olds" ] && echo "deregister $olds + snapshot(s); " || :)$([ "$other" = 1 ] && echo "delete role $OTHER_ROLE; " || :)$([ -n "$iid" ] && [ "${LP_PCR_VERIFIED:-}" = "$iid" ] || echo "(after verify-pcr on the new instance)")"
}
# delete_other_role: the ONE-role rule: after a profile switch the role of the other profile goes, with
# its instance profile. Fail closed, every check BEFORE the first change:
#  (b) every instance profile the role belongs to must be tagged Project=<P>; a foreign one stops (nothing is touched);
#  (a) refuse (naming them) while an instance, any ASG (its launch template version / launch configuration, $Latest /
#      $Default resolved) or the DEFAULT or LATEST version of any <P>-* launch template references one of those
#      instance profiles. Older non-default versions of <P>-* templates that reference it (e.g. the versions of
#      <P>-<s>-asg before the switch) do not block: they only get a log line (design decision: they are unusable after
#      drop-old - their AMI is deregistered and the role deleted; the ops policy has no DeleteLaunchTemplateVersions);
#  (c) every list / describe goes through q: an error stops the step, it is never read as "nothing listed".
# Only the instance profile named like the role is deleted; another (ours by tag) only loses the role.
in_words() { case " $2 " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
profile_refs() {   # profile_refs "<profile names>": sets REFS (blocking references) and logs the stale template versions
  local ips="$1" ip arn="" n="" l="" asg lt v lc d="" lts="" id name def lat vers="" vn pr k
  REFS=""
  for ip in $ips; do
    q arn aws iam get-instance-profile --instance-profile-name "$ip" --query InstanceProfile.Arn --output text
    [ -n "$arn" ] || continue
    q n aws ec2 describe-instances --filters "Name=iam-instance-profile.arn,Values=$arn" \
        Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped --query 'Reservations[].Instances[].InstanceId' --output text
    [ -z "$n" ] || REFS="$REFS instance(s) $(echo $n) use $ip;"
  done
  q l aws autoscaling describe-auto-scaling-groups --query 'AutoScalingGroups[].[AutoScalingGroupName, LaunchTemplate.LaunchTemplateId || MixedInstancesPolicy.LaunchTemplate.LaunchTemplateSpecification.LaunchTemplateId || `-`, LaunchTemplate.Version || MixedInstancesPolicy.LaunchTemplate.LaunchTemplateSpecification.Version || `$Default`, LaunchConfigurationName || `-`]' --output text
  while read -r asg lt v lc; do
    [ -n "$asg" ] || continue
    d=""
    if [ "$lt" != - ]; then
      q d aws ec2 describe-launch-template-versions --launch-template-id "$lt" --versions "$v" \
          --query 'LaunchTemplateVersions[0].LaunchTemplateData.IamInstanceProfile.[Name,Arn]' --output text
    elif [ "$lc" != - ]; then
      q d aws autoscaling describe-launch-configurations --launch-configuration-names "$lc" --query 'LaunchConfigurations[0].IamInstanceProfile' --output text
    fi
    for pr in $d; do in_words "${pr##*/}" "$ips" && REFS="$REFS ASG $asg ($([ "$lt" != - ] && echo "launch template $lt version $v" || echo "launch configuration $lc")) uses ${pr##*/};"; done
  done <<<"$l"
  q lts aws ec2 describe-launch-templates --filters "Name=launch-template-name,Values=$PREFIX-*" \
      --query 'LaunchTemplates[].[LaunchTemplateId,LaunchTemplateName,DefaultVersionNumber,LatestVersionNumber]' --output text
  while read -r id name def lat; do
    [ -n "$id" ] || continue
    q vers aws ec2 describe-launch-template-versions --launch-template-id "$id" \
        --query 'LaunchTemplateVersions[].[VersionNumber, LaunchTemplateData.IamInstanceProfile.Name || LaunchTemplateData.IamInstanceProfile.Arn || `-`]' --output text
    while read -r vn pr; do
      [ -n "$vn" ] && in_words "${pr##*/}" "$ips" || continue
      if [ "$vn" = "$def" ] || [ "$vn" = "$lat" ]; then
        if [ "$vn" = "$def" ] && [ "$vn" = "$lat" ]; then k="default/latest"; elif [ "$vn" = "$def" ]; then k=default; else k=latest; fi
        REFS="$REFS launch template $name ($id) version $vn ($k) uses ${pr##*/};"
      else log "launch template $name ($id) version $vn uses ${pr##*/}: stale version, unusable after drop-old (AMI deregistered, role deleted); not blocking"; fi
    done <<<"$vers"
  done <<<"$lts"
}
delete_other_role() {
  local r="$OTHER_ROLE" p ip ips="" inl="" att="" tg=""
  require_project_tag "$r" role
  q ips aws iam list-instance-profiles-for-role --role-name "$r" --query 'InstanceProfiles[].InstanceProfileName' --output text
  q inl aws iam list-role-policies --role-name "$r" --query PolicyNames --output text
  q att aws iam list-attached-role-policies --role-name "$r" --query 'AttachedPolicies[].PolicyArn' --output text
  for ip in $ips; do
    RETRY_DENIED_N=1 qt tg aws iam list-instance-profile-tags --instance-profile-name "$ip" --query "Tags[?Key=='Project'].Value | [0]" --output text
    [ "$tg" = "$PREFIX" ] || die "role $r is in instance profile $ip, which is tagged Project=${tg:-none} (not ours): not touching the role or any profile (remove $r from $ip by hand, or leave the role)"
  done
  profile_refs "$ips"
  [ -z "$REFS" ] || die "not deleting role $r / instance profile(s) $(echo $ips): still referenced:$REFS (point them at $ROLE_NAME or delete them, then run --from drop-old)"
  for p in $inl; do aws iam delete-role-policy --role-name "$r" --policy-name "$p"; done
  for p in $att; do aws iam detach-role-policy --role-name "$r" --policy-arn "$p"; done
  for ip in $ips; do
    aws iam remove-role-from-instance-profile --instance-profile-name "$ip" --role-name "$r"
    if [ "$ip" = "$r" ]; then aws iam delete-instance-profile --instance-profile-name "$ip"
    else log "instance profile $ip (Project=$PREFIX, other name): role $r removed, profile kept"; fi
  done
  aws iam delete-role --role-name "$r"
  state_unset "$([ "$OTHER_VAR" = lab ] && echo "${S}_LAB_ROLE_ARN" || echo "${S}_ROLE_ARN")"
  log "deleted role $r (and its instance profile): the deployment has one instance role, $ROLE_NAME"
}
do_drop_old() {
  local iid o ov n="" ex="" i k
  iid=$(cur_iid)
  [ -n "$iid" ] && [ "${LP_PCR_VERIFIED:-}" = "$iid" ] || die "verify-pcr has not passed on the current instance (${iid:-none}); the old image stays approved (run --from verify-pcr)"
  [ -z "$(stale_instances)" ] || die "ASG $ASG still runs a stale instance (AMI / type / profile: $(stale_instances | tr '\n' ';')); run step asg"
  want_approval
  if ! policy_matches "$(key_policy)" "$A_PCR4" "$(role_arn "$VAR")"; then
    ROLE_ARNS="$(role_arn "$VAR")" bash "$ROOT/infra/70-release-key.sh" "$SC" "$VAR" >&2
    policy_matches "$(key_policy)" "$A_PCR4" "$(role_arn "$VAR")" || die "the key policy still approves more than the image of record"
    log "key policy: only PCR4 ${A_PCR4:0:16}... and role $ROLE_NAME"
  fi
  state_unset "${S}_OLD_PCR4"
  for o in $(old_amis); do
    ov=$(reg_var "$o")
    for i in $(seq 1 40); do   # the old instance was terminated by the roll; 95-prune-amis.sh refuses an AMI in use
      q n aws ec2 describe-instances --filters "Name=image-id,Values=$o" Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped \
          --query 'length(Reservations[].Instances[])' --output text
      [ "${n:-0}" = 0 ] && break
      log "AMI $o: $n instance(s) not terminated yet ($i/40)"; sleep 15
    done
    [ "${n:-0}" = 0 ] || die "AMI $o is still used by $n instance(s) after 10 min"
    # an old image of the other profile: its <S>_<V>_* state of record goes (95-prune-amis.sh refuses AMIs named in state)
    if [ -n "$ov" ] && [ "$ov" != "$VAR" ]; then
      k="${S}_$(tr a-z A-Z <<<"$ov")"
      [ "$(val "${k}_AMI")" != "$o" ] || state_unset "${k}_AMI" "${k}_SNAP" "${k}_PCR4" "${k}_PCR7" "${k}_PCR12" "${k}_IID" "${k}_LT"
    fi
    q ex aws ec2 describe-images --owners self --image-ids "$o" --query 'Images[0].ImageId' --output text
    if [ -n "$ex" ]; then bash "$ROOT/infra/95-prune-amis.sh" "$o" >&2 || die "infra/95-prune-amis.sh $o failed (see above)"
    else log "AMI $o no longer exists"; fi
    state_unset "$(reg_key "$o")"
  done
  if other_role_present; then delete_other_role; fi
  reload_state
}

# ====================================================================================================== seal
SEAL_TODO=""
plain_file() { echo "$STATE/$SC-$1.txt"; }
probe_seal() {
  local a sid tg="" arn="" rec k
  SEAL_TODO=""
  if [ -z "$DEMO_APPS" ]; then P_RESULT=SKIP; P_MSG="not needed: APPS ($APPS) has no demo app (wallet, web)"; return; fi
  k=$(val "$KEYVAR")
  if [ -z "$k" ]; then P_RESULT=CREATE; P_MSG="seal demo secrets $PREFIX/$SC-{${DEMO_APPS// /,}} (random 256-bit, KMS Encrypt with app context; needs release-key)"; return; fi
  for a in $DEMO_APPS; do
    sid="$PREFIX/$SC-$a"
    q arn aws secretsmanager describe-secret --secret-id "$sid" --query ARN --output text
    if [ -n "$arn" ]; then
      q tg aws secretsmanager describe-secret --secret-id "$sid" --query "Tags[?Key=='Project'].Value | [0]" --output text
      [ "$tg" = "$PREFIX" ] || die "secret $sid exists but is not tagged Project=$PREFIX (not ours)"
    fi
    rec=$(val "LP_SEALED_${S}_$(tr a-z- A-Z_ <<<"$a")")
    [ -n "$arn" ] && [ "$rec" = "$k" ] && [ -s "$(plain_file "$a")" ] || SEAL_TODO="$SEAL_TODO $a"
  done
  if [ -z "$SEAL_TODO" ]; then P_RESULT=SKIP; P_MSG="secrets $PREFIX/$SC-{${DEMO_APPS// /,}} sealed under $k"
  else P_RESULT=CREATE; P_MSG="seal$SEAL_TODO: random 256-bit value (.state/$SC-<app>.txt), KMS Encrypt with app=<app>, ciphertext in $PREFIX/$SC-<app>"; fi
}
do_seal() {
  local a f
  for a in $SEAL_TODO; do
    f=$(plain_file "$a")
    [ -s "$f" ] || ( umask 077; printf '%s' "$(openssl rand -hex 32)" > "$f" )
    bash "$ROOT/ci/seal-secret.sh" "$SC" "$a" "$a" "$f" >&2
    state_set "LP_SEALED_${S}_$(tr a-z- A-Z_ <<<"$a")" "$(val "$KEYVAR")"
  done
}

# ====================================================================================================== own apps
# app_check <evidence block>: one line per own app (CUST_APPS: APPS without the demo apps) from the boot evidence:
# unit state, automatic restarts this boot, the last keyd result and the last deny reason of this boot (images with
# per-app statistics; older images: the unit state and the deny counts only). Sets APP_LINES ("OK   app ..." / "WARN app ..." + hint),
# APP_NWARN, APP_CHECKED=1. Never fails the deploy: an app of your own that does not run is the app owner's to fix (most
# often: it reads a secret that is not sealed yet -> keyd internal / ResourceNotFoundException, the app exits, systemd
# restarts it every 5 s).
APP_LINES=""; APP_NWARN=0; APP_CHECKED=0
app_check() {
  local blk="$1" a st rs last ld why sec reason detail
  APP_LINES=""; APP_NWARN=0; APP_CHECKED=1
  for a in $CUST_APPS; do
    st=$(sed -n "s/^$EVID is-active app-$a\.service: //p" <<<"$blk" | tail -1)
    if [ -z "$st" ] && [ "$SC" = b ]; then
      APP_LINES+="INFO app $a: no app-$a.service in the boot evidence (scheme B: not released yet? lp/biz/release.sh --app $a ...)"$'\n'; continue; fi
    rs=$(sed -n "s/^$EVID restarts app-$a\.service: //p" <<<"$blk" | tail -1)
    last=$(sed -n "s/^$EVID keyd last app=$a result=\([a-z]*\) .*/\1/p" <<<"$blk" | tail -1)
    ld=$(sed -n "s/^$EVID keyd last-deny app=$a //p" <<<"$blk" | tail -1)
    sec=$(sed -n 's/^secret=\([^ ]*\) .*/\1/p' <<<"$ld"); reason=$(sed -n 's/.* reason=\([^ ]*\) .*/\1/p' <<<"$ld")
    detail=$(sed -n 's/.* detail=//p' <<<"$ld")
    why=""
    case "$st" in active/running) ;; *) why="not active (${st:-not in the boot evidence})" ;; esac
    if [[ "${rs:-0}" =~ ^[0-9]+$ ]] && [ "${rs:-0}" -gt 0 ]; then why="${why:+$why, }$rs automatic restart(s) this boot"; fi
    if [ "$last" = deny ] || { [ -z "$last" ] && grep -q "^$EVID keyd deny app=$a " <<<"$blk"; }; then
      why="${why:+$why; }keyd ${reason:-deny}${sec:+ for secret $sec}${detail:+ ($detail)}"
      case "$detail" in *ResourceNotFoundException*) why="$why = $PREFIX/$SC-$sec does not exist in Secrets Manager (not sealed)" ;; esac
    fi
    if [ -z "$why" ]; then APP_LINES+="OK   app $a: $st${last:+, last keyd result: $last}"$'\n'; continue; fi
    APP_NWARN=$((APP_NWARN + 1))
    APP_LINES+="WARN app $a: $why"$'\n'
    APP_LINES+="     if it reads a secret that is not sealed yet: lp/biz/seal.sh --app $a --secret ${sec:-<name>}, then on the instance systemctl restart app-$a (or replace the instance); app log: journalctl -u app-$a -b"$'\n'
  done
}
# app_check_console: app_check on the latest complete evidence block of the instance (one console read, no polling;
# a read error or no complete block is reported in APP_LINES, never fatal)
app_check_console() {
  local iid out blk
  iid=$(cur_iid)
  if [ -z "$iid" ]; then APP_LINES="INFO no InService instance: own apps not checked"$'\n'; APP_NWARN=0; APP_CHECKED=1; return 0; fi
  out=$(aws ec2 get-console-output --instance-id "$iid" --latest --query Output --output text 2>&1) \
    || { APP_LINES="WARN cannot read the console of $iid: $(tr '\n' ' ' <<<"$out" | cut -c1-200)"$'\n'; APP_NWARN=1; APP_CHECKED=1; return 0; }
  blk=$(lp_evidence_last "$EVID" <<<"${out//$'\r'/}")
  if [ -z "$blk" ]; then APP_LINES="WARN no complete $EVID block on the console of $iid yet (re-printed every 3 min; lp/biz/node-health.sh --console $iid later)"$'\n'; APP_NWARN=1; APP_CHECKED=1; return 0; fi
  app_check "$blk"
}

# ====================================================================================================== smoke
smoke_fp() { local a o; o="$(cur_iid)|$(val "$KEYVAR")"; for a in $DEMO_APPS; do o="$o|$a:$(sha_file "$(plain_file "$a")" 2>/dev/null)"; done; echo "$o"; }
probe_smoke() {
  local iid
  if [ -z "$DEMO_APPS" ]; then P_RESULT=SKIP; P_MSG="not needed: APPS ($APPS) has no demo app (wallet, web)"; return; fi
  if img_pending; then P_RESULT=CREATE; P_MSG="demo apps on the new instance: 200 with the sealed sha256 (after asg)"; return; fi
  iid=$(cur_iid)
  if [ -z "$iid" ] || [ -z "$(val "$KEYVAR")" ]; then P_RESULT=CREATE; P_MSG="serial console: demo app(s) $DEMO_APPS got 200 with the sealed sha256$([ "$ENABLE_SSM" = true ] && echo "; SSM: keyd active + the same in the app journal" || :) (needs asg + seal)"; return; fi
  if [ "${LP_SMOKE_OK:-}" = "$(smoke_fp)" ]; then P_RESULT=SKIP; P_MSG="smoke test passed earlier on $iid for this key / these secrets"
  else P_RESULT=CREATE; P_MSG="instance $iid: demo app(s) $DEMO_APPS -> 200 with the sealed sha256 (console$([ "$ENABLE_SSM" = true ] && echo " + SSM" || :))"; fi
}
do_smoke() {
  local iid a want l ok i con bad f out blk
  iid=$(cur_iid); [ -n "$iid" ] || die "no InService instance on the AMI of record"
  for i in $(seq 1 40); do   # the demo apps retry every 30 s; the secrets may have been sealed after boot
    console_read con "$iid"
    ok=1; bad=""
    for a in $DEMO_APPS; do
      want=$(sha_file "$(plain_file "$a")")
      l=$(grep -a '"event": "demo"' <<<"$con" | sed 's/^.*\]: //' | jq -c --arg a "$a" 'select(.secret == $a and .status == 200)' 2>/dev/null | tail -1)
      if [ -z "$l" ]; then ok=0
      elif [ "$(jq -r .sha256 <<<"$l")" != "$want" ]; then bad="$bad $a"; fi
    done
    [ -z "$bad" ] || die "smoke: demo app(s)$bad got 200 with a sha256 different from the sealed value"
    [ "$ok" = 0 ] || break
    log "smoke: waiting for demo lines with 200 on the console of $iid ($i/40)"; sleep 15
  done
  [ "$ok" = 1 ] || die "smoke: not every demo app ($DEMO_APPS) got 200 on $iid within 10 min (console: aws ec2 get-console-output --instance-id $iid --latest; the demo apps need CONSOLE=true in lp/apps/<app>/app.env (scheme A), otherwise their lines go to the journal only)"
  log "smoke (console): $DEMO_APPS -> 200, sha256 == sealed value"
  if [ "$ENABLE_SSM" = true ]; then
    f=$(mktemp)
    { echo "systemctl is-active keyd"
      for a in $DEMO_APPS; do echo "echo \"LP_DEMO $a \$(journalctl -u app-$a.service -o cat --no-pager | grep '\"event\": \"demo\"' | grep '\"status\": 200' | tail -1)\""; done; } > "$f"
    out=$(sh "$SS" "$iid" "$f" 8 2>&1) || { rm -f "$f"; die "smoke: SSM command on $iid failed: $(tail -n 5 <<<"$out")"; }
    rm -f "$f"
    grep -qx active <<<"$out" || die "smoke (SSM): keyd is not active on $iid"
    for a in $DEMO_APPS; do
      l=$(sed -n "s/^LP_DEMO $a //p" <<<"$out" | tail -1)
      [ "$(jq -r .sha256 <<<"$l" 2>/dev/null)" = "$(sha_file "$(plain_file "$a")")" ] || die "smoke (SSM): app-$a.service journal has no 200 with the sealed sha256"
    done
    log "smoke (SSM): keyd active, app journals show 200 with the sealed sha256"
  fi
  state_set LP_SMOKE_OK "$(smoke_fp)"
  if [ -n "$CUST_APPS" ]; then   # own apps: WARN only (see app_check)
    blk=$(lp_evidence_last "$EVID" <<<"$con")
    [ -n "$blk" ] || blk=$(evidence_block "$iid") || blk=""
    if [ -n "$blk" ]; then app_check "$blk"; else app_check_console; fi
    while IFS= read -r l; do [ -z "$l" ] || log "smoke (own apps): $l"; done <<<"$APP_LINES"
  fi
}

# ====================================================================================================== stop-builder
probe_stop_builder() {
  builder_state
  case "$B_STATE" in
    pending|running) P_RESULT=FIX; P_MSG="stop build host $BUILDER_ID ($B_STATE); stopped, not terminated (next build reuses it)" ;;
    *) if [ "$DRY" = 1 ] && ! ami_current; then P_RESULT=CREATE; P_MSG="stop the build host after build + upload (step builder starts it; now: ${B_STATE:-none})"
       else P_RESULT=SKIP; P_MSG="build host ${BUILDER_ID:-none}: ${B_STATE:-none}"; fi ;;
  esac
}
do_stop_builder() {
  aws ec2 stop-instances --instance-ids "$BUILDER_ID" --query 'StoppingInstances[0].CurrentState.Name' --output text >&2
  aws ec2 wait instance-stopped --instance-ids "$BUILDER_ID"
}

# ====================================================================================================== main
preflight() {
  local v who acct pol=""
  v=$(aws --version 2>&1 | head -1)
  case "$v" in
    aws-cli/2.*) ;;
    *) if [ "$DRY" = 1 ]; then log "WARNING: AWS CLI is not v2 ($v); lp/00-env-check.sh prints the offline install steps"
       else die "AWS CLI v2 required (found: $v); lp/00-env-check.sh prints the offline install steps"; fi ;;
  esac
  for v in jq python3 openssl; do command -v "$v" >/dev/null || die "$v not found (lp/00-env-check.sh)"; done
  if [ "$SC" = b ] && ! command -v "$COSIGN" >/dev/null; then
    if [ "$DRY" = 1 ]; then log "WARNING: cosign ($COSIGN) not found; a real run of scheme B stops here"; else die "cosign ($COSIGN) not found (scheme B; lp/00-env-check.sh)"; fi
  fi
  who=$(aws sts get-caller-identity --query Arn --output text) || die "aws sts get-caller-identity failed"
  acct=$(aws sts get-caller-identity --query Account --output text)
  [ "$acct" = "$ACCOUNT" ] || die "credentials are for account $acct but lp.env says $ACCOUNT"
  q pol aws iam get-policy --policy-arn "$BOUNDARY_ARN" --query Policy.Arn --output text
  if [ -z "$pol" ]; then
    if [ "$DRY" = 1 ]; then log "WARNING: permissions boundary policy $BOUNDARY_ARN not found (a real run stops here: the administrator runs lp/admin/apply-policies.sh first)"
    else die "permissions boundary policy $BOUNDARY_ARN not found: the administrator must run lp/admin/apply-policies.sh first"; fi
  fi
  say "caller $who | account $ACCOUNT | region $REGION | PREFIX $PREFIX | SCHEME $SC | ENABLE_SSM $ENABLE_SSM (image $PROFILE, role $ROLE_NAME) | APPS $APPS"
}
on_exit() {
  local rc=$?
  if [ $rc -ne 0 ] && [ -n "$CURRENT_STEP" ]; then
    log "stopped in step '$CURRENT_STEP' (rc=$rc). Fix the cause, then resume: lp/10-deploy.sh --from $CURRENT_STEP   (or run the script again)"
  fi
  [ -z "${LOGF:-}" ] || log "log: ${LOGF#"$ROOT"/}"
}

SUMMARY=""
run_step() {
  local s="$1" fn="${1//-/_}" t0=$SECONDS r
  CURRENT_STEP="$s"; P_RESULT=""; P_MSG=""
  "probe_$fn"
  case "$P_RESULT" in
    SKIP) printf '%-7s %-14s %s\n' SKIP "$s" "$P_MSG"; N_SKIP=$((N_SKIP + 1)); r=SKIP ;;
    CREATE|FIX|RESUME)
      printf '%-7s %-14s %s\n' "$P_RESULT" "$s" "$P_MSG"; N_WORK=$((N_WORK + 1)); r=$P_RESULT
      if [ "$DRY" = 0 ]; then "do_$fn"; printf '%-7s %-14s\n' DONE "$s"; fi ;;
    *) die "internal error: probe of step $s returned '$P_RESULT'" ;;
  esac
  SUMMARY="$SUMMARY$(printf '  %-14s %-7s %5ss' "$s" "$r" $((SECONDS - t0)))"$'\n'
  CURRENT_STEP=""
}
summary() {
  say ""
  say "== deployment ($PREFIX, scheme $SC, image $PROFILE)"
  say "ASG / instance : $ASG, ${S}_${V}_AMI $(cur_ami) (fingerprint ${LP_AMI_FP:-?}), InService $(cur_iid)"
  say "instance role  : $ROLE_NAME ($(val "$RV"))"
  say "release key    : $(val "$KEYVAR") (PCR4 $(reg_pcr4 "$(cur_ami)" | cut -c1-16)..., PCR12 = PCR13 = 0, VPC $VPC)"
  [ "$SC" != b ] || say "sign key       : ${SIGN_KEY_ARN:-?} (.state/cosign.pub); bucket ${B_BUCKET:-?}; apps in the image: ${B_APPS:-?}"
  [ -z "$DEMO_APPS" ] || say "demo secrets   : $(for a in $DEMO_APPS; do printf '%s ' "$PREFIX/$SC-$a"; done)(plaintext references .state/$SC-<app>.txt)"
  if [ -n "$CUST_APPS" ]; then
    [ "$APP_CHECKED" = 1 ] || app_check_console
    say "own apps       : $CUST_APPS (boot evidence of $(cur_iid))$([ "$APP_NWARN" = 0 ] || echo " - $APP_NWARN WARN, the deploy itself is complete")"
    printf '%s' "$APP_LINES" | sed 's/^/  /'
  fi
  say "evidence       : aws ec2 get-console-output --instance-id $(cur_iid) --latest --output text | grep $EVID"
  say "clean up       : lp/90-cleanup.sh --dry-run ; lp/90-cleanup.sh --yes"
}

[ -z "${TEST_SOURCE_ONLY:-}${DEPLOY_SOURCE_ONLY:-}" ] || return 0   # (tests, lp/biz/release.sh: source the functions without running)
mkdir -p "$LPD/out"; LOGF="$LPD/out/deploy-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee -a "$LOGF") 2>&1
trap on_exit EXIT
N_SKIP=0; N_WORK=0
say "# lp/10-deploy.sh $([ "$DRY" = 1 ] && echo --dry-run || echo run) $(date -u +%FT%TZ)${FROM:+ --from $FROM}${ONLY:+ --only $ONLY} (git $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo none))"
preflight
started=0
for s in $STEPS; do
  if [ -n "$ONLY" ]; then [ "$s" = "$ONLY" ] || continue
  elif [ -n "$FROM" ] && [ "$started" = 0 ]; then [ "$s" = "$FROM" ] || continue; fi
  started=1
  run_step "$s"
done
say ""
say "== steps (result, seconds incl. probe and waits)"; printf '%s' "$SUMMARY"
if [ "$DRY" = 1 ]; then say "dry-run: $N_SKIP step(s) would be skipped, $N_WORK step(s) would do work; nothing was changed"
else say "deploy: $N_SKIP step(s) skipped, $N_WORK step(s) did work"; fi
[ "$DRY" = 1 ] || [ "$N_WORK" -gt 0 ] || [ -n "$ONLY" ] || say "(second run: 0 changes)"
if [ "$DRY" = 0 ] && [ -z "$ONLY" ]; then summary; fi
