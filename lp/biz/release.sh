#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/biz/release.sh - release ONE app version in scheme B (signed release package, no image rebuild, PCR4 unchanged).
# Run on the ops machine from the repository root, after lp/10-deploy.sh (SCHEME=b).
#
# usage: lp/biz/release.sh --app <app> --version <v> --dir <dir> --exec <relpath> [--secret <name>[=<file>]]...
#                          [--reseal] [--rollout refresh|restart|none] [--check]
#        lp/biz/release.sh --app <app> --rollback <version> [--rollout refresh|restart|none] [--check]
#   --app <app>          app name; must be in the image's app list (B_APPS = APPS at the last image build)
#   --version <v>        new version (letters, digits, '.', '+', '-'; max 64). Versions are immutable: the same version
#                        with the same package (sha256) and exec is SKIPped, with a different package it stops.
#                        This is enforced here, on the client (S3 has no "create only"): two operators releasing the same
#                        new version at the same time can race (the last upload wins); agree who releases which version.
#   --dir <dir>          directory with the app files (packed reproducibly: same files -> same sha256)
#   --exec <relpath>     executable inside <dir> that app-<app>.service runs (relative, e.g. bin/trade-svc)
#   --secret ...         seal secrets for the app first (lp/biz/seal.sh: terminal input twice, or =<file>; an existing
#                        secret is SKIPped unless --reseal)
#   --rollback <v>       point current.json back to the already released version <v> (its signature and package are
#                        verified first); nothing is packed or signed
#   --rollout refresh    (default) replace the ASG instance(s): TerminateInstanceInAutoScalingGroup (desired capacity
#                        kept, launch template unchanged), wait for the replacement InService; it deploys current.json at
#                        boot. Works for the prod image (no SSM). The time it took is printed.
#   --rollout restart    systemctl restart <P>-launcher on the instance(s) over SSM (needs ENABLE_SSM=true, lab image)
#   --rollout none       only publish; the version goes live at the next instance start
#   --check              after the rollout, independent of what the app prints: the launcher deployed <app> <version>
#                        (registry / launcher log), app-<app>.service is active, keyd has an "allow" for app <app>.
#                        refresh: from the new instance's serial console; restart: from the journal over SSM.
#                        The app must read at least one secret at start-up (the demo app reads $SECRET, else the secret
#                        named like the app: seal a secret named <app> for it).
# Steps: app (in the image) -> release (pack + sign locally, verify sha256 + signature with .state/cosign.pub, upload
# tarball, .sig, manifest; then current.json) | rollback -> seal -> rollout -> check.
# Output: "<RESULT> <step> <message>" (OK SKIP DONE FIX); re-running the same command changes nothing that is in place.
# Scheme A has no release packages: add the app under lp/apps/<app>, add it to APPS, run lp/10-deploy.sh; seal its
# secrets with lp/biz/seal.sh.
set -euo pipefail
LPB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lp/lib-lp.sh
source "$LPB_DIR/../lib-lp.sh"
usage() { sed -n '7,35p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

APP=""; VERSION=""; RB=""; DIR=""; EXEC=""; RESEAL=0; ROLLOUT=refresh; CHECK=0; SECRETS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --app) [ $# -ge 2 ] || usage; APP="$2"; shift 2 ;;
    --version) [ $# -ge 2 ] || usage; VERSION="$2"; shift 2 ;;
    --rollback) [ $# -ge 2 ] || usage; RB="$2"; shift 2 ;;
    --dir) [ $# -ge 2 ] || usage; DIR="$2"; shift 2 ;;
    --exec) [ $# -ge 2 ] || usage; EXEC="$2"; shift 2 ;;
    --secret) [ $# -ge 2 ] || usage; SECRETS+=("$2"); shift 2 ;;
    --reseal) RESEAL=1; shift ;;
    --rollout) [ $# -ge 2 ] || usage; ROLLOUT="$2"; shift 2 ;;
    --check) CHECK=1; shift ;;
    -h|--help) usage ;;
    *) echo "unknown argument $1" >&2; usage ;;
  esac
done
# ---- arguments (no AWS call yet) ------------------------------------------------------------------------------
[ -n "$APP" ] || { echo "--app is required" >&2; usage; }
[[ "$APP" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || lp_fatal "--app '$APP': lowercase letters, digits, '-', max 63 characters"
[ -n "$VERSION" ] || [ -n "$RB" ] || lp_fatal "give --version <v> (new release) or --rollback <v>"
[ -z "$VERSION" ] || [ -z "$RB" ] || lp_fatal "--version and --rollback exclude each other"
RELV="${VERSION:-$RB}"
[[ "$RELV" =~ ^[0-9A-Za-z.+-]{1,64}$ && "$RELV" != "." && "$RELV" != ".." ]] || lp_fatal "version '$RELV': letters, digits, '.', '+', '-', max 64"
case "$ROLLOUT" in refresh|restart|none) ;; *) lp_fatal "--rollout '$ROLLOUT': refresh, restart or none" ;; esac
[ "$CHECK" = 0 ] || [ "$ROLLOUT" != none ] || lp_fatal "--check needs --rollout refresh or restart (with none nothing runs the new version yet)"
if [ -n "$RB" ]; then
  [ -z "$DIR" ] && [ -z "$EXEC" ] && [ "${#SECRETS[@]}" -eq 0 ] && [ "$RESEAL" = 0 ] \
    || lp_fatal "--rollback takes no --dir / --exec / --secret / --reseal (it only points current.json to an existing release; seal with lp/biz/seal.sh)"
else
  [ -n "$DIR" ] && [ -n "$EXEC" ] || lp_fatal "a new release needs --dir <dir> and --exec <relpath>"
  [ -d "$DIR" ] || lp_fatal "--dir '$DIR' is not a directory"
  [[ "$EXEC" != /* ]] || lp_fatal "--exec '$EXEC' must be relative to --dir"
  case "/$EXEC/" in */../*|*/./*|*//*) lp_fatal "--exec '$EXEC': no '.', '..' or empty path parts" ;; esac
  [ -f "$DIR/$EXEC" ] && [ -x "$DIR/$EXEC" ] || lp_fatal "--exec: $DIR/$EXEC is not an executable file"
fi
[ "$RESEAL" = 0 ] || [ "${#SECRETS[@]}" -gt 0 ] || lp_fatal "--reseal needs --secret"
SEAL_ARGS=(--app "$APP")
for s in ${SECRETS[@]+"${SECRETS[@]}"}; do SEAL_ARGS+=(--secret "$s"); done
[ "$RESEAL" = 0 ] || SEAL_ARGS+=(--reseal)
[ "${#SECRETS[@]}" -eq 0 ] || bash "$LPB_DIR/seal.sh" "${SEAL_ARGS[@]}" --check-args   # names / files, before anything is uploaded

# ---- environment: scheme, rollout preconditions ---------------------------------------------------------------
lp_load_env
[ "$SCHEME" = b ] || lp_fatal "lp/biz/release.sh is for scheme B (lp.env SCHEME=$SCHEME). Scheme A bakes the app into the image: add the app under lp/apps/$APP (app.env + files/), add it to APPS in lp.env, run lp/10-deploy.sh; seal its secrets with lp/biz/seal.sh --app $APP --secret <name>[=<file>]"
[ "$ROLLOUT" != restart ] || [ "$ENABLE_SSM" = true ] \
  || lp_fatal "--rollout restart runs systemctl over SSM and needs the lab image (ENABLE_SSM=true in lp.env, deployed with lp/10-deploy.sh); the prod image has no SSM: use --rollout refresh (default)"
DIR_ABS=""; [ -z "$DIR" ] || DIR_ABS="$(cd "$DIR" && pwd)"
SECRET_FILES_ABS=()   # (seal.sh runs from the repository root: make relative =<file> paths absolute)
for s in ${SECRETS[@]+"${SECRETS[@]}"}; do
  if [ "$s" != "${s%%=*}" ]; then f="${s#*=}"; SECRET_FILES_ABS+=("${s%%=*}=$(cd "$(dirname "$f")" && pwd)/$(basename "$f")"); else SECRET_FILES_ABS+=("$s"); fi
done
# the deploy's functions (q, cur_iid, asg_instances, stale_instances, console_read, evidence_block, ...): sourced, not run
set --
# shellcheck source=lp/10-deploy.sh
DEPLOY_SOURCE_ONLY=1 source "$LPB_DIR/../10-deploy.sh"
cd "$ROOT"
say_r() { printf '%-7s %-8s %s\n' "$1" "$2" "$3"; }
json_lines() { sed -n 's/^[^{]*\({.*}\)[^}]*$/\1/p' | jq -cR 'fromjson? | select(type == "object")' 2>/dev/null || true; }   # JSON objects of log lines (garbled lines skipped)
for c in jq python3 "$COSIGN"; do command -v "$c" >/dev/null 2>&1 || die "$c not found in PATH (lp/00-env-check.sh)"; done
[ -n "${B_BUCKET:-}" ] && [ -n "${SIGN_KEY_ARN:-}" ] && [ -s "$STATE/cosign.pub" ] \
  || die "no B_BUCKET / SIGN_KEY_ARN / .state/cosign.pub: run lp/10-deploy.sh first (from this directory)"
PFX="releases/$APP"; MKEY="$PFX/$APP-$RELV.manifest.json"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

# ---- 1. app in the image ----------------------------------------------------------------------------------------
[ -n "${B_APPS:-}" ] || die "no B_APPS in .state/state.env (the app list of the image): run lp/10-deploy.sh first"
case " $B_APPS " in
  *" $APP "*) say_r OK app "$APP is in the image's app list ($B_APPS)" ;;
  *) die "app $APP is not in the image's app list ($B_APPS): add it to APPS in lp.env and run lp/10-deploy.sh (rebuilds the image with the new app list: a new PCR4, rolled out with old + new approved), then run this again" ;;
esac
# rollout preconditions before anything is published: the ASG runs the image of record (as lp/10-deploy.sh left it)
TARGETS=""
if [ "$ROLLOUT" != none ]; then
  [ -n "$(cur_iid)" ] && [ -z "$(stale_instances)" ] \
    || die "ASG $ASG is not in its deployed state (no InService instance on the image of record $(cur_ami) / $INSTANCE_TYPE / $ROLE_NAME, or an outdated one: $(asg_instances | tr '\n' ';')): run lp/10-deploy.sh first, or use --rollout none"
  TARGETS=$(asg_instances | awk '$2 == "InService" {print $1}' | tr '\n' ' '); TARGETS="${TARGETS% }"
  if [ "$ROLLOUT" = restart ]; then
    for i in $TARGETS; do
      ps=""; q ps aws ssm describe-instance-information --filters "Key=InstanceIds,Values=$i" --query 'InstanceInformationList[0].PingStatus' --output text
      [ "$ps" = Online ] || die "instance $i is not SSM Online (is '${ps:-not registered}'); --rollout restart needs the lab image: use --rollout refresh"
    done
  fi
fi

# ---- helpers: S3 objects, verified manifests --------------------------------------------------------------------
obj_exists() { local c=""; q c aws s3api head-object --bucket "$B_BUCKET" --key "$1" --query ContentLength --output text; [ -n "$c" ]; }
get_obj() { aws s3 cp --only-show-errors "s3://$B_BUCKET/$1" "$2" || die "download of s3://$B_BUCKET/$1 failed"; }
# verified <version>: download manifest + .sig + tarball of <version>, verify the signature with .state/cosign.pub
# (the key baked into the image), app / version fields and the tarball sha256. Sets M_SHA, M_EXEC.
verified() {
  local v="$1" m="$PFX/$APP-$1.manifest.json" d="$WORK/v-$1" got
  mkdir -p "$d"
  obj_exists "$m.sig" || die "release $APP $v: $m.sig is missing (incomplete upload); a version is immutable, release a new version"
  obj_exists "$PFX/$APP-$v.tar.gz" || die "release $APP $v: $PFX/$APP-$v.tar.gz is missing (incomplete upload); release a new version"
  get_obj "$m" "$d/m.json"; get_obj "$m.sig" "$d/m.json.sig"; get_obj "$PFX/$APP-$v.tar.gz" "$d/t.tgz"
  "$COSIGN" verify-blob --key "$STATE/cosign.pub" --signature "$d/m.json.sig" --insecure-ignore-tlog=true "$d/m.json" >/dev/null 2>&1 \
    || die "release $APP $v: the signature of $m does not verify with .state/cosign.pub (the launcher would refuse it)"
  [ "$(jq -r '.app + " " + .version' "$d/m.json" 2>/dev/null)" = "$APP $v" ] || die "release $APP $v: $m is for '$(jq -r '.app + " " + .version' "$d/m.json" 2>/dev/null)'"
  M_SHA=$(jq -r .sha256 "$d/m.json"); M_EXEC=$(jq -r .exec "$d/m.json")
  got=$(sha_file "$d/t.tgz")
  [ "$got" = "$M_SHA" ] || die "release $APP $v: tarball sha256 $got != signed $M_SHA (the launcher would refuse it)"
}
cur_manifest() {   # the manifest key current.json points to ("" without current.json); a malformed one stops
  local m
  obj_exists "$PFX/current.json" || return 0
  get_obj "$PFX/current.json" "$WORK/current.json"
  m=$(jq -er 'if type == "object" and (.manifest | type) == "string" then .manifest else error("bad") end' "$WORK/current.json" 2>/dev/null) \
    || die "s3://$B_BUCKET/$PFX/current.json is malformed (expected {\"manifest\": \"<key>\"}, got: $(head -c 200 "$WORK/current.json" | tr '\n' ' ')); inspect it, fix or remove it (aws s3 rm s3://$B_BUCKET/$PFX/current.json), then run this again"
  echo "$m"
}
set_current() {
  printf '{"manifest":"%s"}\n' "$MKEY" > "$WORK/new-current.json"
  aws s3 cp --only-show-errors --content-type application/json "$WORK/new-current.json" "s3://$B_BUCKET/$PFX/current.json"
  [ "$(cur_manifest)" = "$MKEY" ] || die "current.json does not point to $MKEY after the upload"
}

# ---- 2. release / rollback ------------------------------------------------------------------------------------------
T_START=$SECONDS
was=$(cur_manifest)   # (before anything is uploaded: a malformed current.json stops here)
if [ -z "$RB" ]; then
  if obj_exists "$MKEY"; then   # (the manifest is uploaded after the tarball and the .sig: it exists = upload complete)
    sha=$(bash "$ROOT/ci/sign-release.sh" "$APP" "$RELV" "$DIR_ABS" "$EXEC" --sha-only) || die "packing $DIR failed"
    verified "$RELV"
    [ "$M_SHA" = "$sha" ] && [ "$M_EXEC" = "$EXEC" ] \
      || die "version $RELV of $APP is already released with sha256 ${M_SHA:0:12}... exec $M_EXEC; this package is ${sha:0:12}... exec $EXEC. Versions are immutable: use a new version number"
    say_r SKIP release "$APP $RELV already uploaded with the same package (sha256 ${sha:0:12}..., exec $EXEC, signature verified)"
  else
    # pack + sign once, locally (nothing uploaded yet); verify; then upload tarball, .sig, manifest (in this order)
    B="$WORK/build"; BD="$B/$PFX"; TGZ="$BD/$APP-$RELV.tar.gz"; MAN="$BD/$APP-$RELV.manifest.json"
    bash "$ROOT/ci/sign-release.sh" "$APP" "$RELV" "$DIR_ABS" "$EXEC" --no-upload "$B" >/dev/null || die "ci/sign-release.sh failed (nothing uploaded)"
    [ -s "$TGZ" ] && [ -s "$MAN" ] && [ -s "$MAN.sig" ] || die "ci/sign-release.sh --no-upload wrote no tarball / manifest / .sig under $BD"
    sha=$(sha_file "$TGZ")
    "$COSIGN" verify-blob --key "$STATE/cosign.pub" --signature "$MAN.sig" --insecure-ignore-tlog=true "$MAN" >/dev/null 2>&1 \
      || die "the new signature of $APP $RELV does not verify with .state/cosign.pub (the key baked into the image; SIGN_KEY_ARN of another deployment?): nothing uploaded, current.json unchanged"
    [ "$(jq -r '.app + " " + .version + " " + .exec + " " + .sha256' "$MAN" 2>/dev/null)" = "$APP $RELV $EXEC $sha" ] \
      || die "the new manifest of $APP $RELV does not match the package ($(jq -c . "$MAN" 2>/dev/null); tarball sha256 $sha): nothing uploaded"
    for f in "$TGZ" "$MAN.sig" "$MAN"; do
      aws s3 cp --only-show-errors "$f" "s3://$B_BUCKET/$PFX/$(basename "$f")" || die "upload of $(basename "$f") failed (current.json unchanged; run this again)"
    done
    verified "$RELV"   # read back from S3: what the launcher will download
    [ "$M_SHA" = "$sha" ] || die "uploaded manifest of $APP $RELV has sha256 $M_SHA, the package is $sha (current.json unchanged)"
    say_r DONE release "$APP $RELV packed, signed (alias/$PREFIX-sign), verified, uploaded to s3://$B_BUCKET/$PFX/ (sha256 ${sha:0:12}...)"
  fi
else
  obj_exists "$MKEY" || die "release $APP $RELV does not exist ($MKEY not in $B_BUCKET); released versions: $(aws s3api list-objects-v2 --bucket "$B_BUCKET" --prefix "$PFX/" --query 'Contents[].Key' --output text 2>/dev/null | tr '\t' '\n' | sed -n 's|.*/'"$APP"'-\(.*\)\.manifest\.json$|\1|p' | tr '\n' ' ')"
  verified "$RELV"
  say_r OK rollback "$APP $RELV exists, signature and package verified (sha256 ${M_SHA:0:12}..., exec $M_EXEC)"
fi
if [ "$was" = "$MKEY" ]; then say_r SKIP current "releases/$APP/current.json -> $APP $RELV"
else set_current; say_r DONE current "releases/$APP/current.json -> $APP $RELV (was ${was:-none})"; fi

# ---- 3. secrets ----------------------------------------------------------------------------------------------------
if [ "${#SECRETS[@]}" -gt 0 ]; then
  SEAL_ARGS=(--app "$APP")
  for s in "${SECRET_FILES_ABS[@]}"; do SEAL_ARGS+=(--secret "$s"); done
  [ "$RESEAL" = 0 ] || SEAL_ARGS+=(--reseal)
  bash "$LPB_DIR/seal.sh" "${SEAL_ARGS[@]}" || die "lp/biz/seal.sh failed (the release is published; run this command again after fixing the cause)"
fi

# ---- check helpers (refresh: run per new instance during the rollout; restart: after it) -----------------------------
# check_evidence <iid> <console text> <evidence block>: launcher deployed $APP $RELV, app-$APP active, keyd allow for $APP
CHK_BAD=0
chk() { if [ "$1" = ok ]; then say_r OK check "$2"; else say_r FAIL check "$2"; CHK_BAD=1; fi; }
check_console() {
  local iid="$1" con="$2" blk="$3" reg dl act ka last5
  reg=$(sed -n "/^$EVID registry:\$/{n;s/^$EVID //p;}" <<<"$blk" | jq -r --arg u "app-$APP.service" '.units[$u].version // empty' 2>/dev/null || true)
  dl=$(grep -a '"event": "deploy"' <<<"$con" | json_lines | jq -r --arg a "$APP" 'select(.app == $a) | .result + " " + (.version // .reason // "")' 2>/dev/null | tail -1 || true)
  if [ "$reg" = "$RELV" ]; then chk ok "$iid: launcher registry: app-$APP.service = $APP $RELV (launcher console line: ${dl:-not on the console})"
  else chk bad "$iid: launcher registry has '${reg:-no entry}' for app-$APP.service, expected $RELV (launcher console line: ${dl:-none})"; fi
  act=$(sed -n "s/^$EVID is-active app-$APP\.service: //p" <<<"$blk" | tail -1)
  case "$act" in active/*) chk ok "$iid: app-$APP.service $act" ;; *) chk bad "$iid: app-$APP.service '${act:-not listed}' (expected active)" ;; esac
  ka=$(sed -n "s/^$EVID keyd allow app=$APP n=\([0-9]*\)\$/\1/p" <<<"$blk" | tail -1)
  if [ -z "$ka" ] && ! grep -q "^$EVID keyd results per app" <<<"$blk"; then   # older image without the per-app line: last 5 keyd lines
    last5=$(sed -n "/^$EVID keyd journal (last 5):\$/,/^$EVID end\$/p" <<<"$blk" | sed "s/^$EVID //" | json_lines | jq -c --arg a "$APP" 'select(.app == $a and .result == "allow")' 2>/dev/null | wc -l | tr -d ' ')
    [ "$last5" = 0 ] || ka=$last5
  fi
  if [ "${ka:-0}" -ge 1 ]; then chk ok "$iid: keyd allow for app $APP this boot (n=$ka)"
  else chk bad "$iid: no keyd allow for app $APP in the boot evidence (did the app read a secret within ~20 s of the launcher? is a secret sealed for app=$APP? see the deny counts: $(grep "^$EVID keyd deny app=$APP " <<<"$blk" | sed "s/^$EVID //" || true))"; fi
}
check_ssm() {
  local i="$1" o dl act reg ka kd
  o=$(sed -n "s/^LP_$i //p" <<<"$RS_OUT")
  dl=$(sed -n 's/^DEPLOY //p' <<<"$o" | json_lines | jq -r --arg a "$APP" 'select(.app == $a) | .result + " " + (.version // "") + " " + (.reason // "") + " " + (.detail // "")' | tail -1)
  case "$dl" in "allow $RELV "*) chk ok "$i: launcher deployed $APP $RELV (journal of this restart)" ;; *) chk bad "$i: launcher result for $APP after the restart: '${dl:-none}' (expected allow $RELV)" ;; esac
  reg=$(sed -n 's/^REGISTRY //p' <<<"$o" | jq -r --arg u "app-$APP.service" '.units[$u].version // empty' 2>/dev/null || true)
  [ "$reg" = "$RELV" ] && chk ok "$i: launcher registry: app-$APP.service = $APP $RELV" || chk bad "$i: registry has '${reg:-no entry}' for app-$APP.service"
  act=$(sed -n 's/^ACTIVE //p' <<<"$o" | tail -1)
  [ "$act" = active ] && chk ok "$i: app-$APP.service active" || chk bad "$i: app-$APP.service '${act:-unknown}'"
  ka=$(sed -n 's/^KEYD //p' <<<"$o" | json_lines | jq -c 'select(.result == "allow")' | wc -l | tr -d ' ')
  kd=$(sed -n 's/^KEYD //p' <<<"$o" | json_lines | jq -r 'select(.result == "deny") | .secret + ": " + .reason' | tail -3 | tr '\n' ';')
  [ "$ka" -ge 1 ] && chk ok "$i: keyd allow for app $APP since the restart (n=$ka)" || chk bad "$i: no keyd allow for app $APP within 90 s of the restart (denies: ${kd:-none})"
}
# ---- 4. rollout ----------------------------------------------------------------------------------------------------
NEW_IIDS=""; T_ROLL=0; RS_OUT=""
check_refresh() {   # check_refresh <new iid>: --check on the console of one replacement
  local i="$1" blk con
  blk=$(evidence_block "$i") || die "no complete $EVID block on the console of $i after 15 min"
  console_read con "$i"
  check_console "$i" "$con" "$blk"
}
# replace every InService instance of the ASG, one after the other, launch template unchanged; with --check each
# replacement is checked before the next instance is replaced (the first failure stops the rollout)
rollout_refresh() {
  local o n t0=$SECONDS i got before left rest
  left=" $TARGETS "
  for o in $TARGETS; do
    before=" $(asg_instances | awk '{print $1}' | tr '\n' ' ') "   # every instance the ASG lists now (also Pending ones)
    aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$o" --no-should-decrement-desired-capacity \
        --query 'Activity.Description' --output text >&2 || die "terminate-instance-in-auto-scaling-group $o failed"
    log "ASG $ASG: terminated $o (desired capacity kept); waiting for the replacement InService"
    got=""
    for i in $(seq 1 60); do
      got=""
      for n in $(asg_instances | awk -v a="$(cur_ami)" -v t="$INSTANCE_TYPE" -v p="$ROLE_NAME" '$2 == "InService" && $3 == a && $4 == t && $5 == p {print $1}'); do
        case " $TARGETS $NEW_IIDS $before " in *" $n "*) ;; *) got=$n ;; esac
      done
      [ -n "$got" ] && break
      log "ASG $ASG: waiting for the replacement of $o ($i/60): $(asg_instances | tr '\n' ';')"; sleep 15
    done
    [ -n "$got" ] || die "ASG $ASG: no replacement for $o InService after 15 min (aws autoscaling describe-scaling-activities --auto-scaling-group-name $ASG)"
    NEW_IIDS="${NEW_IIDS:+$NEW_IIDS }$got"; left="${left/ $o / }"
    log "ASG $ASG: $o replaced by $got ($((SECONDS - t0))s)"
    if [ "$CHECK" = 1 ]; then
      check_refresh "$got"
      rest=$(set -f; echo $left)
      [ "$CHK_BAD" = 0 ] || die "check FAILED on $got (replacement of $o) for $APP $RELV: rollout stopped, not replaced: ${rest:-none} (see the FAIL lines; node health: lp/biz/node-health.sh --console $got; current.json already points to $APP $RELV: lp/biz/release.sh --app $APP --rollback <previous version>)"
    fi
  done
  T_ROLL=$((SECONDS - t0))
}
# restart script (runs on the instance as root via SSM): restart the launcher, then report what it did since then
restart_script() {
  cat <<EOF
T=\$(date +%s); t0=\$(date +%s%N)
systemctl restart $PREFIX-launcher; rc=\$?
echo "LP_RC \$rc"; echo "LP_MS \$(( (\$(date +%s%N) - t0) / 1000000 ))"
if [ "$CHECK" = 1 ]; then   # give the restarted app up to 90 s for its first keyd request
  for i in \$(seq 1 18); do
    journalctl -u keyd --since "@\$T" -o cat --no-pager | grep -q '"app": "$APP", "result": "allow"' && break; sleep 5
  done
fi
journalctl -u $PREFIX-launcher --since "@\$T" -o cat --no-pager | grep '"event": "deploy"' | sed 's/^/LP_DEPLOY /'
echo "LP_ACTIVE \$(systemctl is-active app-$APP.service)"
echo "LP_REGISTRY \$(cat /run/keyd/registry.json 2>/dev/null)"
journalctl -u keyd --since "@\$T" -o cat --no-pager | grep '"app": "$APP"' | tail -n 20 | sed 's/^/LP_KEYD /'
EOF
}
rollout_restart() {
  local i f t0=$SECONDS out
  f="$WORK/restart.sh"; restart_script > "$f"
  for i in $TARGETS; do
    out=$(SSM_TAIL_LINES=300 sh "$SS" "$i" "$f" 12 2>&1) || die "SSM restart of $PREFIX-launcher on $i failed: $(tail -n 8 <<<"$out")"
    RS_OUT="$RS_OUT$(sed "s/^LP_/LP_$i /" <<<"$out")"$'\n'
    log "$i: $PREFIX-launcher restarted (rc $(sed -n 's/^LP_RC //p' <<<"$out" | tail -1), $(sed -n 's/^LP_MS //p' <<<"$out" | tail -1) ms on the instance)"
    [ "$(sed -n 's/^LP_RC //p' <<<"$out" | tail -1)" = 0 ] \
      || say_r WARN rollout "$i: $PREFIX-launcher exited non-zero (refused: $(sed -n 's/^LP_DEPLOY //p' <<<"$out" | json_lines | jq -r 'select(.result == "deny") | .app + " " + .reason' | tr '\n' ';'))"
  done
  NEW_IIDS="$TARGETS"; T_ROLL=$((SECONDS - t0))
}
case "$ROLLOUT" in
  none) say_r SKIP rollout "--rollout none: $APP $RELV goes live at the next instance start (or: lp/biz/release.sh --app $APP --rollback $RELV --rollout refresh)" ;;
  refresh) rollout_refresh
           say_r DONE rollout "refresh: instance(s) $TARGETS replaced by $NEW_IIDS (launch template unchanged) in ${T_ROLL}s" ;;
  restart) rollout_restart
           say_r DONE rollout "restart: $PREFIX-launcher restarted on $TARGETS over SSM in ${T_ROLL}s (incl. SSM round trips)" ;;
esac

# ---- 5. check (refresh: done per instance during the rollout) -------------------------------------------------------
if [ "$CHECK" = 1 ]; then
  if [ "$ROLLOUT" = restart ]; then for i in $NEW_IIDS; do check_ssm "$i"; done; fi
  [ "$CHK_BAD" = 0 ] || die "check FAILED for $APP $RELV (see the FAIL lines; node health: lp/biz/node-health.sh --console <instance-id>)"
fi
echo "release: $APP $RELV is current$([ "$ROLLOUT" = none ] || echo "; rollout $ROLLOUT ${T_ROLL}s on ${NEW_IIDS:-?}")$([ "$CHECK" = 1 ] && echo "; check passed" || echo "; not checked (--check)"); total $((SECONDS - T_START))s"
