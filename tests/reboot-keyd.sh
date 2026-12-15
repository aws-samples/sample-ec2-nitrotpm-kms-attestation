#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # shell variables are used by sourced files, remote scripts and heredocs
# Boot-race check: reboot the LAB instance N times (default 3) and require after every boot that keyd
# released both secrets without any "internal" error.   usage: tests/reboot-keyd.sh <scheme a|b> [N]
# Per boot (polled <= 4 min until both apps have a demo line): new boot_id; keyd journal of this boot has 0
# "reason": "internal" lines; the FIRST demo line of each app is 200 with the expected sha256; a fresh request from
# inside each running app unit (cgroup join, as e2e case 3/13) is 200 with the expected sha256. Also logs the keyd
# ExecStartPre line and the boot ordering (network-online.target, ec2net primary interface, keyd start).
# Raw output tests/out/e2e-<s>-reboots-<ts>.txt (+ .results); does NOT touch tests/out/e2e-<s>-summary.md.
# Plaintext never leaves the instance (sha256 + length only).
source "$(dirname "$0")/lib-e2e.sh"
SCHEME=${1:-}; N=${2:-3}
case "$SCHEME" in a|b) ;; *) die "usage: $0 <scheme a|b> [N]" ;; esac
E2E_TS=${E2E_TS:-reboots-$(date -u +%Y%m%dT%H%M%SZ)}
e2e_init "$SCHEME"
[[ "$LAB_IID" == i-* ]] || die "${S}_LAB_IID not in state"
SHA_wallet=$(sha_local "$STATE/$SCHEME-wallet.txt"); SHA_web=$(sha_local "$STATE/$SCHEME-web.txt")

check_boot() {
  ssm_sh "$LAB_IID" 120 <<'EOF'
echo "BOOT $(cat /proc/sys/kernel/random/boot_id)"; uptime
echo "--- boot ordering"
journalctl -b -o short-precise --no-pager | grep -aE 'Reached target network-online.target|Got IMDSv2 token for interface [a-z]|Starting keyd.service|Started keyd.service|keyd: (IMDS|no IMDS)|"event": "start"' | head -8
for a in wallet web; do
  echo "FIRSTDEMO $a $(journalctl -b -u app-$a -o cat --no-pager | grep '"event": "demo"' | head -1)"
  echo "NDEMO $a $(journalctl -b -u app-$a -o cat --no-pager | grep -c '"event": "demo"')"
done
echo "KEYD-INTERNAL $(journalctl -b -u keyd -o cat --no-pager | grep -c '"reason": "internal"')"
echo "KEYD-ALLOW $(journalctl -b -u keyd -o cat --no-pager | grep -c '"result": "allow"')"
echo "KEYD-RESTARTS $(systemctl show keyd -p NRestarts --value)"
for a in wallet web; do echo "PROBE $a $(req_cgroup app-$a.service $a 2>/dev/null)"; done
EOF
}

FAILS=0
for i in $(seq 1 "$N"); do
  echo; echo "==== REBOOT $i/$N start $(date -u +%FT%TZ)"; p "reboot $i/$N ..."
  t0=$(date +%s); ok=1; out=
  bid=$(reboot_wait "$LAB_IID") || ok=0
  for j in $(seq 1 16); do
    out=$(check_boot)
    [ "$(grep '^NDEMO wallet' <<<"$out" | awk '{print $3}')" -gt 0 ] 2>/dev/null \
      && [ "$(grep '^NDEMO web' <<<"$out" | awk '{print $3}')" -gt 0 ] 2>/dev/null && break
    echo "$out"; echo "demo lines not there yet; retry in 15s"; sleep 15
  done
  echo "$out"
  grep -qx "BOOT $bid" <<<"$out" || ok=0
  grep -qx 'KEYD-INTERNAL 0' <<<"$out" || ok=0
  for a in wallet web; do
    want="SHA_$a"; line=$(grep "^FIRSTDEMO $a " <<<"$out" | sed "s/^FIRSTDEMO $a //")
    [ "$(jq -r .status <<<"$line" 2>/dev/null)" = 200 ] && [ "$(jq -r .sha256 <<<"$line")" = "${!want}" ] || ok=0
    grep -qx "PROBE $a HTTP 200 sha256=${!want} len=[0-9]*" <<<"$out" || ok=0
  done
  r=PASS; [ $ok = 1 ] || { r=FAIL; FAILS=$((FAILS + 1)); }
  D="boot_id $bid; keyd internal errors $(grep '^KEYD-INTERNAL' <<<"$out" | cut -d' ' -f2), allow $(grep '^KEYD-ALLOW' <<<"$out" | cut -d' ' -f2), NRestarts $(grep '^KEYD-RESTARTS' <<<"$out" | cut -d' ' -f2); first demo wallet/web $(grep '^FIRSTDEMO' <<<"$out" | grep -oE '"status": [0-9]+' | cut -d' ' -f2 | tr '\n' '/' | sed 's#/$##'); probe wallet/web $(grep '^PROBE' <<<"$out" | awk '{print $4}' | tr '\n' '/' | sed 's#/$##') sha ok: $([ $ok = 1 ] && echo yes || echo no)"
  echo "REBOOT $i $r $D ($(( $(date +%s) - t0 ))s)" | tee /dev/fd/3
  printf '%s\t%s\t%s\t%s\t%ss\n' "R$i" lab "$r" "$D" "$(( $(date +%s) - t0 ))" >> "$RES"
done
p "run $E2E_TS: $FAILS failed of $N reboots"
[ "$FAILS" = 0 ]
