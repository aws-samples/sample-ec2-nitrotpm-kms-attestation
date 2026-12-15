#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034  # shell variables are used by sourced files, remote scripts and heredocs
# End-to-end tests against the running ASGs.   usage: tests/e2e.sh <scheme a|b> [case...]
#   default cases: a: 1 2 3 4 5 6 10 11 13 P   b: 1 2 3 4 5 6 8a 8b 8c 9B L 10 11 13 P   (P = PROD console evidence)
#   E2E_TS=<run id> appends to an earlier run (raw tests/out/e2e-<s>-<ts>.txt, results .results, summary
#   tests/out/e2e-<s>-summary.md regenerated over all cases of the run).
# In-instance steps run on the LAB instance (<S>_LAB_IID) through SSM; PROD (<S>_PROD_IID) is only checked through
# the serial console (get-console-output --latest). Output: one "CASE <id> PASS|FAIL <detail>" line per case;
# exit 1 if any case failed. Plaintext never leaves the instance (sha256 + length only, compared with .state/<s>-<name>.txt).
# Side effects, all undone: case 6 extends PCR4 (cleared by its reboot), case 10 writes a marker on the ephemeral data
# disk (gone after its reboot); cases 6 and 10 reboot the LAB instance.
# Scheme b cases 8a/8b/8c/9B change releases/wallet/current.json in S3 and re-run $PREFIX-launcher on LAB; each one
# restores current.json to wallet 1.0.0, re-runs the launcher and requires both apps active + demo 200 again.
source "$(dirname "$0")/lib-e2e.sh"
SCHEME=${1:-}; shift || true
case "$SCHEME" in a|b) ;; *) die "usage: $0 <scheme a|b> [case...]" ;; esac
CASES=("$@")
if [ ${#CASES[@]} -eq 0 ]; then
  if [ "$SCHEME" = a ]; then CASES=(1 2 3 4 5 6 10 11 13 P); else CASES=(1 2 3 4 5 6 8a 8b 8c 9B L 10 11 13 P); fi
fi
APPS=(wallet web)
e2e_init "$SCHEME"
die() { log "FAIL: $*"; echo "FAIL: $*" >&3; exit 1; }
for a in "${APPS[@]}"; do [ -f "$STATE/$SCHEME-$a.txt" ] || die "no local plaintext $STATE/$SCHEME-$a.txt"; done
SHA_wallet=$(sha_local "$STATE/$SCHEME-wallet.txt"); SHA_web=$(sha_local "$STATE/$SCHEME-web.txt")
echo "local sha256: wallet $SHA_wallet web $SHA_web"
Z96=$(printf '0%.0s' $(seq 1 96))

# ---------------------------------------------------------------- LAB / PROD demo lines (case 1, re-used by case 6)
# lab_demo_ok: every app unit active and its last demo line of this boot is 200 with the expected sha256 (poll <= 4 min)
lab_demo_ok() {
  local out ok a line i
  for i in $(seq 1 16); do
    out=$(ssm_sh "$LAB_IID" 90 <<'EOF'
for a in wallet web; do
  echo "STATE $a $(systemctl show app-$a -p ActiveState --value)"
  echo "DEMO $a $(journalctl -b -u app-$a -o cat --no-pager | grep '"event": "demo"' | tail -1)"
done
EOF
)
    echo "$out"; ok=1
    for a in "${APPS[@]}"; do
      local want="SHA_$a"
      grep -qx "STATE $a active" <<<"$out" || ok=0
      line=$(grep "^DEMO $a " <<<"$out" | sed "s/^DEMO $a //")
      [ "$(jq -r '.status' <<<"$line" 2>/dev/null)" = 200 ] && [ "$(jq -r '.sha256' <<<"$line")" = "${!want}" ] || ok=0
    done
    [ $ok = 1 ] && return 0
    echo "lab demo not (yet) 200 with the expected sha256; retry in 15s"; sleep 15
  done
  return 1
}

prod_demo_ok() {
  local con ok a line want i
  for i in $(seq 1 40); do
    con=$(console_out "$PROD_IID"); ok=1
    for a in "${APPS[@]}"; do
      want="SHA_$a"
      line=$(grep -a '"event": "demo"' <<<"$con" | grep -a "\"secret\": \"$a\"" | tail -1 | sed 's/^.*\]: //')
      echo "PROD console demo $a: $line"
      [ "$(jq -r '.status' <<<"$line" 2>/dev/null)" = 200 ] && [ "$(jq -r '.sha256' <<<"$line")" = "${!want}" ] || ok=0
    done
    [ $ok = 1 ] && return 0
    echo "prod console: demo lines not (yet) 200 with the expected sha256; retry in 15s"; sleep 15
  done
  return 1
}

case_1() {
  local l=FAIL pr=FAIL
  lab_demo_ok && l=ok
  prod_demo_ok && pr=ok
  DETAIL="LAB app-wallet/app-web active + journal 200 sha256 match: $l; PROD console demo 200 sha256 match: $pr (wallet ${SHA_wallet:0:12}..., web ${SHA_web:0:12}...)"
  [ $l = ok ] && [ $pr = ok ]
}

case_2() {
  local out n cfg
  out=$(ssm_sh "$LAB_IID" 90 <<'EOF'
echo "UNIT $(req_unit test-other-$$ wallet)"
echo "APPUNIT $(req_unit app-other-$$ wallet)"
echo "SHELL $(req_here wallet)"
f=$(mktemp -p /dev/shm)
echo "caller uid: $(runuser -u nobody -- id -u)" >&2
runuser -u nobody -- curl -s -m 60 -w '\n%{http_code}' --unix-socket $SOCK http://localhost/v1/secrets/wallet > "$f"
echo "NOBODY $(_show "$f")"
EOF
)
  echo "$out"
  n=$(grep -cE '^(UNIT|APPUNIT|SHELL|NOBODY) HTTP 403 .*"reason": "unknown-caller"' <<<"$out")
  # the unregistered app-* unit must be refused by the resolver (unit recognised, but not in the static config (a) /
  # not in the launcher's registry (b))
  local why="is not configured"; [ "$SCHEME" = b ] && why="is not a deployed release"
  cfg=0; grep -qE "^APPUNIT HTTP 403 .*\"reason\": \"unknown-caller\", \"detail\": \"unit app-other-[0-9]+\\.service $why\"" <<<"$out" && cfg=1
  rs() { grep "^$1 " <<<"$out" | grep -oE 'HTTP [0-9]+|"reason": "[a-z-]+"' | sed 's/"reason": //' | tr -d '"' | tr '\n' ' '; }
  DETAIL="transient unit test-other-N.service: $(rs UNIT); unregistered transient unit app-other-N.service: $(rs APPUNIT)(resolver '$why': $([ $cfg = 1 ] && echo yes || echo no)); SSM shell (amazon-ssm-agent.service cgroup): $(rs SHELL); runuser -u nobody: $(rs NOBODY)"
  [ "$n" = 4 ] && [ $cfg = 1 ]
}

case_3() {
  local out code=0 kms=0 ctl=0 klog=1 cd
  out=$(ssm_sh "$LAB_IID" 120 <<'EOF'
T=$(date +%s); sleep 1
echo "CODE-DENY $(req_cgroup app-web.service wallet)"
echo "CODE-CONTROL $(req_cgroup app-web.service web)"
sleep 1
journalctl -u keyd --since "@$T" -o cat --no-pager | grep '"secret"' | sed 's/^/KEYD /'
d=$(mktemp -d -p /dev/shm)
aws secretsmanager get-secret-value --secret-id "$PREFIX/$SCHEME-wallet" --query SecretBinary --output text | base64 -d > $d/ct
echo "ciphertext bytes $(wc -c < $d/ct)"
openssl genrsa -out $d/k.pem 2048 2>/dev/null && openssl rsa -in $d/k.pem -pubout -outform DER -out $d/k.der 2>/dev/null
flock /run/keyd/tpm.lock sh -c "sh /opt/keyd/tpm-scrub.sh >/dev/null 2>&1; nitro-tpm-attest --public-key $d/k.der" > $d/doc
echo "attestation doc bytes $(wc -c < $d/doc)"
printf '{"KeyEncryptionAlgorithm":"RSAES_OAEP_SHA_256","AttestationDocument":"%s"}' "$(base64 -w0 $d/doc)" > $d/rcp.json
aws kms decrypt --ciphertext-blob fileb://$d/ct --encryption-context app=web --recipient file://$d/rcp.json \
  --query KeyId --output text > /dev/null 2> $d/err
echo "KMS-DENY rc=$? $(tr '\n' ' ' < $d/err)"
# control: same ciphertext, same attestation, correct context -> released (sha256 only)
aws kms decrypt --ciphertext-blob fileb://$d/ct --encryption-context app=wallet --recipient file://$d/rcp.json \
  --query CiphertextForRecipient --output text 2> $d/err | base64 -d > $d/cfr
s=$(openssl cms -decrypt -inform DER -in $d/cfr -inkey $d/k.pem 2>/dev/null | sha256sum | cut -d' ' -f1)
echo "KMS-CONTROL cfr_bytes=$(wc -c < $d/cfr) sha256=$s $(tr '\n' ' ' < $d/err)"
rm -rf $d
EOF
)
  echo "$out"
  if [ "$SCHEME" = a ]; then
    # scheme a: keyd's static config maps secret wallet to app wallet -> refused in keyd before any KMS call
    grep -qE '^CODE-DENY HTTP 403 .*"reason": "not-allowed"' <<<"$out" && code=1
  else
    # scheme b: no per-secret app; keyd sends the caller's registered app (web) as encryption context -> KMS refuses
    grep -qxF 'CODE-DENY HTTP 403 {"reason": "kms-denied", "detail": "InvalidCiphertextException"}' <<<"$out" && code=1
    # keyd's own log: exactly one deny (unit app-web.service, app web, secret wallet, kms-denied/InvalidCiphertext)
    # and exactly one allow (secret web) in this window
    cd=$(grep '^KEYD ' <<<"$out" | sed 's/^KEYD //' | jq -c 'select(.unit == "app-web.service" and .app == "web")' 2>/dev/null)
    [ "$(jq -c 'select(.secret == "wallet" and .result == "deny" and .reason == "kms-denied" and .detail == "InvalidCiphertextException")' <<<"$cd" | wc -l | tr -d ' ')" = 1 ] || klog=0
    [ "$(jq -c 'select(.secret == "web" and .result == "allow")' <<<"$cd" | wc -l | tr -d ' ')" = 1 ] || klog=0
    [ "$(grep -c '^KEYD ' <<<"$out")" = 2 ] || klog=0
  fi
  grep -qx "CODE-CONTROL HTTP 200 sha256=$SHA_web len=[0-9]*" <<<"$out" || code=0
  grep -qE '^KMS-DENY rc=[1-9].*InvalidCiphertextException' <<<"$out" && kms=1
  grep -q "^KMS-CONTROL cfr_bytes=[1-9][0-9]* sha256=$SHA_wallet" <<<"$out" && ctl=1
  DETAIL="code layer (caller in app-web.service cgroup) wallet: $(grep '^CODE-DENY' <<<"$out" | grep -oE 'HTTP [0-9]+ \{"reason": "[a-z-]+"(, "detail": "[A-Za-z]+")?' | sed 's/{"reason": //; s/"detail": //'), web control 200 sha ok=$code"
  [ "$SCHEME" = b ] && DETAIL="$DETAIL; refusing layer: KMS via keyd (keyd log unit app-web.service app web secret wallet deny kms-denied InvalidCiphertextException x1, web allow x1: $([ $klog = 1 ] && echo ok || echo FAIL))"
  DETAIL="$DETAIL; KMS layer direct, app=web+Recipient: $(grep -oE 'InvalidCiphertextException|AccessDeniedException' <<<"$(grep '^KMS-DENY' <<<"$out")" | head -1), app=wallet control released sha ok=$ctl"
  [ $code = 1 ] && [ $kms = 1 ] && [ $ctl = 1 ] && [ $klog = 1 ]
}

case_4() {
  local out
  out=$(ssm_sh "$LAB_IID" 90 <<'EOF'
echo "CALLER $(aws sts get-caller-identity --query Arn --output text)"
d=$(mktemp -d -p /dev/shm)
aws secretsmanager get-secret-value --secret-id "$PREFIX/$SCHEME-wallet" --query SecretBinary --output text | base64 -d > $d/ct
aws kms decrypt --ciphertext-blob fileb://$d/ct --encryption-context app=wallet --query KeyId --output text >/dev/null 2>$d/err
echo "DECRYPT rc=$? $(tr '\n' ' ' < $d/err)"
rm -rf $d
EOF
)
  echo "$out"
  DETAIL="instance role $(grep '^CALLER' <<<"$out" | sed 's/.*assumed-role\///; s/\/.*//'), Decrypt app=wallet without Recipient: $(grep '^DECRYPT' <<<"$out" | grep -oE 'rc=[0-9]+|[A-Za-z]+Exception|explicit deny in a resource-based policy' | tr '\n' ' ')"
  # an explicit Deny of the key policy, not merely a missing Allow ("no identity-based policy allows ...")
  grep -qE '^DECRYPT rc=[1-9].*AccessDeniedException.*not authorized to perform: kms:Decrypt on resource: .* with an explicit deny in a resource-based policy' <<<"$out"
}

case_5() {
  local out
  out=$(ssm_sh "$LAB_IID" 90 <<'EOF'
d=$(mktemp -d -p /dev/shm)
aws secretsmanager get-secret-value --secret-id "$PREFIX/$SCHEME-wallet" --query SecretBinary --output text | base64 -d > $d/ct
aws kms re-encrypt --ciphertext-blob fileb://$d/ct --source-encryption-context app=wallet --destination-key-id "$KEY_ARN" \
  --destination-encryption-context app=wallet --query KeyId --output text >/dev/null 2>$d/err
echo "REENCRYPT rc=$? $(tr '\n' ' ' < $d/err)"
rm -rf $d
EOF
)
  echo "$out"
  DETAIL="ReEncrypt app=wallet -> same key: $(grep '^REENCRYPT' <<<"$out" | grep -oE 'rc=[0-9]+|[A-Za-z]+Exception|explicit deny in a resource-based policy' | tr '\n' ' ')"
  # an explicit Deny of the key policy (kms:ReEncryptFrom), not merely a missing Allow
  grep -qE '^REENCRYPT rc=[1-9].*AccessDeniedException.*not authorized to perform: kms:ReEncrypt[A-Za-z]* on resource: .* with an explicit deny in a resource-based policy' <<<"$out"
}

case_6() {
  local out deny=0 ext=0 bid ev pcr4 c1=FAIL b a
  out=$(ssm_sh "$LAB_IID" 150 <<'EOF'
echo "PCR4-BEFORE $(tpm2_pcrread sha384:4 | awk '/4 :/{print $3}')"
tpm2_pcrextend 4:sha384=$(printf '1%.0s' $(seq 1 96)); echo "extend rc=$?"
echo "PCR4-AFTER $(tpm2_pcrread sha384:4 | awk '/4 :/{print $3}')"
T=$(date +%s); sleep 1
systemctl restart app-wallet
for i in $(seq 1 30); do
  l=$(journalctl -u app-wallet --since "@$T" -o cat --no-pager | grep '"event": "demo"' | head -1); [ -n "$l" ] && break; sleep 2
done
echo "DEMO $l"
echo "KEYD $(journalctl -u keyd --since "@$T" -o cat --no-pager | grep '"secret": "wallet"' | head -1)"
EOF
)
  echo "$out"
  grep -qE '^DEMO .*"status": 403.*"reason": "kms-denied", "detail": "AccessDeniedException"' <<<"$out" \
    && grep -qE '^KEYD .*"result": "deny", "reason": "kms-denied", "detail": "AccessDeniedException"' <<<"$out" && deny=1
  b=$(grep '^PCR4-BEFORE' <<<"$out" | cut -d' ' -f2); a=$(grep '^PCR4-AFTER' <<<"$out" | cut -d' ' -f2)
  [[ "$b" =~ ^0x[0-9A-Fa-f]{96}$ ]] && [[ "$a" =~ ^0x[0-9A-Fa-f]{96}$ ]] && [ "$a" != "$b" ] && grep -qx 'extend rc=0' <<<"$out" && ext=1
  bid=$(reboot_wait "$LAB_IID")
  if [ -n "$bid" ]; then
    for i in $(seq 1 30); do ev=$(console_boot "$LAB_IID" "$bid"); grep -q "$EVID end" <<<"$ev" && break; sleep 10; done
    echo "console evidence (boot $bid):"; grep -a -A6 'tpm2_pcrread' <<<"$ev"
    pcr4=$(evidence_pcr4 <<<"$ev")
    lab_demo_ok && c1=ok
  fi
  DETAIL="after extend: $(grep '^PCR4-AFTER' <<<"$out" | cut -c12-25)... (!= before ${b:2:12}...: $([ $ext = 1 ] && echo yes || echo no)), app-wallet $(grep '^DEMO' <<<"$out" | grep -oE '"status": [0-9]+|"reason": "[a-z-]+"' | tr '\n' ' ')(keyd: $(grep '^KEYD' <<<"$out" | grep -oE '"detail": "[A-Za-z]+"' | cut -d'"' -f4)); reboot -> console PCR4 == ${S}_LAB_PCR4: $([ "$pcr4" = "$LAB_PCR4" ] && echo yes || echo "no ($pcr4)"); case 1 LAB again: $c1"
  [ $deny = 1 ] && [ $ext = 1 ] && [ "$pcr4" = "$LAB_PCR4" ] && [ $c1 = ok ]
}

case_10() {
  local pre post u1 u2 p1 p2 bid ok=1 c1=FAIL
  pre=$(ssm_sh "$LAB_IID" 90 <<'EOF'
m=/var/lib/$PREFIX/marker-$(date -u +%Y%m%dT%H%M%SZ); echo e2e > $m && echo "MARKER $m"
ls -l /var/lib/$PREFIX
echo "UUID $(blkid -s UUID -o value /dev/mapper/$PREFIX-data)"
echo "PCR4 $(tpm2_pcrread sha384:4 | awk '/4 :/{print $3}' | sed 's/^0x//' | tr A-F a-f)"
EOF
)
  echo "$pre"
  M=$(grep '^MARKER' <<<"$pre" | cut -d' ' -f2); u1=$(grep '^UUID' <<<"$pre" | cut -d' ' -f2); p1=$(grep '^PCR4' <<<"$pre" | cut -d' ' -f2)
  [ -n "$M" ] && [ -n "$u1" ] || ok=0
  bid=$(reboot_wait "$LAB_IID") || ok=0
  # scheme b: the launcher re-creates apps/ on the fresh data disk at every boot; it is the only allowed entry
  local keep='lost+found'; [ "$SCHEME" = b ] && keep='lost+found\|apps'
  post=$(ssm_sh "$LAB_IID" 90 <<EOF
if [ -e "$M" ]; then echo "MARKER-PRESENT $M"; rm -f "$M"; else echo "MARKER-ABSENT $M"; fi
echo "SOURCE \$(findmnt -no SOURCE /var/lib/$PREFIX)"
ls -lA /var/lib/$PREFIX
echo "ENTRIES \$(ls -A /var/lib/$PREFIX | grep -vx '$keep' | wc -l)"
[ "$SCHEME" = b ] && echo "APPDIRS \$(cd /var/lib/$PREFIX/apps && ls -d */* | tr '\n' ' ')"
echo "UUID \$(blkid -s UUID -o value /dev/mapper/$PREFIX-data)"
echo "PCR4 \$(tpm2_pcrread sha384:4 | awk '/4 :/{print \$3}' | sed 's/^0x//' | tr A-F a-f)"
EOF
)
  echo "$post"
  u2=$(grep '^UUID' <<<"$post" | cut -d' ' -f2); p2=$(grep '^PCR4' <<<"$post" | cut -d' ' -f2)
  grep -q '^MARKER-ABSENT' <<<"$post" || ok=0
  grep -qx "SOURCE /dev/mapper/$PREFIX-data" <<<"$post" || ok=0
  grep -qx 'ENTRIES 0' <<<"$post" || ok=0
  [ "$SCHEME" = b ] && { grep -qx 'APPDIRS wallet/1.0.0 web/1.0.0 ' <<<"$post" || ok=0; }
  [ -n "$u2" ] && [ "$u1" != "$u2" ] || ok=0
  [ "$p1" = "$p2" ] && [ "$p2" = "$LAB_PCR4" ] || ok=0
  # keyd must serve after this boot too (boot-time IMDS credential race)
  lab_demo_ok && c1=ok || ok=0
  DETAIL="marker after reboot: $(grep -oE '^MARKER-(ABSENT|PRESENT)' <<<"$post"), /var/lib/$PREFIX source $(grep '^SOURCE' <<<"$post" | cut -d' ' -f2), entries (excl. ${keep//\\|/, }) $(grep '^ENTRIES' <<<"$post" | cut -d' ' -f2)$([ "$SCHEME" = b ] && echo ", release dirs re-extracted by the launcher: $(grep '^APPDIRS' <<<"$post" | cut -d' ' -f2-)"), data fs UUID ${u1:0:8}... -> ${u2:0:8}..., PCR4 unchanged (== ${S}_LAB_PCR4): $([ "$p1" = "$p2" ] && [ "$p2" = "$LAB_PCR4" ] && echo yes || echo no); LAB demo 200 after reboot (both apps): $c1"
  [ $ok = 1 ]
}

case_11() {
  local out nrc rrc len before after
  out=$(ssm_sh "$LAB_IID" 90 <<'EOF'
cnt() { nft list table inet $PREFIX | grep -o 'counter packets [0-9]*' | awk '{print $3}'; }
echo "NFT-BEFORE $(cnt)"
runuser -u nobody -- curl -s -m 3 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token -o /dev/null
echo "NOBODY rc=$?"
t=$(curl -s -m 3 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token); echo "ROOT rc=$? token_len=${#t}"
echo "NFT-AFTER $(cnt)"
nft list table inet $PREFIX
EOF
)
  echo "$out"
  nrc=$(grep '^NOBODY' <<<"$out" | grep -oE '[0-9]+$'); rrc=$(grep '^ROOT' <<<"$out" | sed 's/.*rc=\([0-9]*\).*/\1/')
  len=$(grep '^ROOT' <<<"$out" | grep -oE '[0-9]+$'); before=$(grep '^NFT-BEFORE' <<<"$out" | cut -d' ' -f2); after=$(grep '^NFT-AFTER' <<<"$out" | cut -d' ' -f2)
  DETAIL="nobody curl IMDS token rc=$nrc; root rc=$rrc token_len=$len; nft drop counter $before -> $after packets"
  [ -n "$nrc" ] && [ "$nrc" != 0 ] && [ "$rrc" = 0 ] && [ "${len:-0}" -gt 0 ] && [ "${after:-0}" -gt 0 ] && [ "${after:-0}" -gt "${before:-0}" ]
}

case_13() {
  local out n bad t50 t95 k50 k95
  out=$(ssm_sh "$LAB_IID" 240 <<'EOF'
T=$(date +%s); sleep 1
sh -c 'echo $$ > /sys/fs/cgroup/system.slice/app-wallet.service/cgroup.procs || exit 99
  echo "probe cgroup: $(grep "^0::" /proc/self/cgroup)"
  for i in $(seq 1 16); do
    f=/dev/shm/e2e-perf.$i
    r=$(curl -s -m 60 -o $f -w "%{http_code} %{time_total}" --unix-socket /run/keyd/sock/keyd.sock http://localhost/v1/secrets/wallet)
    echo "REQ $i $r $(sha256sum < $f | cut -d" " -f1)"; rm -f $f
  done'
sleep 1
journalctl -u keyd --since "@$T" -o cat --no-pager | grep '"secret": "wallet"' | sed 's/^/KEYD /'
EOF
)
  echo "$out"
  n=$(grep -c "^REQ [0-9]* 200 [0-9.]* $SHA_wallet\$" <<<"$out")
  t50=$(grep '^REQ' <<<"$out" | awk '{printf "%.0f\n", $4 * 1000}' | pct 50); t95=$(grep '^REQ' <<<"$out" | awk '{printf "%.0f\n", $4 * 1000}' | pct 95)
  k50=$(grep '^KEYD' <<<"$out" | sed 's/^KEYD //' | jq -r .ms | pct 50); k95=$(grep '^KEYD' <<<"$out" | sed 's/^KEYD //' | jq -r .ms | pct 95)
  local mn mx; mn=$(grep '^REQ' <<<"$out" | awk '{printf "%.0f\n", $4 * 1000}' | sort -g | head -1); mx=$(grep '^REQ' <<<"$out" | awk '{printf "%.0f\n", $4 * 1000}' | sort -g | tail -1)
  echo "PERF n_ok=$n/16 curl_time_total_ms p50=$t50 p95=$t95 min=$mn max=$mx keyd_ms p50=$k50 p95=$k95"
  DETAIL="16 sequential GET wallet from app-wallet.service cgroup: $n/16 200 sha ok; time_total p50 ${t50} ms, p95 ${t95} ms (min $mn, max $mx); keyd internal p50 ${k50} ms, p95 ${k95} ms"
  [ "$n" = 16 ]
}

case_P() {
  local con ev bid ok=1 i chk
  for i in $(seq 1 40); do con=$(console_out "$PROD_IID"); grep -q "$EVID end" <<<"$con" && break; sleep 15; done
  bid=$(grep -a "$EVID begin" <<<"$con" | tail -1 | grep -oE 'boot_id=[0-9a-f-]+' | cut -d= -f2)
  ev=$(awk -v ev="$EVID" -v b="boot_id=$bid" 'index($0, ev " begin") && index($0, b) {on=1} on {print} on && index($0, ev " end") {exit}' <<<"$con")
  grep -aE "$EVID (begin|rpm -q|is-active|Cap|NoNewPrivs|Seccomp|table inet|.*meta skuid|    (4|12|13) ?:)" <<<"$ev"
  chk=()
  for re in 'rpm -q amazon-ssm-agent: package amazon-ssm-agent is not installed' 'package openssh-server is not installed' \
            'package cloud-init is not installed' 'CapEff:	0000000000000000' 'NoNewPrivs:	1' 'Seccomp:	2' \
            "$EVID table inet $PREFIX \{" 'meta skuid != 0 counter packets [0-9]+ bytes [0-9]+ drop' \
            'is-active keyd: active'; do
    if grep -aqE "$re" <<<"$ev"; then chk+=("ok"); else chk+=("MISSING"); ok=0; echo "MISSING: $re"; fi
  done
  local pcr4; pcr4=$(evidence_pcr4 <<<"$ev"); [ "$pcr4" = "$PROD_PCR4" ] || ok=0
  local p12 p13; p12=$(grep -a "$EVID     12: 0x" <<<"$ev" | sed 's/.*0x//'); p13=$(grep -a "$EVID     13: 0x" <<<"$ev" | sed 's/.*0x//')
  [ "$p12" = "$Z96" ] && [ "$p13" = "$Z96" ] || ok=0
  DETAIL="PROD console boot ${bid:0:8}...: ssm-agent/openssh-server/cloud-init not installed ${chk[0]}/${chk[1]}/${chk[2]}, keyd CapEff 0 ${chk[3]}, NoNewPrivs 1 ${chk[4]}, Seccomp 2 ${chk[5]}, nft table ${chk[6]}/${chk[7]}, keyd active ${chk[8]}; PCR4 == ${S}_PROD_PCR4: $([ "$pcr4" = "$PROD_PCR4" ] && echo yes || echo no), PCR12/13 = 0: $([ "$p12" = "$Z96" ] && [ "$p13" = "$Z96" ] && echo yes || echo no)"
  if [ "$SCHEME" = b ]; then  # launcher deploy lines of the PROD boot (console)
    local dl n; dl=$(grep -a '"event": "deploy"' <<<"$con" | sed 's/^.*\]: //'); echo "$dl"
    n=$(jq -c 'select(.result == "allow" and .version == "1.0.0" and ((.app == "wallet" and .unit == "app-wallet.service") or (.app == "web" and .unit == "app-web.service")))' <<<"$dl" 2>/dev/null | wc -l | tr -d ' ')
    [ "$n" = 2 ] && [ "$(grep -c . <<<"$dl")" = 2 ] || ok=0
    DETAIL="$DETAIL; launcher deploy allow 1.0.0 wallet+web on console: $n/2 (of $(grep -c . <<<"$dl") deploy lines)"
  fi
  [ $ok = 1 ]
}

# ---------------------------------------------------------------- scheme b: signed releases + launcher (8a 8b 8c 9B)
REL=releases/wallet
# KMS stores ["x"] as "x" and may reorder string lists (see infra/70-release-key.sh); normalise before comparing
NORM='walk(if type == "array" and all(.[]; type == "string") then (sort | if length == 1 then .[0] else . end) else . end)'
policy_norm() { aws kms get-key-policy --key-id "$KEY_ARN" --policy-name default --query Policy --output text | jq -S "$NORM"; }

# put_current <manifest key>: releases/wallet/current.json -> <manifest key> (same format as ci/sign-release.sh)
put_current() {
  local f rc; f=$(mktemp); printf '{"manifest":"%s"}\n' "$1" > "$f"
  aws s3 cp --only-show-errors --content-type application/json "$f" "s3://$B_BUCKET/$REL/current.json"; rc=$?; rm -f "$f"
  echo "current.json -> $(aws s3 cp --only-show-errors "s3://$B_BUCKET/$REL/current.json" -) (put rc=$rc)"; return $rc
}

# redeploy [restart|reboot]: re-run the launcher on LAB - trigger "restart" = systemctl restart $PREFIX-launcher,
# "reboot" = reboot LAB (launcher runs at boot); default $B_TRIGGER (default reboot). Collects the launcher rc, the
# deploy lines of this run, unit state + ExecStart path + last demo line (since the trigger) per app, the registry
# (unit, app, version), PCR4, a request from a self-made transient unit app-wallet when app-wallet is not running,
# keyd log lines since the trigger.
B_TRIGGER=${B_TRIGGER:-reboot}
redeploy() {
  local mode=${1:-$B_TRIGGER} bid=
  if [ "$mode" = reboot ]; then bid=$(reboot_wait "$LAB_IID") || { RD="REBOOT FAILED"; echo "$RD"; return 1; }; fi
  RD=$({ echo "MODE=$mode"; cat <<'EOF'
if [ "$MODE" = restart ]; then
  T=$(date +%s); sleep 1; J="--since @$T"
  systemctl restart $PREFIX-launcher; echo "LAUNCHER-RC $?"
else
  J=-b; echo "BOOT $(cat /proc/sys/kernel/random/boot_id)"
  for i in $(seq 1 60); do systemctl show $PREFIX-launcher -p ActiveState --value | grep -qxE 'active|failed' && break; sleep 2; done
  echo "LAUNCHER-RC $(systemctl show $PREFIX-launcher -p ExecMainStatus --value)"
fi
# wait (max ~120 s) until every running app has a demo 200 line (the demo app retries every 30 s; the launcher registers a unit
# only after systemd-run returned, so the first request can race it)
for i in $(seq 1 60); do
  w=1
  for a in wallet web; do
    [ "$(systemctl show app-$a -p ActiveState --value)" = active ] || continue
    journalctl -u app-$a $J -o cat --no-pager | grep '"event": "demo"' | grep -q '"status": 200' || w=0
  done
  [ $w = 1 ] && break; sleep 2
done
journalctl -u $PREFIX-launcher $J -o cat --no-pager | grep '"event": "deploy"' | sed 's/^/DEPLOY /'
journalctl -u $PREFIX-launcher $J -o cat --no-pager | grep 'Failed to start transient' | sed 's/^/SYSTEMD /'
for a in wallet web; do
  echo "STATE $a $(systemctl show app-$a -p ActiveState --value)"
  echo "EXEC $a $(systemctl show app-$a -p ExecStart --value | grep -o 'path=[^ ]*')"
  echo "DEMO $a $(journalctl -u app-$a $J -o cat --no-pager | grep '"event": "demo"' | tail -1)"
  echo "DEMO1 $a $(journalctl -u app-$a $J -o cat --no-pager | grep '"event": "demo"' | head -1)"
  echo "NDEMO $a $(journalctl -u app-$a $J -o cat --no-pager | grep -c '"event": "demo"')"
done
echo "REGISTRY $(python3 -c 'import json; d = json.load(open("/run/keyd/registry.json")); print(json.dumps(sorted([u, r["app"], r["version"]] for u, r in d["units"].items())))')"
echo "PCR4 $(tpm2_pcrread sha384:4 | awk '/4 :/{print $3}' | sed 's/^0x//' | tr A-F a-f)"
[ "$(systemctl show app-wallet -p ActiveState --value)" = active ] || echo "PROBE $(req_unit app-wallet wallet)"
sleep 1
journalctl -u keyd $J -o cat --no-pager | grep '"secret"' | sed 's/^/KEYD /'
EOF
} | ssm_sh "$LAB_IID" 300)
  echo "redeploy trigger: $mode${bid:+ (new boot $bid)}"; echo "$RD"
}
rd_dep() { grep '^DEPLOY ' <<<"$RD" | sed 's/^DEPLOY //' | jq -r --arg a "$1" "select(.app == \$a) | $2"; }
rd_demo() { grep "^DEMO $1 " <<<"$RD" | sed "s/^DEMO $1 //"; }
# rd_first <app>: status (+ reason) of the first demo attempt since the trigger and the number of attempts until the last
rd_first() { local f; f=$(grep "^DEMO1 $1 " <<<"$RD" | sed "s/^DEMO1 $1 //"); echo "first attempt $(jq -r '.status' <<<"$f" 2>/dev/null)$(jq -r 'if .reason then " " + .reason else "" end' <<<"$f" 2>/dev/null), attempts $(grep "^NDEMO $1 " <<<"$RD" | cut -d' ' -f3)"; }
rd_keyd() { grep '^KEYD ' <<<"$RD" | sed 's/^KEYD //' | jq -c "select($1)" | wc -l | tr -d ' '; }
# rd_app_ok <app> <version> <sha256>: deployed (allow) at <version>, unit active running that release, demo 200 + sha
rd_app_ok() {
  local d
  [ "$(rd_dep "$1" .result)" = allow ] && [ "$(rd_dep "$1" .version)" = "$2" ] || return 1
  grep -qx "STATE $1 active" <<<"$RD" && grep -qx "EXEC $1 path=/var/lib/$PREFIX/apps/$1/$2/bin/demo-app" <<<"$RD" || return 1
  d=$(rd_demo "$1"); [ "$(jq -r .status <<<"$d" 2>/dev/null)" = 200 ] && [ "$(jq -r .sha256 <<<"$d")" = "$3" ]
}
# restore_wallet: current.json -> wallet 1.0.0, re-run the launcher; both apps 1.0.0 deployed, registered, serving
restore_wallet() {
  echo "-- restore: wallet 1.0.0"
  put_current "$REL/wallet-1.0.0.manifest.json" || return 1
  redeploy
  grep -qx 'LAUNCHER-RC 0' <<<"$RD" && [ "$(grep -c '^DEPLOY ' <<<"$RD")" = 2 ] \
    && rd_app_ok wallet 1.0.0 "$SHA_wallet" && rd_app_ok web 1.0.0 "$SHA_web" \
    && grep -qxF 'REGISTRY [["app-wallet.service", "wallet", "1.0.0"], ["app-web.service", "web", "1.0.0"]]' <<<"$RD"
}
# launcher_denied <reason> <exact detail>: after redeploy, wallet refused with exactly that reason + detail, not running,
# not registered, a self-made app-wallet unit gets unknown-caller, keyd released nothing for wallet; web (control) ok
launcher_denied() {
  local ok=1
  grep -qE '^LAUNCHER-RC [1-9]' <<<"$RD" || ok=0
  [ "$(grep -c '^DEPLOY ' <<<"$RD")" = 2 ] || ok=0
  [ "$(rd_dep wallet .result)" = deny ] && [ "$(rd_dep wallet .reason)" = "$1" ] && [ "$(rd_dep wallet .detail)" = "$2" ] || ok=0
  grep -qx 'STATE wallet inactive' <<<"$RD" || ok=0
  grep -qxF 'REGISTRY [["app-web.service", "web", "1.0.0"]]' <<<"$RD" || ok=0
  grep -qxF 'PROBE HTTP 403 {"reason": "unknown-caller", "detail": "unit app-wallet.service is not a deployed release"}' <<<"$RD" || ok=0
  [ "$(rd_keyd '.secret == "wallet" and .result == "allow"')" = 0 ] || ok=0
  rd_app_ok web 1.0.0 "$SHA_web" || ok=0
  [ $ok = 1 ]
}
deny_detail() {
  echo "trigger $B_TRIGGER, launcher $(grep '^LAUNCHER-RC' <<<"$RD" | tr ' ' '='); wallet deploy $(rd_dep wallet .result) reason=$(rd_dep wallet .reason) detail='$(rd_dep wallet .detail)'; app-wallet $(grep '^STATE wallet' <<<"$RD" | cut -d' ' -f3); registry $(grep '^REGISTRY' <<<"$RD" | cut -d' ' -f2- | tr -d ' "'); self-made app-wallet unit: $(grep '^PROBE' <<<"$RD" | grep -oE 'HTTP [0-9]+|"reason": "[a-z-]+"' | sed 's/"reason": //' | tr -d '"' | tr '\n' ' '); keyd wallet allow $(rd_keyd '.secret == "wallet" and .result == "allow"'); control web $(rd_dep web .result) 1.0.0 active, demo $(rd_demo web | jq -r .status 2>/dev/null) sha ok=$(rd_app_ok web 1.0.0 "$SHA_web" && echo 1 || echo 0) ($(rd_first web))"
}
verify_local() { "$COSIGN" verify-blob --key "$2" --signature "$1.sig" --insecure-ignore-tlog=true "$1" 2>&1 | tail -1; }
rm_objs() { local v=$1 f; for f in tar.gz manifest.json manifest.json.sig; do aws s3 rm --only-show-errors "s3://$B_BUCKET/$REL/wallet-$v.$f"; done; echo "removed s3 objects wallet-$v.*"; }

case_8a() {
  local t v=1.0.1 ok=0 rs=FAIL vl nosig=0
  t=$(mktemp -d)
  bash "$ROOT/ci/sign-release.sh" wallet $v "$ROOT/demo/app" bin/demo-app --no-upload "$t" || { DETAIL="sign-release failed"; rm -rf "$t"; return 1; }
  vl=$(verify_local "$t/$REL/wallet-$v.manifest.json" "$STATE/cosign.pub"); echo "local verify of the (not uploaded) signature: $vl"
  aws s3 rm --only-show-errors "s3://$B_BUCKET/$REL/wallet-$v.manifest.json.sig"
  for f in wallet-$v.tar.gz wallet-$v.manifest.json; do aws s3 cp --only-show-errors "$t/$REL/$f" "s3://$B_BUCKET/$REL/$f"; done
  aws s3api head-object --bucket "$B_BUCKET" --key "$REL/wallet-$v.manifest.json.sig" >/dev/null 2>&1 || nosig=1
  aws s3 ls "s3://$B_BUCKET/$REL/"
  put_current "$REL/wallet-$v.manifest.json" && redeploy
  # the S3 error code for the missing object depends on the role's s3:ListBucket (NoSuchKey or AccessDenied)
  local code; code=$(rd_dep wallet .detail | sed 's/.*\.sig: //'); case "$code" in NoSuchKey|AccessDenied) ;; *) code=UNEXPECTED ;; esac
  [ $nosig = 1 ] && launcher_denied bad-signature "no signature for $REL/wallet-$v.manifest.json: s3://$B_BUCKET/$REL/wallet-$v.manifest.json.sig: $code" && ok=1
  DETAIL="wallet $v tarball + manifest uploaded, no .sig (head-object absent: $nosig; same manifest verifies locally with cosign.pub: $vl) -> $(deny_detail)"
  restore_wallet && rs=ok; rm_objs $v; rm -rf "$t"
  DETAIL="$DETAIL; restored 1.0.0 (both apps allow, active, registered, demo 200): $rs"
  [ $ok = 1 ] && [ $rs = ok ]
}

case_8b() {
  local t v=1.0.2 ok=0 rs=FAIL vw vr
  t=$(mktemp -d)
  (cd "$t" && COSIGN_PASSWORD=e2e "$COSIGN" generate-key-pair --output-key-prefix wrong) || { DETAIL="generate-key-pair failed"; rm -rf "$t"; return 1; }
  COSIGN_PASSWORD=e2e bash "$ROOT/ci/sign-release.sh" wallet $v "$ROOT/demo/app" bin/demo-app --key "$t/wrong.key" --no-upload "$t" \
    || { DETAIL="sign-release failed"; rm -rf "$t"; return 1; }
  vw=$(verify_local "$t/$REL/wallet-$v.manifest.json" "$t/wrong.pub"); vr=$(verify_local "$t/$REL/wallet-$v.manifest.json" "$STATE/cosign.pub")
  echo "local verify: with wrong.pub: $vw / with cosign.pub (baked): $vr"
  for f in wallet-$v.tar.gz wallet-$v.manifest.json wallet-$v.manifest.json.sig; do aws s3 cp --only-show-errors "$t/$REL/$f" "s3://$B_BUCKET/$REL/$f"; done
  aws s3 ls "s3://$B_BUCKET/$REL/"
  put_current "$REL/wallet-$v.manifest.json" && redeploy
  launcher_denied bad-signature "manifest signature does not verify: InvalidSignature" && ok=1
  DETAIL="wallet $v signed with a local cosign key (verifies with wrong.pub: $vw; with the baked cosign.pub: $vr) -> $(deny_detail)"
  restore_wallet && rs=ok; rm_objs $v; rm -rf "$t"
  DETAIL="$DETAIL; restored 1.0.0: $rs"
  [ $ok = 1 ] && [ $rs = ok ]
}

case_8c() {
  local t v=1.0.3 ok=0 rs=FAIL vl ms ts
  t=$(mktemp -d)
  bash "$ROOT/ci/sign-release.sh" wallet $v "$ROOT/demo/app" bin/demo-app --no-upload "$t" || { DETAIL="sign-release failed"; rm -rf "$t"; return 1; }
  vl=$(verify_local "$t/$REL/wallet-$v.manifest.json" "$STATE/cosign.pub")
  ms=$(jq -r .sha256 "$t/$REL/wallet-$v.manifest.json")
  cp -R "$ROOT/demo/app" "$t/tampered"; echo '# tampered' >> "$t/tampered/bin/demo-app"
  COPYFILE_DISABLE=1 tar -C "$t/tampered" --uid 0 --gid 0 --numeric-owner --no-xattrs -czf "$t/tampered.tgz" .
  ts=$(sha_local "$t/tampered.tgz")
  echo "signed manifest sha256 $ms (cosign.pub verify: $vl); tampered tarball sha256 $ts"
  [ "$ts" != "$ms" ] || { DETAIL="tampered tarball has the signed sha256?"; rm -rf "$t"; return 1; }
  aws s3 cp --only-show-errors "$t/tampered.tgz" "s3://$B_BUCKET/$REL/wallet-$v.tar.gz"
  for f in wallet-$v.manifest.json wallet-$v.manifest.json.sig; do aws s3 cp --only-show-errors "$t/$REL/$f" "s3://$B_BUCKET/$REL/$f"; done
  aws s3 ls "s3://$B_BUCKET/$REL/"
  put_current "$REL/wallet-$v.manifest.json" && redeploy
  launcher_denied bad-artifact "tarball sha256 $ts != signed $ms" && ok=1
  DETAIL="wallet $v manifest + sig valid (cosign.pub: $vl), tarball replaced (sha ${ts:0:12}... != signed ${ms:0:12}...) -> $(deny_detail)"
  restore_wallet && rs=ok; rm_objs $v; rm -rf "$t"
  DETAIL="$DETAIL; restored 1.0.0: $rs"
  [ $ok = 1 ] && [ $rs = ok ]
}

case_9B() {
  local t v=1.1.0 ok=1 rs=FAIL p0 kp0 kp1 d pol=0 pcr=0 sha
  kp0=$(policy_norm); echo "key policy before: sha256 $(shasum -a 256 <<<"$kp0" | cut -c1-64)"
  p0=$(ssm_sh "$LAB_IID" 60 <<<"tpm2_pcrread sha384:4 | awk '/4 :/{print \$3}' | sed 's/^0x//' | tr A-F a-f" | grep -E '^[0-9a-f]{96}$')
  echo "PCR4 before $p0"
  t=$(mktemp -d); cp -R "$ROOT/demo/app" "$t/app"
  perl -pi -e 's/^VERSION = "1"$/VERSION = "1.1.0"/' "$t/app/bin/demo-app"
  [ "$(grep -cx 'VERSION = "1.1.0"' "$t/app/bin/demo-app")" = 1 ] || { DETAIL="could not set VERSION in the release copy"; rm -rf "$t"; return 1; }
  sha=$(bash "$ROOT/ci/sign-release.sh" wallet $v "$t/app" bin/demo-app | tail -1) || ok=0
  echo "release wallet $v tarball sha256 $sha"
  aws s3 cp --only-show-errors "s3://$B_BUCKET/$REL/current.json" -
  redeploy
  grep -qx 'LAUNCHER-RC 0' <<<"$RD" && [ "$(grep -c '^DEPLOY ' <<<"$RD")" = 2 ] || ok=0
  rd_app_ok wallet $v "$SHA_wallet" || ok=0
  [ "$(rd_dep wallet .sha256)" = "$sha" ] || ok=0
  d=$(rd_demo wallet); [ "$(jq -r .version <<<"$d" 2>/dev/null)" = $v ] || ok=0
  rd_app_ok web 1.0.0 "$SHA_web" || ok=0
  grep -qxF "REGISTRY [[\"app-wallet.service\", \"wallet\", \"$v\"], [\"app-web.service\", \"web\", \"1.0.0\"]]" <<<"$RD" || ok=0
  [ "$(rd_keyd '.secret == "wallet" and .unit == "app-wallet.service" and .app == "wallet" and .result == "allow"')" = 1 ] || ok=0
  # keyd must not have refused anything, unknown-caller included (the launcher registers before it starts the unit)
  [ "$(rd_keyd '.result != "allow"')" = 0 ] || ok=0
  [ -n "$p0" ] && [ "$p0" = "$(grep '^PCR4' <<<"$RD" | cut -d' ' -f2)" ] && [ "$p0" = "$LAB_PCR4" ] && pcr=1 || ok=0
  kp1=$(policy_norm); echo "key policy after: sha256 $(shasum -a 256 <<<"$kp1" | cut -c1-64)"
  [ -n "$kp0" ] && [ "$kp0" = "$kp1" ] && pol=1 || { ok=0; diff <(echo "$kp0") <(echo "$kp1"); }
  DETAIL="wallet $v signed (CI key) + current.json, trigger $B_TRIGGER -> launcher $(grep '^LAUNCHER-RC' <<<"$RD" | tr ' ' '='), wallet deploy $(rd_dep wallet .result) $(rd_dep wallet .version), app-wallet $(grep '^STATE wallet' <<<"$RD" | cut -d' ' -f3) from apps/wallet/$v, demo version $(jq -r .version <<<"$d" 2>/dev/null) status $(jq -r .status <<<"$d" 2>/dev/null) sha ok=$([ "$(jq -r .sha256 <<<"$d" 2>/dev/null)" = "$SHA_wallet" ] && echo 1 || echo 0) ($(rd_first wallet)), keyd wallet allow $(rd_keyd '.secret == "wallet" and .result == "allow"'); PCR4 unchanged (== ${S}_LAB_PCR4): $([ $pcr = 1 ] && echo yes || echo no); key policy unchanged (normalised get-key-policy before == after, sha256 $(shasum -a 256 <<<"$kp1" | cut -c1-12)...): $([ $pol = 1 ] && echo yes || echo no)"
  restore_wallet && rs=ok; rm -rf "$t"
  DETAIL="$DETAIL; restored 1.0.0: $rs (wallet-$v objects kept in S3, current.json -> 1.0.0)"
  [ $ok = 1 ] && [ $rs = ok ]
}

# L: launcher re-run by `systemctl restart $PREFIX-launcher` with unchanged releases (the trigger used for 8a-9B) must
# re-deploy both running apps. On failure LAB is recovered by a reboot (launcher at boot) and that is checked too.
both_ok() {
  grep -qx 'LAUNCHER-RC 0' <<<"$RD" && [ "$(grep -c '^DEPLOY ' <<<"$RD")" = 2 ] \
    && rd_app_ok wallet 1.0.0 "$SHA_wallet" && rd_app_ok web 1.0.0 "$SHA_web" \
    && grep -qxF 'REGISTRY [["app-wallet.service", "wallet", "1.0.0"], ["app-web.service", "web", "1.0.0"]]' <<<"$RD"
}
case_L() {
  local ok=0 rec=n/a d=""
  redeploy restart
  both_ok && ok=1
  for a in wallet web; do d="$d$a $(rd_dep $a .result)$( [ "$(rd_dep $a .result)" = deny ] && echo " $(rd_dep $a .reason) '$(rd_dep $a .detail)'"), state $(grep "^STATE $a" <<<"$RD" | cut -d' ' -f3); "; done
  DETAIL="systemctl restart $PREFIX-launcher (releases unchanged): launcher $(grep '^LAUNCHER-RC' <<<"$RD" | tr ' ' '='); ${d}registry $(grep '^REGISTRY' <<<"$RD" | cut -d' ' -f2- | tr -d ' "'); launcher journal: $(grep '^SYSTEMD ' <<<"$RD" | grep -o 'Unit app-[a-z]*.service was already loaded or has a fragment file' | sort -u | tr '\n' ' ')"
  if [ $ok = 0 ]; then
    rec=FAIL; redeploy reboot && both_ok && rec=ok
    DETAIL="$DETAIL; recovered by reboot (launcher at boot, both apps allow 1.0.0, active, registered, demo 200): $rec"
  fi
  [ $ok = 1 ]
}

if [ "$SCHEME" = a ]; then
SUMMARY_NOTES="- Cases 3 (code layer) and 13: the request is made by a process moved into the cgroup of the running app unit
  (\`echo \$\$ > /sys/fs/cgroup/system.slice/app-<app>.service/cgroup.procs; exec curl\`), i.e. code running inside that
  unit. \`systemd-run --unit app-web\` is refused by systemd while app-web.service has a unit file (\"Unit app-web.service
  was already loaded or has a fragment file\"), so a transient unit of that name cannot be used for the request.
- Case 13 measures a probe (16 sequential requests), not boot time; time_total = curl over the socket, keyd ms = keyd's
  own log field (Secrets Manager + NitroTPM attestation + KMS Decrypt with Recipient + CMS decrypt). Percentiles: nearest rank.
- Case 6 / 10 reboot the LAB instance (PCR4 extension cleared, data disk re-keyed); the app demo lines after reboot
  are polled. Since the boot-time credential race fix keyd waits for IMDS role credentials (ExecStartPre) and rebuilds its AWS clients once on
  NoCredentialsError, and the app units wait for keyd's socket (ExecStartPre); case 10 also requires LAB demo 200 after its reboot.
- Extra LAB reboot check (3 reboots, keyd 200 after every boot):
  tests/out/e2e-a-reboots-20261021T174916Z.txt / .results; not repeated on the current images (cases 6 and 10 reboot LAB in this run)."
else
SUMMARY_NOTES="- Releases: \`ci/sign-release.sh wallet|web 1.0.0 demo/app bin/demo-app\` (CI sign key alias/$PREFIX-sign, cosign sign-blob
  --tlog-upload=false) uploaded before the B ASGs were created; the launcher deployed them at first boot (tests/out/asg-b-*.txt).
- Cases 3 and 13: requests from a process moved into the cgroup of the running transient unit app-<app>.service
  (\`echo \$\$ > /sys/fs/cgroup/system.slice/app-<app>.service/cgroup.procs; exec curl\`), i.e. code running inside that unit.
  Case 3: keyd's B config has no per-secret app, so keyd does not refuse; it asks KMS with the caller's registered app (web)
  as encryption context and KMS refuses (kms-denied / InvalidCiphertextException); the refusing layer is taken from keyd's log.
- Cases 8a/8b/8c/9B: object upload + current.json from this machine (operator credentials), then the launcher is re-run on
  LAB with trigger B_TRIGGER=$B_TRIGGER (restart = \`systemctl restart $PREFIX-launcher\`, reboot = reboot LAB: the
  two re-deploy triggers of scheme B); the launcher re-deploys every app (web is the positive control each time).
  Case L always uses restart with unchanged releases. On the images before the launcher restart fix, restart was broken (a stopped transient
  app unit stayed loaded because $PREFIX-evidence.service / $PREFIX-data-disk.service named app-wallet/app-web, so systemd-run
  failed \"already loaded\"; tests/out/launcher-redeploy-gc-20261021T182326Z.txt, run e2e-b-20261021T184548Z). Fixed
  since then: common units no longer name app-*.service (B evidence orders After=$PREFIX-launcher.service via a drop-in).
- Since the register-before-start fix the launcher writes the registry entry before systemd-run (and removes it if the start fails), so an app's
  first request no longer races it; redeploy checks still wait for the 200 line (max ~120 s) and report the first attempt.
- Cases 8a/8b/8c: on a deny the launcher stops app-wallet and removes it from the registry; a self-made transient unit app-wallet then gets
  403 unknown-caller (not a deployed release). Each case restores current.json -> wallet-1.0.0 and requires both apps
  allow + active + registered + demo 200 again. The 8x test objects are removed afterwards; wallet-1.1.0 (9B) stays in S3.
- 9B: the 1.1.0 release is a copy of demo/app with \`VERSION = \"1.1.0\"\` (the AMI is unchanged); key policy compared as
  normalised get-key-policy JSON (jq -S, string lists sorted, 1-element lists as scalar, as infra/70-release-key.sh).
- Case 10 (b): after the reboot /var/lib/$PREFIX may only contain apps/ (re-extracted by the launcher at boot).
- Case 13 measures a probe (16 sequential requests); time_total = curl over the socket, keyd ms = keyd's own log field."
fi
image_of() { case "$1" in 1) echo lab+prod ;; P) echo prod ;; *) echo lab ;; esac; }
for c in "${CASES[@]}"; do
  declare -F "case_$c" >/dev/null || die "unknown case $c"
  case "$(image_of "$c")" in *lab*) [[ "$LAB_IID" == i-* ]] || die "${S}_LAB_IID not in state" ;; esac
  case "$(image_of "$c")" in *prod*) [[ "$PROD_IID" == i-* ]] || die "${S}_PROD_IID not in state" ;; esac
done
for c in "${CASES[@]}"; do run_case "$c" "$(image_of "$c")"; done
write_summary
p "run $E2E_TS: $FAILS failed of ${#CASES[@]} in this invocation"
[ "$FAILS" = 0 ]
