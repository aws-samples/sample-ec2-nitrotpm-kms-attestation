#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/biz/seal.sh - seal the secrets of ONE app (scheme A and B; run on the ops machine from the repository root, after
# lp/10-deploy.sh --only release-key or a complete lp/10-deploy.sh). Each value is encrypted with the scheme's release
# key (alias/<P>-<s>-release, encryption context app=<app>) and stored as ciphertext in Secrets Manager <P>/<s>-<name>
# (ci/seal-secret.sh). Only an approved image (PCR4/12/13 in the key policy) can decrypt it; keyd: app-<app>.service only.
#
# usage: lp/biz/seal.sh --app <app> --secret <name>[=<file>]... [--reseal]
#   --app <app>              the app that reads the secrets (lowercase letters, digits, '-'; max 63)
#   --secret <name>          the app reads it as GET /v1/secrets/<name> (repeatable). Name: letters, digits, '.', '_',
#                            '-', max 128, no '/' and no '..'; several apps needing "the database password": use
#                            <app>.<key> (e.g. trade-svc.datasource.credential). Without =<file> the value is asked for on
#                            the terminal, twice, not echoed, as typed (leading / trailing spaces kept, no newline;
#                            1..4096 bytes); it goes to a temporary file under .state/ (umask 077), shredded right after
#                            sealing.
#   --secret <name>=<file>   the value is the content of <file> as it is (also a trailing newline), 1..4096 bytes
#   --reseal                 overwrite secrets that exist already (default: an existing secret is left as it is: SKIP)
# Scheme A: the app must be in APPS (lp/apps/<app>); run lp/10-deploy.sh afterwards if you added it. Scheme B: the app
# must be in the image's app list (lp/biz/release.sh deploys it).
# Output: "SKIP|SEALED secret <name>: ..." per secret, then "seal: <n> sealed, <m> skipped". Re-running is safe.
# A secret sealed by this script is recorded with its app in .state/sealed-<s>.list; sealing the same name for another
# app stops (without --reseal) instead of silently leaving a secret that the new app cannot decrypt.
set -euo pipefail
LPB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lp/lib-lp.sh
source "$LPB_DIR/../lib-lp.sh"
usage() { sed -n '9,23p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

APP=""; RESEAL=0; ARGS_ONLY=0; SECRETS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --app) [ $# -ge 2 ] || usage; APP="$2"; shift 2 ;;
    --secret) [ $# -ge 2 ] || usage; SECRETS+=("$2"); shift 2 ;;
    --reseal) RESEAL=1; shift ;;
    --check-args) ARGS_ONLY=1; shift ;;   # (lp/biz/release.sh: validate the arguments only, no AWS call)
    -h|--help) usage ;;
    *) echo "unknown argument $1" >&2; usage ;;
  esac
done
[ -n "$APP" ] || { echo "--app is required" >&2; usage; }
[[ "$APP" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || lp_fatal "--app '$APP': lowercase letters, digits, '-', max 63 characters"
[ "${#SECRETS[@]}" -gt 0 ] || lp_fatal "give at least one --secret <name>[=<file>]"
NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$'
seen=" "
for s in "${SECRETS[@]}"; do
  n="${s%%=*}"
  [[ "$n" =~ $NAME_RE ]] && [[ "$n" != *..* ]] \
    || lp_fatal "--secret '$n': letters, digits, '.', '_', '-' (max 128, first a letter or digit), no '/', no '..'"
  case "$seen" in *" $n "*) lp_fatal "--secret '$n' given twice" ;; esac
  seen="$seen$n "
  if [ "$s" != "$n" ]; then
    f="${s#*=}"
    [ -f "$f" ] && [ -r "$f" ] || lp_fatal "--secret $n=$f: not a readable file"
    sz=$(wc -c < "$f" | tr -d ' ')
    [ "$sz" -ge 1 ] && [ "$sz" -le 4096 ] || lp_fatal "--secret $n=$f: $sz bytes; a value must be 1..4096 bytes (KMS Encrypt limit)"
  fi
done
[ "$ARGS_ONLY" = 0 ] || exit 0

lp_load_env
lp_gen_config
# shellcheck source=infra/lib.sh
source "$LP_ROOT/infra/lib.sh"      # config.env + .state/state.env, log, die, STATE
cd "$LP_ROOT"
SC="$SCHEME"; S=$(tr a-z A-Z <<<"$SC")
KEYVAR="${S}_RELEASE_KEY_ARN"; KEY="${!KEYVAR:-}"
# the release key must exist before anything can be sealed: on a deployment from zero create it first (the rest of the
# deployment can follow after sealing, so the app finds its secret at its first start)
[ -n "$KEY" ] || die "the release key alias/$PREFIX-$SC-release does not exist yet (no $KEYVAR in .state/state.env): run lp/10-deploy.sh --only release-key first (from this directory), then seal, then lp/10-deploy.sh"
if [ "$SC" = a ]; then LIST="$APPS"; WHERE="APPS in lp.env (scheme A: add lp/apps/$APP, add it to APPS, run lp/10-deploy.sh)"
else LIST="${B_APPS:-}"; WHERE="the app list of the image (B_APPS; add it to APPS and run lp/10-deploy.sh)"; fi
case " $LIST " in *" $APP "*) ;; *) log "WARNING: app $APP is not in $WHERE; its secrets are sealed, but no app-$APP.service can read them yet" ;; esac
REC="$STATE/sealed-$SC.list"

TMPS=()
shred_tmp() {   # overwrite, then remove the temporary plaintext files
  local f
  for f in ${TMPS[@]+"${TMPS[@]}"}; do
    [ -f "$f" ] || continue
    shred -u "$f" 2>/dev/null || { dd if=/dev/zero of="$f" bs=1 count="$(wc -c < "$f")" conv=notrunc 2>/dev/null; rm -f "$f"; }
  done
  TMPS=()
}
trap shred_tmp EXIT
rec_app() { [ -f "$REC" ] && awk -v n="$1" '$1 == n {a = $2} END {print a}' "$REC" || true; }
rec_set() { touch "$REC"; awk -v n="$1" '$1 != n' "$REC" > "$REC.tmp"; echo "$1 $2" >> "$REC.tmp"; mv "$REC.tmp" "$REC"; }

N_SEAL=0; N_SKIP=0
for s in "${SECRETS[@]}"; do
  n="${s%%=*}"; sid="$PREFIX/$SC-$n"
  # does the secret exist? a not-found code (LP_NOTFOUND_RE: ResourceNotFoundException) = no; any other error stops
  rc=0; info=$(aws secretsmanager describe-secret --secret-id "$sid" \
                 --query '[Name, DeletedDate, Tags[?Key==`Project`].Value | [0]]' --output text 2>"$STATE/.seal.err") || rc=$?
  if [ "$rc" -ne 0 ]; then
    grep -qE "$LP_NOTFOUND_RE" "$STATE/.seal.err" || die "describe-secret $sid failed: $(tr '\n' ' ' < "$STATE/.seal.err" | cut -c1-300)"
    info=""
  fi
  if [ -n "$info" ]; then
    read -r _ del tg <<<"$info"
    [ "$del" = None ] || die "secret $sid is scheduled for deletion ($del): ask an administrator to restore it (aws secretsmanager restore-secret --secret-id $sid; ops has no permission for it) or wait until it is gone"
    [ "$tg" = "$PREFIX" ] || die "secret $sid exists but is tagged Project=${tg:-none}, not $PREFIX (not ours; refusing to touch it)"
    ra=$(rec_app "$n")
    if [ "$RESEAL" = 0 ]; then
      [ -z "$ra" ] || [ "$ra" = "$APP" ] || die "secret $sid was sealed by lp/biz/seal.sh for app $ra, not $APP: app $APP could not decrypt it. Use another name (e.g. $APP.$n) or --reseal (app $ra then loses it)"
      printf '%-7s secret %s: %s exists%s (--reseal overwrites it)\n' SKIP "$n" "$sid" "${ra:+ (sealed for app $ra)}"
      N_SKIP=$((N_SKIP + 1)); continue
    fi
  fi
  if [ "$s" != "$n" ]; then pt="${s#*=}"
  else
    [ -t 0 ] || die "secret $n: no terminal to ask for the value; use --secret $n=<file>"
    pt=$(umask 077; mktemp "$STATE/.pt.XXXXXX"); TMPS+=("$pt")
    IFS= read -rs -p "value of $n (not echoed): " v1; echo >&2   # (IFS=: leading / trailing whitespace is kept)
    IFS= read -rs -p "again: " v2; echo >&2
    [ "$v1" = "$v2" ] || { unset v1 v2; die "secret $n: the two values differ"; }
    [ -n "$v1" ] || die "secret $n: empty value"
    printf '%s' "$v1" > "$pt"; unset v1 v2
    sz=$(wc -c < "$pt" | tr -d ' ')   # bytes (KMS limit), not characters
    [ "$sz" -le 4096 ] || die "secret $n: $sz bytes, longer than 4096 bytes (use a file)"
  fi
  bash "$LP_ROOT/ci/seal-secret.sh" "$SC" "$n" "$APP" "$pt"
  shred_tmp
  rec_set "$n" "$APP"
  printf '%-7s secret %s: %s for app=%s under %s\n' SEALED "$n" "$sid" "$APP" "alias/$PREFIX-$SC-release"
  N_SEAL=$((N_SEAL + 1))
done
rm -f "$STATE/.seal.err"
echo "seal: $N_SEAL sealed, $N_SKIP skipped (app $APP, scheme $SC)"
