#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC1007,SC2034  # shell variables are used by sourced files, remote scripts and heredocs
# Build a <PREFIX> Attested AMI raw image on the builder (LOCAL driver).
#   bash infra/20-build.sh <scheme a|b> <profile prod|lab> [variant]      (variant defaults to the profile)
#   COLLECT_ONLY=1 bash infra/20-build.sh ...   do not start a build, only poll + collect the result of a running one
#   NO_WAIT=1 bash infra/20-build.sh ...        start only (no polling); collect later with COLLECT_ONLY=1
#   VARIANT_PATCH=image/variants/<x>.sh bash infra/20-build.sh <s> <p> <variant>
#                                              build variant: after staging (step 1, before placeholders are rendered)
#                                              run `bash <patch> <staged desc dir>` (env STATE, SCHEME, PROFILE, VAR).
#                                              The patch file must be tracked in git and unmodified (it is part of the
#                                              build inputs / dirty check). The exact difference of the staged tree
#                                              (diff -ruN before/after) goes to tests/out/build-<s>-<variant>.variant.txt.
#                                              Without VARIANT_PATCH a variant name only changes output/state names.
#                                              Refused for variant names prod / lab / = the profile (a patched build must
#                                              never write the <S>_PROD_* / <S>_LAB_* state of record). A patched build
#                                              bakes "variant=<variant> variant_patch_sha256=<sha256 of the patch file>"
#                                              into /etc/<PREFIX>/build-info (and so into the build summary); unpatched
#                                              builds keep build-info without a variant line.
# 1. stages (locally) the KIWI description: image/common + overlay image/<scheme>/root -> desc/root;
#    file and directory names containing the PREFIX placeholder are renamed right after the copy (so e.g.
#    image/common/root/usr/local/sbin/<placeholder>-evidence becomes /usr/local/sbin/<PREFIX>-evidence);
#    keyd/keyd + keyd/tpm-scrub.sh -> root/opt/keyd/; B: launcher/ec2poc_launcher -> root/opt/<PREFIX>-launcher/
#    (the python package keeps its name ec2poc_launcher), .state/cosign.pub (infra/50-kms.sh sign) ->
#    root/etc/<PREFIX>/cosign.pub; renders the placeholders PREFIX, PREFIXUC (= PREFIX in upper case: console
#    evidence prefix <PREFIXUC>-EVIDENCE), REGION, BUCKET (B_BUCKET from infra/55-s3.sh) in the whole description
#    (root/, config.sh, appliance.kiwi), checks the rendered JSON with jq -e, dies on any leftover placeholder (in a
#    file or a file name);
#    fixed mtimes (SOURCE_DATE_EPOCH); ships it (base64 tarball) to the builder via SSM
# 2. on the builder (nohup): toolchain pinned, bakes /etc/<PREFIX>/build-info,
#    kiwi-ng --profile <profile> system build into /root/<PREFIX>/<s>-<v>
#    log /root/<PREFIX>/<s>-<v>.log, done marker /root/<PREFIX>/<s>-<v>.done (rc), summary /root/<PREFIX>/<s>-<v>.txt
# 3. polls every 30 s (max 15 min), copies the summary to tests/out/build-<s>-<v>.txt,
#    state <S>_<V>_PCR4 / _PCR7 / _PCR12 from pcr_measurements.json
# Build id (baked as git=<id>) and SOURCE_DATE_EPOCH:
#   inside a git work tree: <short git sha>[-dirty] and the HEAD commit time; -dirty when `git status --porcelain` lists
#   anything under the build inputs (modified, staged, deleted or untracked; gitignored files and .DS_Store do not count)
#   outside (no .git): nogit-<first 8 hex of sha256 over the sorted "<sha256> <mode>  <path>" list of the build inputs>,
#   SOURCE_DATE_EPOCH = $SOURCE_DATE_EPOCH if set, else the newest input mtime
#   (BUILD_ID_ONLY=1: print the build id and exit, without touching AWS / the builder)
# Apps (APPS from config.env, generated from lp/lp.env; default "wallet web"):
#   A: for each app, lp/apps/<app>/app.env (EXEC=<path relative to the app dir>, required; ENVIRONMENT="K=V K2=V2",
#      optional; CONSOLE=true|false, optional, default false: stdout/stderr to the journal only, true: journal + serial
#      console) and lp/apps/<app>/files/ -> /opt/apps/<app>/; /etc/systemd/system/app-<app>.service is generated from
#      image/a/app.service.tpl; keyd config.json "units" and the evidence drop-in After= list are generated from APPS
#   B: /etc/<PREFIX>/apps.json "apps" = APPS, "console_apps" = the demo apps (wallet, web) in APPS: the launcher starts
#      only those with StandardOutput=journal+console (smoke reads their console lines), every other app journal only
# EXTRA_PACKAGES (config.env, from lp/lp.env; default empty): space-separated AL2023 package names (each
#   ^[A-Za-z0-9][A-Za-z0-9._+-]*$, e.g. java-21-amazon-corretto-headless), installed into the image: one
#   <package name="..."/> line each in the <packages type="image"> section of the staged appliance.kiwi (after the
#   EXTRA_PACKAGES comment), and a line extra_packages=... in /etc/<PREFIX>/build-info. Part of the fingerprint.
# Build fingerprint (BUILD_FP_ONLY=1: print it and exit, without touching AWS / the builder): first 16 hex of a sha256
#   over scheme, profile, variant, PREFIX, REGION, APPS, EXTRA_PACKAGES (when set), (B) B_BUCKET + sha256 of .state/cosign.pub, and the
#   "<sha256> <mode>  <path>" list of the build inputs (infra/20-build.sh itself, image description, keyd, B: launcher,
#   A: lp/apps/<app> of every app in APPS, VARIANT_PATCH). Content and file mode only (no git sha): the same inputs give
#   the same fingerprint in any commit. Scheme B without .state/cosign.pub or B_BUCKET: no fingerprint, exit 3. A file
#   that cannot be hashed: exit 1. A started build leaves its fingerprint on the builder in /root/<PREFIX>/<s>-<v>.fp
#   (lp/10-deploy.sh compares it before it resumes or collects a build).
source "$(dirname "$0")/lib.sh"
SCHEME=${1:-}; PROFILE=${2:-}; VAR=${3:-$PROFILE}
case "$SCHEME" in a|b) ;; *) die "usage: $0 <scheme a|b> <profile prod|lab> [variant]" ;; esac
case "$PROFILE" in prod|lab) ;; *) die "usage: $0 <scheme a|b> <profile prod|lab> [variant]" ;; esac
[[ "$VAR" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "bad variant name: $VAR"
S=$(tr a-z A-Z <<<"$SCHEME"); V=$(tr a-z- A-Z_ <<<"$VAR")
sha256_of() { (sha256sum "$@" 2>/dev/null || shasum -a 256 "$@") | awk '{print $1}'; }
APPS=$(set -f; echo ${APPS-wallet web})   # single spaces, no globbing
[ -n "$APPS" ] || die "APPS is empty"
for a in $APPS; do [[ "$a" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "APPS: bad app name '$a'"; done
[ "$(printf '%s\n' $APPS | sort | uniq -d)" = "" ] || die "APPS: duplicate app name in '$APPS'"
EXTRA_PACKAGES=$(set -f; echo ${EXTRA_PACKAGES:-})   # single spaces, no globbing
for x in $EXTRA_PACKAGES; do [[ "$x" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || die "EXTRA_PACKAGES: bad package name '$x'"; done
# infra/20-build.sh itself is an input: it generates units / config / build-info, so a change of it changes the image
INPUTS="infra/20-build.sh image/common image/$SCHEME keyd/keyd keyd/tpm-scrub.sh"
[ "$SCHEME" = b ] && INPUTS="$INPUTS launcher/ec2poc_launcher"
if [ "$SCHEME" = a ]; then
  for a in $APPS; do
    [ -f "$ROOT/lp/apps/$a/app.env" ] && [ ! -L "$ROOT/lp/apps/$a" ] || die "APPS: no lp/apps/$a/app.env (scheme A app directory)"
    INPUTS="$INPUTS lp/apps/$a"
  done
fi
VPSHA=
if [ -n "${VARIANT_PATCH:-}" ]; then
  case "$VAR" in prod|lab|"$PROFILE") die "VARIANT_PATCH with variant name '$VAR' (prod / lab / the profile) is refused: a patched build needs its own variant name" ;; esac
  VARIANT_PATCH=${VARIANT_PATCH#"$ROOT/"}
  [ -f "$ROOT/$VARIANT_PATCH" ] || die "VARIANT_PATCH $VARIANT_PATCH: no such file (path relative to the repo root)"
  git -C "$ROOT" ls-files --error-unmatch -- "$VARIANT_PATCH" >/dev/null 2>&1 || die "VARIANT_PATCH $VARIANT_PATCH is not tracked in git"
  git -C "$ROOT" diff --quiet HEAD -- "$VARIANT_PATCH" || die "VARIANT_PATCH $VARIANT_PATCH has uncommitted changes"
  INPUTS="$INPUTS $VARIANT_PATCH"
  VPSHA=$(sha256_of "$ROOT/$VARIANT_PATCH")
  [[ "$VPSHA" =~ ^[0-9a-f]{64}$ ]] || die "cannot hash VARIANT_PATCH $VARIANT_PATCH"
fi
# build inputs: the files that end up in the staged description. .DS_Store, *.pyc, __pycache__/ and .pytest_cache/ are
# excluded here AND removed from the staged tree (step 1, after every copy incl. lp/apps/<app>/files), so the image and
# the fingerprint see the same files
build_inputs() {
  (cd "$ROOT" && find $INPUTS -type f ! -name .DS_Store ! -name '*.pyc' ! -path '*/__pycache__/*' \
     ! -path '*/.pytest_cache/*' | LC_ALL=C sort)
}
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
# inputs_manifest: "<sha256> <mode>  <path>" per build input (the one hashing helper of build id and fingerprint; the
# mode is part of it: cp -R keeps it in the image). Fails (exit != 0) when a sha256 or a mode cannot be read.
inputs_manifest() {
  (cd "$ROOT" && build_inputs | while IFS= read -r f; do
     h=$(sha256_of "$f"); m=$(mode_of "$f")
     [[ "$h" =~ ^[0-9a-f]{64}$ ]] && [[ "$m" =~ ^[0-7]{3,4}$ ]] || { log "cannot hash build input $f (sha256 '$h', mode '$m')"; exit 1; }
     printf '%s %s  %s\n' "$h" "$m" "$f"
   done)
}
build_inputs_hash() {
  local man h
  man=$(inputs_manifest) || die "cannot hash the build inputs"
  h=$(printf '%s\n' "$man" | sha256_of -); [[ "$h" =~ ^[0-9a-f]{64}$ ]] || die "sha256 of the build input list failed"
  echo "${h:0:8}"
}
in_git() { git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; }
build_id() {
  if in_git; then
    echo "$(cd "$ROOT" && git rev-parse --short HEAD)$(cd "$ROOT" && [ -z "$(git status --porcelain --untracked-files=all -- $INPUTS | grep -v '\.DS_Store$')" ] || echo -dirty)"
  else
    log "not a git work tree: skipping the uncommitted-changes check; build id from a sha256 over the build inputs"
    local h; h=$(build_inputs_hash) || exit 1
    echo "nogit-$h"
  fi
}
build_epoch() {
  if in_git; then (cd "$ROOT" && git log -1 --format=%ct)
  elif [ -n "${SOURCE_DATE_EPOCH:-}" ]; then echo "$SOURCE_DATE_EPOCH"
  else (cd "$ROOT" && build_inputs | while IFS= read -r f; do stat -c %Y "$f" 2>/dev/null || stat -f %m "$f"; done) \
         | sort -n | tail -1
  fi
}
if [ "${BUILD_ID_ONLY:-}" = 1 ]; then
  ID=$(build_id); E=$(build_epoch); log "SOURCE_DATE_EPOCH=$E"; echo "$ID"; exit 0
fi
# build fingerprint (see the header); lp/10-deploy.sh compares it with the one recorded for the current image.
# Scheme B without .state/cosign.pub or B_BUCKET: no fingerprint (exit 3) - the image cannot be built yet, and a
# fingerprint without the verification key must never be recorded. Any hashing failure: exit 1 (die).
build_fp() {
  local man pub="" h
  man=$(inputs_manifest) || die "cannot hash the build inputs: no build fingerprint"
  if [ "$SCHEME" = b ]; then
    [ -s "$STATE/cosign.pub" ] || { log "no build fingerprint yet: .state/cosign.pub missing (scheme B; infra/50-kms.sh sign)"; exit 3; }
    [ -n "${B_BUCKET:-}" ] || { log "no build fingerprint yet: B_BUCKET not in state (scheme B; infra/55-s3.sh)"; exit 3; }
    pub=$(sha256_of "$STATE/cosign.pub"); [[ "$pub" =~ ^[0-9a-f]{64}$ ]] || die "cannot hash .state/cosign.pub"
  fi
  h=$( {
    echo "scheme=$SCHEME profile=$PROFILE variant=$VAR prefix=$PREFIX region=$REGION apps=$APPS"
    [ -z "$EXTRA_PACKAGES" ] || echo "extra_packages=$EXTRA_PACKAGES"
    [ "$SCHEME" != b ] || echo "bucket=$B_BUCKET cosign_pub=$pub"
    printf '%s\n' "$man"
  } | sha256_of - )
  [[ "$h" =~ ^[0-9a-f]{64}$ ]] || die "sha256 of the fingerprint input failed"
  echo "${h:0:16}"
}
if [ "${BUILD_FP_ONLY:-}" = 1 ]; then build_fp; exit 0; fi
SS=${SS:-$ROOT/infra/ssm-run.sh}   # override with SS=<other helper> (same args)
[ -n "${BUILDER_ID:-}" ] || die "BUILDER_ID not in state (run infra/10-builder.sh)"
W=/root/$PREFIX; N="$SCHEME-$VAR"
APPS_JSON=$(printf '%s\n' $APPS | jq -R . | jq -cs .)
# parse_app_env <lp/apps/<app>/app.env>: KEY=VALUE lines (one pair of quotes stripped; never sourced) -> AE_EXEC AE_ENV
# AE_CONSOLE (true|false, default false)
parse_app_env() {
  local line k v n=0; AE_EXEC=; AE_ENV=; AE_CONSOLE=false
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    [[ "$line" =~ ^([A-Z_]+)=(.*)$ ]] || die "${1#$ROOT/}:$n: not KEY=VALUE"
    k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
    if [[ "$v" =~ ^\"(.*)\"$ ]] || [[ "$v" =~ ^\'(.*)\'$ ]]; then v=${BASH_REMATCH[1]}; fi
    case "$k" in
      EXEC) AE_EXEC=$v ;;
      ENVIRONMENT) AE_ENV=$v ;;
      CONSOLE) [[ "$v" =~ ^(true|false)$ ]] || die "${1#$ROOT/}:$n: CONSOLE '$v' must be true or false"; AE_CONSOLE=$v ;;
      *) die "${1#$ROOT/}:$n: unknown key $k (EXEC, ENVIRONMENT, CONSOLE)" ;;
    esac
  done < "$1"
}
# stage_apps_a: scheme A apps from lp/apps/<app> (see the header)
stage_apps_a() {
  local a AD kv ENVL OUTP UNITS='{}' AFTER= U="$R/etc/systemd/system"
  for a in $APPS; do
    AD="$ROOT/lp/apps/$a"; parse_app_env "$AD/app.env"
    [[ "$AE_EXEC" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*(/[A-Za-z0-9_][A-Za-z0-9._-]*)*$ ]] \
      || die "lp/apps/$a/app.env: EXEC '$AE_EXEC' missing or not a relative path (no leading '.', no '..')"
    [ -d "$AD/files" ] && [ ! -L "$AD/files" ] || die "lp/apps/$a/files: missing (or a symlink)"
    [ -z "$(find "$AD/files" ! -type f ! -type d)" ] || die "lp/apps/$a/files: only regular files and directories allowed: $(find "$AD/files" ! -type f ! -type d)"
    [ -f "$AD/files/$AE_EXEC" ] || die "lp/apps/$a/app.env: EXEC $AE_EXEC is not a file in lp/apps/$a/files/"
    [[ "$AE_ENV" =~ ^[A-Za-z0-9_.:/@+,=\ -]*$ ]] || die "lp/apps/$a/app.env: ENVIRONMENT has characters outside [A-Za-z0-9_.:/@+,=-] and space"
    ENVL=
    for kv in $AE_ENV; do
      [[ "$kv" =~ ^[A-Za-z_][A-Za-z0-9_]*=.*$ ]] || die "lp/apps/$a/app.env: ENVIRONMENT entry '$kv' is not K=V"
      [ "${kv%%=*}" != APP ] || die "lp/apps/$a/app.env: ENVIRONMENT must not set APP (the unit sets APP=$a)"
      ENVL="$ENVL${ENVL:+$'\n'}Environment=$kv"
    done
    mkdir -p "$R/opt/apps/$a"; cp -R "$AD/files/." "$R/opt/apps/$a/"; chmod 0755 "$R/opt/apps/$a/$AE_EXEC"
    OUTP=journal; [ "$AE_CONSOLE" = false ] || OUTP=journal+console
    ENVL="$ENVL" awk '$0 == "__ENVIRONMENT__" { if (ENVIRON["ENVL"] != "") print ENVIRON["ENVL"]; next } { print }' \
      "$ROOT/image/a/app.service.tpl" | sed -e "s|__APP__|$a|g" -e "s|__EXEC__|$AE_EXEC|g" -e "s|__OUTPUT__|$OUTP|g" > "$U/app-$a.service" \
      || die "cannot generate app-$a.service from image/a/app.service.tpl"
    [ "$(grep -cxF -e "StandardOutput=$OUTP" -e "StandardError=$OUTP" "$U/app-$a.service")" = 2 ] || die "app-$a.service: StandardOutput / StandardError not rendered ($OUTP)"
    UNITS=$(jq -c --arg u "app-$a.service" --arg a "$a" '. + {($u): $a}' <<<"$UNITS")
    AFTER="$AFTER app-$a.service"
  done
  jq -c --argjson u "$UNITS" '.units = $u' "$R/etc/keyd/config.json" > "$STG/cfg.tmp" \
    && cat "$STG/cfg.tmp" > "$R/etc/keyd/config.json" && rm -f "$STG/cfg.tmp"
  mkdir -p "$U/$PREFIX-evidence.service.d"
  printf '# %s scheme A: evidence after the baked app units (they are static units, not transient)\n[Unit]\nAfter=%s\n' \
    "$PREFIX" "${AFTER# }" > "$U/$PREFIX-evidence.service.d/10-apps.conf"
}

if [ "${COLLECT_ONLY:-}" != 1 ]; then
  FP=$(build_fp) || die "no build fingerprint (see above)"
  # ---- stage
  STG=$(mktemp -d); trap 'rm -rf "$STG"' EXIT
  D="$STG/desc"; mkdir -p "$D"
  cp -R "$ROOT/image/common/." "$D/"
  cp -R "$ROOT/image/$SCHEME/root/." "$D/root/"
  # file / directory names: __PREFIX__ -> $PREFIX (deepest first, so a renamed directory never hides a child)
  find "$D" -depth -name '*__PREFIX__*' | while IFS= read -r p; do
    b=$(basename "$p"); mv "$p" "$(dirname "$p")/${b//__PREFIX__/$PREFIX}"
  done
  R="$D/root"; mkdir -p "$R/opt/keyd" "$R/etc/$PREFIX"
  cp -R "$ROOT/keyd/keyd" "$R/opt/keyd/"; cp "$ROOT/keyd/tpm-scrub.sh" "$R/opt/keyd/"
  BUCKET=
  if [ "$SCHEME" = b ]; then
    [ -s "$STATE/cosign.pub" ] || die ".state/cosign.pub missing (run infra/50-kms.sh sign)"
    [ -n "${B_BUCKET:-}" ] || die "B_BUCKET not in state (run infra/55-s3.sh)"
    BUCKET=$B_BUCKET
    mkdir -p "$R/opt/$PREFIX-launcher"; cp -R "$ROOT/launcher/ec2poc_launcher" "$R/opt/$PREFIX-launcher/"
    cp "$STATE/cosign.pub" "$R/etc/$PREFIX/cosign.pub"
    jq -c --argjson a "$APPS_JSON" '.apps = $a | .console_apps = ($a | map(select(. == "wallet" or . == "web")))' "$R/etc/$PREFIX/apps.json" > "$STG/apps.tmp" \
      && cat "$STG/apps.tmp" > "$R/etc/$PREFIX/apps.json" && rm -f "$STG/apps.tmp"
  else
    stage_apps_a
  fi
  if [ -n "${VARIANT_PATCH:-}" ]; then
    VD="$EVD/build-$N.variant.txt"; mkdir -p "$EVD"
    cp -R "$D" "$STG/desc.orig"
    STATE="$STATE" PREFIX="$PREFIX" SCHEME="$SCHEME" PROFILE="$PROFILE" VAR="$VAR" bash "$ROOT/$VARIANT_PATCH" "$D" \
      || die "VARIANT_PATCH $VARIANT_PATCH failed"
    {
      echo "# variant $N (profile $PROFILE): VARIANT_PATCH=$VARIANT_PATCH sha256 $(sha256_of "$ROOT/$VARIANT_PATCH")" \
           "git blob $(git -C "$ROOT" rev-parse "HEAD:$VARIANT_PATCH") (HEAD $(git -C "$ROOT" rev-parse --short HEAD))"
      echo "# exact difference of the staged KIWI description (before placeholder rendering): diff -ruN unpatched patched"
      (cd "$STG" && diff -ruN desc.orig desc) || true
    } > "$VD"
    (cd "$STG" && ! diff -rq desc.orig desc >/dev/null) || die "VARIANT_PATCH $VARIANT_PATCH changed nothing"
    rm -rf "$STG/desc.orig"
    log "variant patch $VARIANT_PATCH applied; difference in $VD"
  fi
  # EXTRA_PACKAGES: one <package> line each after the EXTRA_PACKAGES comment of appliance.kiwi (<packages type="image">)
  if [ -n "$EXTRA_PACKAGES" ]; then
    K="$D/appliance.kiwi"
    [ "$(grep -c '<!-- EXTRA_PACKAGES (lp/lp.env)' "$K")" = 1 ] || die "appliance.kiwi: the EXTRA_PACKAGES comment is missing (or not unique)"
    XP="$EXTRA_PACKAGES" awk '{ print } /<!-- EXTRA_PACKAGES \(lp\/lp.env\)/ { n = split(ENVIRON["XP"], p, " "); for (i = 1; i <= n; i++) printf "        <package name=\"%s\"/>\n", p[i] }' \
      "$K" > "$STG/kiwi.tmp" && cat "$STG/kiwi.tmp" > "$K" && rm -f "$STG/kiwi.tmp"
    for x in $EXTRA_PACKAGES; do grep -qF "<package name=\"$x\"/>" "$K" || die "EXTRA_PACKAGES: $x not rendered into appliance.kiwi"; done
    log "EXTRA_PACKAGES rendered into appliance.kiwi: $EXTRA_PACKAGES"
  fi
  find "$D" \( -name __pycache__ -o -name .pytest_cache \) -prune -exec rm -rf {} +
  find "$D" \( -name '*.pyc' -o -name .DS_Store \) -exec rm -f {} +
  # render placeholders in the whole description (root/, config.sh, appliance.kiwi); cat keeps the file mode
  PREFIXUC=$(printf '%s' "$PREFIX" | tr a-z A-Z)
  grep -rlE '__[A-Z]*__' "$D" | while IFS= read -r f; do
    sed -e "s|__PREFIX__|$PREFIX|g" -e "s|__PREFIXUC__|$PREFIXUC|g" -e "s|__REGION__|$REGION|g" -e "s|__BUCKET__|$BUCKET|g" \
      "$f" > "$f.tmp" && cat "$f.tmp" > "$f" && rm -f "$f.tmp"
  done
  ! grep -rnE '__[A-Z]*__' "$D" || die "placeholder left in the staged description"
  [ -z "$(find "$D" -name '*__[A-Z]*__*')" ] || die "placeholder left in a staged file name: $(find "$D" -name '*__[A-Z]*__*')"
  # old name ec2poc: only the python package ec2poc_launcher (and its env var EC2POC_LAUNCHER_CONFIG) may keep it
  # (token match, case-insensitive; only the exact tokens ec2poc_launcher and EC2POC_LAUNCHER_CONFIG pass)
  case "$PREFIX" in *ec2poc*) ;; *)
    OLD=$(grep -rnoaiE 'ec2poc[a-z0-9_-]*' "$D" | awk -F: '$NF != "ec2poc_launcher" && $NF != "EC2POC_LAUNCHER_CONFIG"' | sed "s|^$D/||" || true)
    [ -z "$OLD" ] || die "old name ec2poc left in the staged description (file:line:token):
$OLD" ;; esac
  [ "$SCHEME" = b ] || [ ! -e "$R/etc/$PREFIX/apps.json" ] || die "apps.json in a scheme A tree"
  jq -e --arg p "$PREFIX" --arg s "$SCHEME" '.secret_prefix == "\($p)/\($s)-" and ([.secrets[].secret_id] | all(startswith("\($p)/\($s)-")))' \
    "$R/etc/keyd/config.json" >/dev/null || die "rendered keyd config.json is wrong: $(cat "$R/etc/keyd/config.json")"
  if [ "$SCHEME" = a ]; then
    jq -e --argjson a "$APPS_JSON" '.mode == "static" and .units == ($a | map({("app-\(.).service"): .}) | add)' \
      "$R/etc/keyd/config.json" >/dev/null || die "keyd config.json units do not match APPS ($APPS): $(cat "$R/etc/keyd/config.json")"
    [ "$(cd "$R/etc/systemd/system" && ls app-*.service | sed 's/^app-//; s/\.service$//' | LC_ALL=C sort | tr '\n' ' ')" \
      = "$(printf '%s\n' $APPS | LC_ALL=C sort | tr '\n' ' ')" ] || die "staged app-*.service units do not match APPS ($APPS)"
    for a in $APPS; do
      x=$(sed -n 's/^ExecStart=//p' "$R/etc/systemd/system/app-$a.service")
      [[ "$x" == /opt/apps/$a/* ]] && [ -f "$R$x" ] && [ -x "$R$x" ] || die "app-$a.service: ExecStart $x is not an executable file in the image"
    done
  fi
  if [ "$SCHEME" = b ]; then
    jq -e --arg b "$BUCKET" --arg r "$REGION" --arg p "$PREFIX" --argjson a "$APPS_JSON" '.bucket == $b and .region == $r and .console == null and .apps == $a
         and .pubkey == "/etc/\($p)/cosign.pub" and .root == "/var/lib/\($p)/apps"
         and .console_apps == ($a | map(select(. == "wallet" or . == "web")))' "$R/etc/$PREFIX/apps.json" >/dev/null \
      || die "rendered apps.json is wrong: $(cat "$R/etc/$PREFIX/apps.json")"
    grep -qx "Environment=EC2POC_LAUNCHER_CONFIG=/etc/$PREFIX/apps.json" "$R/etc/systemd/system/$PREFIX-launcher.service" \
      || die "$PREFIX-launcher.service: launcher config path not rendered"
  fi
  grep -qx "Environment=AWS_REGION=$REGION" "$R/etc/systemd/system/keyd.service" || die "keyd.service AWS_REGION not rendered"
  # boot evidence re-printed every few minutes (a console flushed by other output still ends with a complete block)
  grep -qx "Unit=$PREFIX-evidence.service" "$R/etc/systemd/system/$PREFIX-evidence.timer" 2>/dev/null \
    && grep -q "$PREFIX-evidence.timer" "$D/config.sh" || die "$PREFIX-evidence.timer missing or not enabled in config.sh"
  while IFS= read -r f; do jq -e . "$f" >/dev/null || die "invalid JSON: ${f#$R}"; done < <(find "$R" -name '*.json')
  log "staged $N: $(find "$D" -type f | wc -l | tr -d ' ') files; config.json: $(jq -c . "$R/etc/keyd/config.json")"
  # fixed mtimes (= HEAD commit time) so the same commit gives the same file metadata in the image
  EPOCH=$(build_epoch)
  [ -n "$EPOCH" ] || die "cannot determine SOURCE_DATE_EPOCH"
  TS=$(date -d "@$EPOCH" +%Y%m%d%H%M.%S 2>/dev/null || date -r "$EPOCH" +%Y%m%d%H%M.%S) || die "cannot format SOURCE_DATE_EPOCH"
  find "$STG" -exec touch -h -t "$TS" {} +
  # builder toolchain: pinned versions; dnf only when rpm -q fails
  P2_TOOLS="kiwi-cli-10.3.0-1.amzn2023 veritysetup-2.6.1-1.amzn2023.0.1 erofs-utils-1.8.6-1.amzn2023.0.1 aws-nitro-tpm-tools-1.1.2-1.amzn2023 dosfstools-4.2-1.amzn2023.0.2 xfsprogs-6.12.0-3.amzn2023.0.1 e2fsprogs"
  # the staged description goes to the build host as a file, in chunks (infra/ssm-ship.sh): one SendCommand has a
  # size limit, and application files (e.g. a 22 MB jar) are far above it ("413 Request Entity Too Large" when inlined)
  TGZF=$(mktemp); (cd "$STG" && COPYFILE_DISABLE=1 tar --no-xattrs -czf - desc 2>/dev/null) > "$TGZF"
  [ -s "$TGZF" ] || die "staging tarball empty"
  GIT=$(build_id)
  log "build id $GIT, SOURCE_DATE_EPOCH=$EPOCH, scheme=$SCHEME profile=$PROFILE variant=$VAR${VPSHA:+ variant_patch_sha256=$VPSHA}"
  SHIP=${SHIP:-$ROOT/infra/ssm-ship.sh}   # override with SHIP=<other helper> (same args; tests)
  log "staged description: $(( $(wc -c < "$TGZF") / 1024 )) KB compressed; sending it to the build host over SSM"
  bash "$SHIP" "$BUILDER_ID" "$TGZF" "$W/desc-$N.tgz" || die "could not send the build description to $BUILDER_ID (infra/ssm-ship.sh)"
  rm -f "$TGZF"
  T=$(mktemp)
  cat > "$T" <<EOS
set -u
W=$W; N=$N
mkdir -p \$W && cd \$W && rm -rf \$W/desc-\$N && mkdir -p \$W/desc-\$N
rm -f \$W/\$N.done; echo $FP > \$W/\$N.fp   # fingerprint of the inputs of this build (lp/10-deploy.sh)
tar xzf \$W/desc-\$N.tgz -C \$W/desc-\$N || { echo "cannot unpack \$W/desc-\$N.tgz"; exit 1; }
cat > \$W/build.sh <<'EOB'
#!/bin/bash
set -u
W=$W; N=\$1; P=\$2; S=\$3; GIT=\$4; EPOCH=\$5; VPSHA=\${6:-}
D=\$W/desc-\$N/desc; OUT=\$W/\$N
exec > \$W/\$N.log 2>&1
rm -f \$W/\$N.done
T0=\$(date +%s)
rpm -q $P2_TOOLS >/dev/null 2>&1 || dnf install -y $P2_TOOLS
rpm -q $P2_TOOLS || { echo "builder toolchain is not at the pinned versions"; echo 1 > \$W/\$N.done; exit 1; }
th() { (cd "\$1" && find . -type f | LC_ALL=C sort | xargs -r sha256sum | sha256sum | cut -d' ' -f1); }
BI=\$D/root/etc/$PREFIX/build-info
# no variant name in an unpatched image (identical descriptions must give identical images; variant goes to the summary only)
echo "git=\$GIT scheme=\$S profile=\$P" > \$BI
# patched variant (VARIANT_PATCH): name + sha256 of the patch file, so the image says it is not the unpatched description
[ -z "\$VPSHA" ] || echo "variant=\${N#\$S-} variant_patch_sha256=\$VPSHA" >> \$BI
echo "keyd_tree_sha256=\$(th \$D/root/opt/keyd)" >> \$BI
[ -z "$EXTRA_PACKAGES" ] || echo "extra_packages=$EXTRA_PACKAGES" >> \$BI
echo "keyd_config_sha256=\$(sha256sum \$D/root/etc/keyd/config.json | cut -d' ' -f1)" >> \$BI
if [ "\$S" = b ]; then
  echo "cosign_pub_sha256=\$(sha256sum \$D/root/etc/$PREFIX/cosign.pub | cut -d' ' -f1)" >> \$BI
  echo "launcher_tree_sha256=\$(th \$D/root/opt/$PREFIX-launcher)" >> \$BI
  echo "apps_json_sha256=\$(sha256sum \$D/root/etc/$PREFIX/apps.json | cut -d' ' -f1)" >> \$BI
else
  echo "apps_tree_sha256=\$(th \$D/root/opt/apps)" >> \$BI
fi
touch -h -d @\$EPOCH \$BI
( cd \$D/root && find . -type f | LC_ALL=C sort | xargs sha256sum ) > \$W/\$N.rootfiles.sha256
T1=\$(date +%s)
rm -rf \$OUT
# reproducibility: KIWI seeds fs UUIDs / mbrid from it, mkfs.erofs clamps mtimes to it
export SOURCE_DATE_EPOCH=\$EPOCH
kiwi-ng --loglevel 10 --profile \$P system build --description \$D --target-dir \$OUT
RC=\$?
T2=\$(date +%s)
echo "KIWI_RC=\$RC"
{
  echo "== $PREFIX image build scheme=\$S variant=\$N profile=\$P git=\$GIT\${VPSHA:+ variant_patch_sha256=\$VPSHA} (\$(date -u +%FT%TZ))"
  echo "== builder toolchain (rpm)"; rpm -q $P2_TOOLS python3-kiwi
  echo "== /etc/$PREFIX/build-info (baked)"; cat \$BI
  echo "== timing (s): stage=\$((T1-T0)) kiwi=\$((T2-T1)) KIWI_RC=\$RC"
  echo "== outputs"; ls -la \$OUT
  echo "== raw sha256"; sha256sum \$OUT/*.raw
  echo "== image rpms (selected)"; grep -E '^(kernel6.12|systemd|python3|python3-boto3|python3-botocore|python3-cryptography|tpm2-tools|aws-nitro-tpm-tools|cryptsetup|nftables|amazon-ssm-agent|openssh-server|cloud-init|awscli-2)\|' \$OUT/*.packages
  echo "== image root files sha256 (overlay root/)"; cat \$W/\$N.rootfiles.sha256
  echo "== pcr_measurements.json"; cat \$OUT/pcr_measurements.json
} > \$W/\$N.txt 2>&1
echo \$RC > \$W/\$N.done
EOB
rm -f \$W/\$N.done
nohup bash \$W/build.sh \$N $PROFILE $SCHEME "$GIT" $EPOCH "$VPSHA" >/dev/null 2>&1 &
echo "started build \$N profile=$PROFILE pid \$! log \$W/\$N.log"
EOS
  sh "$SS" "$BUILDER_ID" "$T" 2 || die "could not start the build on $BUILDER_ID"; rm -f "$T"
fi

[ "${NO_WAIT:-}" = 1 ] && { log "started $N; collect with COLLECT_ONLY=1"; exit 0; }
# ---- poll (every 30 s, max 15 min)
P=$(mktemp); printf 'if [ -f %s/%s.done ]; then echo "DONE=$(cat %s/%s.done)"; else echo RUNNING; fi; tail -n 2 %s/%s.log 2>/dev/null\n' \
  $W $N $W $N $W $N > "$P"
RC=; T0=$(date +%s)
for i in $(seq 1 30); do
  o=$(sh "$SS" "$BUILDER_ID" "$P" 1 2>&1); RC=$(sed -n 's/^DONE=//p' <<<"$o" | head -1)
  [ -n "$RC" ] && break
  log "build $N running ($(( $(date +%s) - T0 ))s): $(grep -Ev '^(ssm-run|----|RUNNING)' <<<"$o" | tail -1 | cut -c1-150)"
  sleep 30
done
rm -f "$P"
[ -n "$RC" ] || die "build $N not finished after 15 min; re-run with COLLECT_ONLY=1 to keep polling"
OUT="$EVD/build-$N.txt"; mkdir -p "$EVD"
ssm_fetch "$BUILDER_ID" "$W/$N.txt" > "$OUT" || die "could not fetch the summary $W/$N.txt"
[ "$RC" = 0 ] || die "build $N failed (KIWI rc=$RC); summary in $OUT, log $W/$N.log on $BUILDER_ID"
PJ=$(sed -n '/^== pcr_measurements.json$/,$p' "$OUT" | sed 1d)
for k in PCR4 PCR7 PCR12; do
  v=$(jq -r --arg k "$k" '.Measurements[$k]' <<<"$PJ") || die "cannot parse pcr_measurements.json"
  [[ "$v" =~ ^[0-9a-f]{96}$ ]] || die "$k from pcr_measurements.json is not sha384 hex: $v"
  state_set "${S}_${V}_$k" "$v"
  echo "${S}_${V}_$k=$v"
done
log "build $N ok; summary $OUT"
