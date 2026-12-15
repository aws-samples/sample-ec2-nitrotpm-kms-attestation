#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# tests/lp-ship-selftest.sh - offline test of infra/ssm-ship.sh (no AWS). A stub aws plays the instance: every
# AWS-RunShellScript command is run LOCALLY (the /root/.lp-ship part directory is moved into the temp dir), so the parts,
# the "already there?" probe and the assemble script are the real ones; knobs drop or corrupt parts. sleep is a no-op.
#   bash tests/lp-ship-selftest.sh            prints PASS/FAIL per case; exit 1 on any failure
set -u
SRC="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; if [ -n "${KEEP:-}" ]; then echo "temp dir kept: $T"; else trap 'rm -rf "$T"' EXIT; fi
BIN="$T/bin"; FX="$T/fx"; mkdir -p "$BIN" "$FX"
SHIP="$SRC/infra/ssm-ship.sh"
fails=0; n=0
pass() { n=$((n + 1)); echo "PASS: $1"; }
fail() { n=$((n + 1)); echo "FAIL: $1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1"; echo "  expected: $3"; echo "  got:      $2"; fi; }
sha_of() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

printf '#!/bin/sh\nexit 0\n' > "$BIN/sleep"
command -v sha256sum >/dev/null || printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' > "$BIN/sha256sum"
# stub aws: send-command runs the command here (or drops / corrupts a part: $FX/drop-once, $FX/drop-always, $FX/corrupt
# hold part numbers, one per line); get-command-invocation answers from the recorded status / stdout.
cat > "$BIN/aws" <<'EOS'
#!/usr/bin/env bash
set -u
op="$1 $2"; shift 2
q=""; params=""; comment=""; cid=""
while [ $# -gt 0 ]; do
  case "$1" in
    --parameters) params="${2#file://}"; shift 2 ;;
    --comment) comment="$2"; shift 2 ;;
    --command-id) cid="$2"; shift 2 ;;
    --query) q="$2"; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "$FX/cmd"
case "$op" in
  "ssm send-command")
    cmd=$(jq -r '.commands[0]' "$params" | sed "s#/root/\.lp-ship#$FX/root/.lp-ship#g") || exit 255   # (sed: bash ${//} is slow on 48 KB)
    id=$(mktemp "$FX/cmd/c.XXXXXX"); id=${id##*/}
    case "$comment" in
      "ssm-ship part "*)
        i=${comment#ssm-ship part }
        echo "$i" >> "$FX/parts.log"
        if grep -qx "$i" "$FX/drop-always" 2>/dev/null; then :
        elif grep -qx "$i" "$FX/drop-once" 2>/dev/null && ! grep -qx "$i" "$FX/dropped" 2>/dev/null; then echo "$i" >> "$FX/dropped"
        else
          if grep -qx "$i" "$FX/corrupt" 2>/dev/null; then cmd=$(sed -E 's/echo ([A-Za-z0-9+\/=]{4})/echo AAAA/' <<<"$cmd"); fi
          sh -c "$cmd" >/dev/null 2>&1
        fi
        echo Success > "$FX/cmd/$id.st" ;;
      *)
        b64=$(sed -E 's/^echo ([A-Za-z0-9+\/=]+) \| base64 -d.*/\1/' <<<"$cmd")
        n=$(ls "$FX/scripts" 2>/dev/null | wc -l | tr -d ' '); mkdir -p "$FX/scripts"
        script=$(printf '%s' "$b64" | base64 -d | sed "s#/root/\.lp-ship#$FX/root/.lp-ship#g")
        printf '%s\n' "$script" > "$FX/scripts/$(printf '%03d' "$n")"
        if bash -c "$script" > "$FX/cmd/$id.out" 2>/dev/null; then echo Success > "$FX/cmd/$id.st"; else echo Failed > "$FX/cmd/$id.st"; fi ;;
    esac
    echo "$id" ;;
  "ssm get-command-invocation")
    case "$q" in
      Status) cat "$FX/cmd/$cid.st" ;;
      StandardOutputContent) cat "$FX/cmd/$cid.out" 2>/dev/null ;;
    esac ;;
  *) echo "stub aws: unexpected call $op" >&2; exit 255 ;;
esac
EOS
chmod +x "$BIN"/*
export PATH="$BIN:$PATH" FX

reset() { rm -rf "$FX"; mkdir -p "$FX"; rm -rf "$T/remote"; mkdir -p "$T/remote"; }
ship() { bash "$SHIP" i-0123456789abcdef0 "$1" "$2" > "$T/out" 2>&1; echo $? > "$T/rc"; }
rc() { cat "$T/rc"; }
nparts_sent() { [ -f "$FX/parts.log" ] && sort -n "$FX/parts.log" | uniq | wc -l | tr -d ' ' || echo 0; }
nsends() { [ -f "$FX/parts.log" ] && wc -l < "$FX/parts.log" | tr -d ' ' || echo 0; }
asm_script() { grep -l '^D=' "$FX"/scripts/* 2>/dev/null | tail -1; }

# a 3 MB incompressible file: base64 4 194 304 characters -> ceil(/48000) = 88 parts
head -c 3145728 /dev/urandom > "$T/big.bin"
SHA=$(sha_of "$T/big.bin"); NB64=$(base64 < "$T/big.bin" | tr -d '\n' | wc -c | tr -d ' ')
NP=$(( (NB64 + 47999) / 48000 ))
DST="$T/remote/w/desc-1.tgz"

# ---- 1. multi-MB file: parts, all sent, assemble command, file on the "instance"
reset; ship "$T/big.bin" "$DST"
check "3 MB file: rc 0, $NP parts announced" "$(rc) $(grep -c "in $NP part(s), 6 in flight" "$T/out")" "0 1"
check "3 MB file: every part sent exactly once ($NP)" "$(nparts_sent) $(nsends)" "$NP $NP"
a=$(asm_script)
check "assemble command: part count NP=$NP and the local sha256" \
  "$(grep -c "^D=.*; NP=$NP; " "$a") $(grep -c "= $SHA ]" "$a")" "1 1"
check "3 MB file: remote file == local (sha256), part dir removed, 'sha256 ok' line" \
  "$(sha_of "$DST") $(ls "$FX/root/.lp-ship" 2>/dev/null | wc -l | tr -d ' ') $(grep -c 'assembled on .*sha256 ok' "$T/out")" "$SHA 0 1"

# ---- 2. rerun: the remote reports the same sha256 -> skip, no part sent
rm -f "$FX/parts.log"; ship "$T/big.bin" "$DST"
check "rerun with the file already there: rc 0, skipped, 0 parts sent" \
  "$(rc) $(grep -c 'already on i-0123456789abcdef0' "$T/out") $(nparts_sent)" "0 1 0"
# the remote file differs -> sent again
echo other > "$DST"; rm -f "$FX/parts.log"; ship "$T/big.bin" "$DST"
check "remote file with another sha256: sent again, rc 0, file replaced" "$(rc) $(nparts_sent) $(sha_of "$DST")" "0 $NP $SHA"

# ---- 3. a part lost once -> MISSING -> resent once -> success
reset; printf '3\n41\n' > "$FX/drop-once"; ship "$T/big.bin" "$DST"
check "2 parts lost once: 'resending 2 missing part(s)', rc 0, file ok" \
  "$(rc) $(grep -c 'resending 2 missing part(s)' "$T/out") $(sha_of "$DST")" "0 1 $SHA"
check "2 parts lost once: only those 2 sent twice ($((NP + 2)) sends)" \
  "$(nsends) $(sort -n "$FX/parts.log" | uniq -d | tr '\n' ' ')" "$((NP + 2)) 3 41 "

# ---- 4. a part lost twice -> exit 1 with the part numbers, nothing at the destination
reset; printf '7\n60\n' > "$FX/drop-always"; ship "$T/big.bin" "$DST"
check "2 parts always lost: rc 1, 'assemble failed ... MISSING 7 60', no file" \
  "$(rc) $(grep -c 'assemble failed on i-0123456789abcdef0: MISSING 7 60' "$T/out") $([ -e "$DST" ] && echo file || echo nofile)" "1 1 nofile"

# ---- 5. a corrupted part -> SHA_MISMATCH -> exit 1, no file, no .tmp left
reset; echo 5 > "$FX/corrupt"; ship "$T/big.bin" "$DST"
check "corrupted part: rc 1, SHA_MISMATCH, no file and no .tmp" \
  "$(rc) $(grep -c 'assemble failed on .*SHA_MISMATCH' "$T/out") $(ls "$T/remote/w" 2>/dev/null | wc -l | tr -d ' ')" "1 1 0"

# ---- 6. bad remote paths refused before any AWS call
for d in "relative/x.tgz" "/tmp/a b.tgz" "/tmp/x;rm -rf .tgz" "/tmp/\$(id).tgz" "/tmp/x'y.tgz"; do
  reset; ship "$T/big.bin" "$d"
  check "bad remote path '$d' refused, no AWS call" "$(rc) $(grep -c 'bad remote path' "$T/out") $(ls "$FX/cmd" 2>/dev/null | wc -l | tr -d ' ')" "1 1 0"
done
reset; ship "$T/nonexistent" "$DST"
check "missing local file refused" "$(rc) $(grep -c 'no such file' "$T/out")" "1 1"

# ---- 7. small file (one part) and an empty-tail case (size a multiple of the chunk)
reset; printf 'hello\n' > "$T/small.txt"; ship "$T/small.txt" "$T/remote/s/small.txt"
check "small file: 1 part, rc 0, content equal" "$(rc) $(nparts_sent) $(cat "$T/remote/s/small.txt")" "0 1 hello"
reset; head -c 72000 /dev/urandom > "$T/exact.bin"; ship "$T/exact.bin" "$T/remote/e.bin"   # base64 96000 = 2 x 48000
check "base64 exactly 2 chunks: 2 parts, rc 0, sha256 equal" "$(rc) $(nparts_sent) $(sha_of "$T/remote/e.bin")" "0 2 $(sha_of "$T/exact.bin")"

echo "cases: $n, failures: $fails"
[ "$fails" = 0 ]
