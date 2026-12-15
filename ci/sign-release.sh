#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# usage: ci/sign-release.sh <app> <version> <app-dir> <exec-rel> [--key <cosign key ref>] [--no-upload <out-dir>]
# Packs <app-dir> into <app>-<version>.tar.gz, writes a manifest {app,created,exec,sha256,version} (keys sorted),
# signs it with cosign sign-blob (default key awskms:///$SIGN_KEY_ARN, --tlog-upload=false) and uploads tarball,
# .sig and manifest (in this order: an existing manifest means the upload of that version is complete) to
# s3://$B_BUCKET/releases/<app>/, then current.json LAST (it is what the launcher follows).
#   --key <ref>        other cosign key (e.g. a local cosign.key for the wrong-key test; COSIGN_PASSWORD from env)
#   --no-upload <dir>  write the same object layout under <dir>/releases/<app>/ instead of S3 (no AWS calls)
#   --sha-only         only pack the tarball (in a temp dir) and print its sha256: no signature, no upload, no AWS call
# The tarball is reproducible: same files (names, content, modes, symlinks) -> same sha256, whatever the file times,
# owners or the machine's tar (python3 tarfile, GNU format, sorted names, mtime/uid/gid 0, gzip header without time).
# lp/biz/release.sh relies on it: a version is immutable, re-running the same release is recognised by its sha256.
source "$(dirname "$0")/../infra/lib.sh"
[ $# -ge 4 ] || die "usage: $0 <app> <version> <app-dir> <exec-rel> [--key <ref>] [--no-upload <dir>] [--sha-only]"
APP="$1"; VERSION="$2"; APPDIR="$3"; EXEC="$4"; shift 4
KEY=""; OUT=""; SHA_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --key) [ $# -ge 2 ] || die "--key needs a value"; KEY="$2"; shift 2 ;;
    --no-upload) [ $# -ge 2 ] || die "--no-upload needs a directory"; OUT="$2"; shift 2 ;;
    --sha-only) SHA_ONLY=1; shift ;;
    *) die "unknown argument: $1" ;;
  esac
done
[[ "$APP" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "bad app name: $APP"
[[ "$VERSION" =~ ^[0-9A-Za-z.+-]{1,64}$ && "$VERSION" != "." && "$VERSION" != ".." ]] || die "bad version: $VERSION"
case "/$EXEC/" in */../*|*/./*|*//*) die "bad exec path: $EXEC" ;; esac
[[ "$EXEC" != /* && -n "$EXEC" ]] || die "exec must be relative: $EXEC"
APPDIR="$(cd "$APPDIR" && pwd)" || die "no app dir"
[ -f "$APPDIR/$EXEC" ] && [ -x "$APPDIR/$EXEC" ] || die "$APPDIR/$EXEC is not an executable file"
if [ "$SHA_ONLY" = 0 ]; then
  [ -n "$KEY" ] || KEY="awskms:///${SIGN_KEY_ARN:?SIGN_KEY_ARN not set (run infra/50-kms.sh sign)}"
  [ -n "$OUT" ] || [ -n "${B_BUCKET:-}" ] || die "B_BUCKET not set (run infra/55-s3.sh)"
fi

PFX="releases/$APP"; BASE="$APP-$VERSION"
if [ "$SHA_ONLY" = 1 ]; then DIR=$(mktemp -d); trap 'rm -rf "$DIR"' EXIT
elif [ -n "$OUT" ]; then mkdir -p "$OUT"; DIR="$(cd "$OUT" && pwd)/$PFX"; else DIR="$STATE/$PFX"; fi
mkdir -p "$DIR"
TGZ="$DIR/$BASE.tar.gz"; MAN="$DIR/$BASE.manifest.json"; SIG="$MAN.sig"

# reproducible tarball (see header): members "." and "./<path>" in C-locale order, regular files / dirs / symlinks /
# hard links as they are (the launcher refuses anything else), modes kept, times and owners zeroed
python3 - "$APPDIR" "$TGZ" <<'PY'
import gzip, os, sys, tarfile
src, out = sys.argv[1], sys.argv[2]
rels = ["."]
def walk_error(e):   # an unreadable directory must fail the packing, not silently drop its files
    raise e
for top, dirs, files in os.walk(src, onerror=walk_error):
    for n in dirs + files:
        rels.append("./" + os.path.relpath(os.path.join(top, n), src))
rels.sort(key=lambda r: r.encode())
def norm(ti):
    ti.mtime = 0; ti.uid = ti.gid = 0; ti.uname = ti.gname = "root"
    return ti
with open(out, "wb") as f, gzip.GzipFile(filename="", mode="wb", fileobj=f, mtime=0) as gz, \
        tarfile.open(fileobj=gz, mode="w", format=tarfile.GNU_FORMAT) as tf:
    for r in rels:
        tf.add(os.path.join(src, r), arcname=r, recursive=False, filter=norm)
PY
if command -v sha256sum >/dev/null 2>&1; then SHA=$(sha256sum "$TGZ" | cut -d' ' -f1); else SHA=$(shasum -a 256 "$TGZ" | cut -d' ' -f1); fi
if [ "$SHA_ONLY" = 1 ]; then echo "$SHA"; exit 0; fi
CREATED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python3 -c 'import json,sys; a=sys.argv; json.dump({"app":a[1],"version":a[2],"sha256":a[3],"exec":a[4],"created":a[5]}, open(a[6],"w"), sort_keys=True)' \
  "$APP" "$VERSION" "$SHA" "$EXEC" "$CREATED" "$MAN"
rm -f "$SIG"
"$COSIGN" sign-blob --key "$KEY" --tlog-upload=false --output-signature "$SIG" "$MAN" --yes >/dev/null
[ -s "$SIG" ] || die "cosign produced no signature"
CUR="$DIR/current.json"
printf '{"manifest":"%s"}\n' "$PFX/$BASE.manifest.json" > "$CUR"

if [ -n "$OUT" ]; then
  log "release $APP $VERSION sha256=$SHA written to $DIR (not uploaded)"
else
  for f in "$TGZ" "$SIG" "$MAN"; do aws s3 cp --only-show-errors "$f" "s3://$B_BUCKET/$PFX/"; done
  aws s3 cp --only-show-errors --content-type application/json "$CUR" "s3://$B_BUCKET/$PFX/current.json"
  log "release $APP $VERSION sha256=$SHA uploaded to s3://$B_BUCKET/$PFX/ (current.json updated last)"
fi
echo "$SHA"
