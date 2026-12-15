#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lp/biz/node-health.sh - node health check (read-only, changes nothing). Two ways to use it:
#   on the instance as root (lab image with ENABLE_SSM=true, after logging in over SSM):
#       bash node-health.sh [expected PCR4]
#   on the ops machine from the serial console evidence (the prod image has no SSM; run from the repository root, reads lp/lp.env and .state/):
#       lp/biz/node-health.sh --console <instance id> [expected PCR4]
#   expected PCR4: <S>_PROD_PCR4 / <S>_LAB_PCR4 in .state/state.env on the ops machine. Without it, --console takes it from
#   .state/ by the AMI of the instance (if it cannot, it only prints a note and does not compare).
# Checks: services keyd, launcher (B), app-*, data disk, IMDS guard; the keyd socket and allow / deny of the last hour (--console: this
# boot); TPM and PCR4/12/13; verity root and data disk encryption; connectivity to KMS, Secrets Manager, S3 (B) (only on the
# instance); the version of each app in the launcher registry (B).
# Prints [OK] / [WARN] / [FAIL] lines, last line RESULT: OK or RESULT: FAIL; exit code 0 = OK, 1 = FAIL, 2 = usage error.
EXPECT_PCR4=""; FAIL=0
ok()  { printf '[OK]   %s\n' "$*"; }
bad() { printf '[FAIL] %s\n' "$*"; FAIL=1; }
warn(){ printf '[WARN] %s\n' "$*"; }
info(){ printf '       %s\n' "$*"; }
# pcr <index>: the value of PCR <index> (lowercase hex, no 0x) from the tpm2_pcrread output in $P. Lines are "  4 : 0x.."
# and "  12: 0x.." (two-digit indexes have no space before the colon): normalise the first colon to " : ", then match.
pcr() { sed 's/:/ : /' <<<"$P" | awk -v i="$1" '$1==i && $2==":"{print $3}' | sed 's/^0x//' | tr 'A-F' 'a-f' | tail -1; }
is_hex96() { [[ "$1" =~ ^[0-9a-f]{96}$ ]]; }
pcr_checks() {   # pcr_checks <where>: PCR4 against EXPECT_PCR4, PCR12 / PCR13 all-zero (needs $P)
  local p4 p12 p13
  p4=$(pcr 4); p12=$(pcr 12); p13=$(pcr 13)
  info "PCR4  = ${p4:-?}"
  if ! is_hex96 "$p4"; then bad "PCR4 incomplete or unreadable ('${p4:0:24}...', $1)"
  elif [ -n "$EXPECT_PCR4" ]; then
    [ "$p4" = "$(tr 'A-F' 'a-f' <<<"$EXPECT_PCR4")" ] && ok "PCR4 matches the expected value" || bad "PCR4 differs from the expected value (expected ${EXPECT_PCR4:0:16}...)"
  else warn "no expected PCR4 given, not compared (pass <S>_PROD_PCR4 / <S>_LAB_PCR4 from .state/state.env on the ops machine as the argument)"; fi
  is_hex96 "$p12" && [[ "$p12" =~ ^0+$ ]] && ok "PCR12 is all zeros" || bad "PCR12 is not all zeros (${p12:0:16}...)"
  is_hex96 "$p13" && [[ "$p13" =~ ^0+$ ]] && ok "PCR13 is all zeros" || bad "PCR13 is not all zeros (${p13:0:16}...)"
}
result() { echo; if [ "$FAIL" = 0 ]; then echo "RESULT: OK"; exit 0; else echo "RESULT: FAIL (see the [FAIL] lines above)"; exit 1; fi; }
[ -z "${NH_SOURCE_ONLY:-}" ] || return 0   # (tests: source the helpers only)

# =============================================================================================== --console (ops machine)
if [ "${1:-}" = --console ]; then
  set -uo pipefail
  IID="${2:-}"; EXPECT_PCR4="${3:-}"
  [[ "$IID" =~ ^i-[0-9a-f]{8,17}$ ]] || { echo "usage: $0 --console <instance-id> [expected PCR4]" >&2; exit 2; }
  LPB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=lp/lib-lp.sh
  source "$LPB_DIR/../lib-lp.sh"
  lp_load_env; lp_gen_config
  # shellcheck source=infra/lib.sh
  source "$LP_ROOT/infra/lib.sh"      # config.env + .state/state.env, EVID
  set +e
  echo "== 0. serial console evidence (${IID})"
  con=$(aws ec2 get-console-output --instance-id "$IID" --latest --query Output --output text 2>&1); rc=$?
  if [ "$rc" -ne 0 ]; then bad "cannot read the console output: $(tr '\n' ' ' <<<"$con" | sed 's/^ *//' | head -c 300)"; result; fi
  con="${con//$'\r'/}"
  # the last complete block (newer images re-print it every 3 min; seq=<n> in the begin line)
  blk=$(lp_evidence_last "$EVID" <<<"$con" | sed "s/^$EVID //")
  if ! grep -q '^end$' <<<"$blk"; then bad "no complete $EVID evidence block on the console yet (it is printed about 1-2 minutes after boot and repeated every 3 minutes; try again later)"; result; fi
  ev() { sed -n "s/^$1//p" <<<"$blk" | tail -1; }
  info "$(grep -m1 '^begin ' <<<"$blk")"
  bi=$(grep -m1 '^git=' <<<"$blk"); info "build-info: ${bi:-?}"
  SCB=$(sed -n 's/.* scheme=\([ab]\).*/\1/p' <<<"$bi"); PROF=$(sed -n 's/.* profile=\([a-z]*\).*/\1/p' <<<"$bi")
  [ "$SCB" = "$SCHEME" ] && ok "image scheme=$SCB profile=${PROF:-?} (lp.env SCHEME=${SCHEME})" || bad "image scheme='${SCB:-?}', lp.env has SCHEME=$SCHEME"
  if [ -z "$EXPECT_PCR4" ]; then   # expected PCR4 from .state: the image registry of the instance's AMI, else <S>_<PROFILE>_PCR4
    ami=$(aws ec2 describe-instances --instance-ids "$IID" --query 'Reservations[0].Instances[0].ImageId' --output text 2>/dev/null)
    r=""; if [[ "$ami" =~ ^ami-[0-9a-f]{8,17}$ ]]; then v="LP_IMG_${ami//-/_}"; r="${!v:-}"; fi; EXPECT_PCR4="${r##* }"
    if [ -z "$EXPECT_PCR4" ] && [ -n "$PROF" ]; then v="$(tr a-z A-Z <<<"${SCB}_$PROF")_PCR4"; EXPECT_PCR4="${!v:-}"; fi
    [ -z "$EXPECT_PCR4" ] || info "expected PCR4 taken from .state/ (AMI ${ami:-?}): ${EXPECT_PCR4:0:16}..."
  fi

  echo "== 1. services"
  units="$PREFIX-imds-guard $PREFIX-data-disk keyd"; [ "$SCB" = b ] && units="$units $PREFIX-launcher"
  for u in $units; do s=$(ev "is-active $u: "); [ "$s" = active ] && ok "$u: active" || bad "$u: ${s:-(not in the evidence)}"; done
  s=$(ev "is-active amazon-ssm-agent: ")
  if [ "$PROF" = prod ]; then [ "$s" != active ] && ok "amazon-ssm-agent: ${s:-?} (the prod image does not run SSM)" || bad "amazon-ssm-agent is active on the prod image"
  else [ "$s" = active ] && ok "amazon-ssm-agent: active (lab image)" || warn "amazon-ssm-agent: ${s:-?} (should be active on the lab image)"; fi
  apps=$(sed -n 's/^is-active \(app-[a-z0-9-]*\.service\): \(.*\)$/\1 \2/p' <<<"$blk")
  [ -n "$apps" ] || bad "no app-* service"
  while read -r u st; do [ -n "$u" ] || continue; case "$st" in active/running) ok "$u: $st" ;; *) bad "$u: $st" ;; esac; done <<<"$apps"
  # newer images: automatic restarts per app unit this boot (Restart=on-failure every 5 s = a crash loop)
  while read -r _ u n; do
    u=${u%:}; [ -n "$u" ] && [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ] || continue
    warn "${u} restarted automatically ${n} times since this boot (systemd restarts a failed app every 5 seconds; for the cause see the application log: journalctl -u ${u} -b | grep -m1 -A40 -E 'APPLICATION FAILED TO START|Caused by')"
  done < <(grep '^restarts app-' <<<"$blk")
  f=$(ev "systemctl --failed: " | sed 's/ *$//'); [ -z "$f" ] && ok "no failed systemd unit" || bad "failed unit: $f"
  r=$(grep -m1 '^rpm -q openssh-server cloud-init: ' <<<"$blk")
  [ "$(grep -o 'is not installed' <<<"$r" | wc -l | tr -d ' ')" = 2 ] && ok "no openssh-server / cloud-init" || bad "${r:-rpm -q openssh-server cloud-init: (not in the evidence)}"

  echo "== 2. keyd"
  ev "keyd socket: " | grep -q '^s' && ok "socket /run/keyd/sock/keyd.sock exists" || bad "keyd socket: $(ev 'keyd socket: ')"
  [ "$(ev 'CapEff:' | tr -d '[:space:]')" = 0000000000000000 ] && [ "$(ev 'NoNewPrivs:' | tr -d '[:space:]')" = 1 ] \
    && ok "keyd has no capability, NoNewPrivs=1" || bad "keyd CapEff=$(ev 'CapEff:' | tr -d '[:space:]') NoNewPrivs=$(ev 'NoNewPrivs:' | tr -d '[:space:]')"
  kr=$(grep -E '^keyd (allow|deny) app=' <<<"$blk")
  if grep -q '^keyd results per app' <<<"$blk"; then
    if [ -n "$kr" ]; then while read -r _ res a n; do info "this boot ${a#app=}: $res ${n#n=} times"; done <<<"$kr"
    else info "keyd has no per-app request result yet in this boot"; fi
    grep -q '^keyd deny ' <<<"$kr" && warn "there are denies (see the keyd log: journalctl -u keyd on lab; common causes: the secret is not sealed / sealed for another app)"
    # newer images: per app the last keyd result and the last deny of this boot (reason, secret name, shortened detail)
    while read -r _ _ a res sec _; do
      [ -n "$a" ] || continue; a=${a#app=}; res=${res#result=}; sec=${sec#secret=}
      ld=$(sed -n "s/^keyd last-deny app=$a //p" <<<"$blk" | tail -1)
      [ -z "$ld" ] || info "last deny of ${a} in this boot: $(sed -n 's/^secret=\([^ ]*\) reason=\([^ ]*\) ts=\([^ ]*\) detail=\(.*\)$/reason=\2 secret=\1 time \3 (\4)/p' <<<"$ld")"
      case "$a" in wallet|web) continue ;; esac   # demo apps: sealed by lp/10-deploy.sh after the boot, an early deny is normal
      if [ "$res" = deny ]; then
        r=$(sed -n 's/.* reason=\([^ ]*\) .*/\1/p' <<<"$ld"); nf=""; grep -q ResourceNotFoundException <<<"$ld" && nf=", Secrets Manager has no ${PREFIX}/${SCHEME}-${sec} (not sealed yet)"
        m="the last keyd result of app ${a} is deny (${r:-?}, secret ${sec}${nf}). If the secret it reads is not sealed yet: lp/biz/seal.sh --app ${a} --secret ${sec}, then run systemctl restart app-${a} on the instance (or replace the instance)"
        n=$(sed -n "s/^restarts app-$a\.service: //p" <<<"$blk" | tail -1)
        # deny + automatic restarts = the app exits because it cannot read its secret (crash loop): not healthy, even if
        # the evidence caught it in a moment where the unit is "active/running"
        if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ]; then bad "${m} (restarted automatically ${n} times since this boot: the app exits when it cannot read the secret)"; else warn "$m"; fi
      fi
    done < <(grep '^keyd last app=' <<<"$blk")
  else info "(the evidence of this image has no per-app statistics; last 5 lines of keyd:)"; sed -n '/^keyd journal (last 5):$/,/^end$/p' <<<"$blk" | sed '1d;$d' | sed 's/^/         /'; fi

  echo "== 3. TPM and PCR"
  P=$(sed -n '/^tpm2_pcrread /,/^findmnt \/$/p' <<<"$blk")
  pcr_checks "serial console evidence: may be cut by other console output; read again later, or run on the instance"

  echo "== 4. read-only root and data disk"
  grep -qE '^verityroot: [0-9]+ [0-9]+ verity ' <<<"$blk" && ok "verityroot is a dm-verity device (the verification state V/C can only be seen on the instance: dmsetup status verityroot)" || bad "no verityroot verity in dmsetup table"
  grep -A2 '^findmnt /$' <<<"$blk" | grep -q 'lowerdir=/run/overlay/rootfsbase' && ok "root is an overlay, lower layer /run/overlay/rootfsbase (verity)" || bad "unexpected root mount: $(grep -A2 '^findmnt /$' <<<"$blk" | tail -1)"
  grep -A2 "^findmnt /var/lib/$PREFIX\$" <<<"$blk" | grep -q "/dev/mapper/$PREFIX-data" && ok "/var/lib/$PREFIX is on the encrypted data disk /dev/mapper/$PREFIX-data" || bad "/var/lib/$PREFIX is not on /dev/mapper/$PREFIX-data"
  grep -qE "^$PREFIX-data: [0-9]+ [0-9]+ crypt " <<<"$blk" && ok "$PREFIX-data is dm-crypt" || bad "no $PREFIX-data crypt in dmsetup table"
  grep -qE 'ip daddr 169\.254\.169\.254 meta skuid != 0 .*drop' <<<"$blk" && ok "IMDS guard: access to 169.254.169.254 by non-root is dropped (nft)" || bad "no IMDS guard rule in the nft table"

  echo "== 5. network and identity"
  info "the console evidence has no connectivity checks (only on the instance: run bash node-health.sh over SSM on the lab image)"

  if [ "$SCB" = b ]; then
    echo "== 6. app versions (launcher registry)"
    want=$(sha256sum "$STATE/cosign.pub" 2>/dev/null || shasum -a 256 "$STATE/cosign.pub" 2>/dev/null); want=${want%% *}
    got=$(ev 'cosign_pub_sha256=')
    if [ -z "$want" ]; then warn "no .state/cosign.pub on the ops machine, the cosign public key in the image was not compared"
    else [ "$got" = "$want" ] && ok "the cosign public key in the image = .state/cosign.pub" || bad "the cosign public key in the image has sha256 ${got:-?} != .state/cosign.pub"; fi
    reg=$(sed -n '/^registry:$/{n;p;}' <<<"$blk" | tail -1)
    if ! jq -e '.units' <<<"$reg" >/dev/null 2>&1; then bad "no launcher registry in the evidence (/run/keyd/registry.json)"
    else
      while read -r u a v h; do
        [ -n "$u" ] || continue
        st=$(sed -n "s/^is-active $u: //p" <<<"$blk" | tail -1)
        [ "$st" = active/running ] && ok "$a ${v} (${u}, sha256 ${h:0:12}...)" || bad "$a $v is registered, but $u is ${st:-?}"
      done < <(jq -r '.units | to_entries[] | "\(.key) \(.value.app) \(.value.version) \(.value.sha256)"' <<<"$reg")
      dn=$(grep -a '"event": "deploy"' <<<"$con" | sed -n 's/^[^{]*\({.*}\)[^}]*$/\1/p' \
             | jq -rR 'fromjson? | select(.result == "deny") | "\(.app): \(.reason) \(.detail)"' 2>/dev/null)
      while read -r l; do [ -z "$l" ] || bad "launcher refused to deploy $l"; done <<<"$dn"
    fi
  fi
  result
fi

# =============================================================================================== on the instance (root)
EXPECT_PCR4="${1:-}"
[ "$(id -u)" = 0 ] || { echo "run as root on the instance (sudo bash $0 [expected PCR4]); on the ops machine: $0 --console <instance-id>" >&2; exit 2; }
sp=$(python3 -c 'import json; print(json.load(open("/etc/keyd/config.json")).get("secret_prefix", ""))' 2>/dev/null)
PREFIX="${PREFIX:-${sp%%/*}}"; SCB="${sp#*/}"; SCB="${SCB%-}"
[[ "$PREFIX" =~ ^[a-z][a-z0-9-]{1,19}$ ]] && [[ "$SCB" =~ ^[ab]$ ]] || { echo "cannot read PREFIX / scheme from /etc/keyd/config.json secret_prefix ('$sp')" >&2; exit 2; }
echo "== 0. node"
info "PREFIX ${PREFIX}, scheme ${SCB}; build-info: $(tr '\n' ' ' < "/etc/$PREFIX/build-info" 2>/dev/null | cut -c1-200)"

echo "== 1. services"
units="$PREFIX-imds-guard $PREFIX-data-disk keyd"; [ "$SCB" = b ] && units="$units $PREFIX-launcher"
for u in $units amazon-ssm-agent; do
  s=$(systemctl is-active "$u" 2>&1); [ "$s" = active ] && ok "$u: active" || bad "$u: $s"
done
apps=$(systemctl list-units --all --no-legend --plain 'app-*' 2>/dev/null | awk '{print $1, $3 "/" $4}')
[ -n "$apps" ] || bad "no app-* service"
while read -r u st; do [ -n "$u" ] || continue; [ "$st" = active/running ] && ok "$u: $st" || bad "$u: $st"; done <<<"$apps"
f=$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')
[ -z "$f" ] && ok "no failed systemd unit" || bad "failed unit: $f"

echo "== 2. keyd"
[ -S /run/keyd/sock/keyd.sock ] && ok "socket /run/keyd/sock/keyd.sock exists" || bad "socket /run/keyd/sock/keyd.sock does not exist"
n=$(systemctl show -p NRestarts --value keyd); [ "${n:-0}" = 0 ] && ok "keyd has not restarted in this boot" || warn "keyd restarted $n times in this boot (journalctl -u keyd)"
J=$(journalctl -u keyd --since -1h -o cat --no-pager 2>/dev/null)
info "last hour: allow $(grep -c '"result": "allow"' <<<"$J") times, deny $(grep -c '"result": "deny"' <<<"$J") times"
sed -n 's/.*"app": "\([a-z0-9-]*\)", "result": "\(allow\|deny\)".*/\2 \1/p' <<<"$J" | sort | uniq -c | awk '{print "       " $3 ": " $2 " " $1 " times"}'
grep '"reason": "\(internal\|tpm-error\|registry-error\)"' <<<"$J" | tail -3 | sed 's/^/       server-side error: /'

echo "== 3. TPM and PCR"
[ -c /dev/tpmrm0 ] && ok "/dev/tpmrm0 exists" || bad "/dev/tpmrm0 does not exist"
P=$(flock /run/keyd/tpm.lock env TPM2TOOLS_TCTI=device:/dev/tpmrm0 tpm2_pcrread sha384:4,12,13 2>&1)
pcr_checks "tpm2_pcrread"

echo "== 4. read-only root and data disk"
st=$(dmsetup status verityroot 2>&1 | awk '{print $NF}')
[ "$st" = V ] && ok "verityroot verification state V (no tampering found)" || bad "verityroot state: $st"
findmnt -no SOURCE,OPTIONS /run/overlay/rootfsbase | grep -q '^/dev/mapper/verityroot .*ro' && ok "root image is mounted read-only on verityroot" || bad "unexpected root image mount: $(findmnt -no SOURCE,OPTIONS /run/overlay/rootfsbase)"
src=$(findmnt -no SOURCE "/var/lib/$PREFIX")
[ "$src" = "/dev/mapper/$PREFIX-data" ] && ok "/var/lib/$PREFIX is on the encrypted data disk" || bad "/var/lib/$PREFIX is not on the encrypted data disk: ${src:-not mounted}"
dmsetup table "$PREFIX-data" 2>/dev/null | awk '{print $3}' | grep -qx crypt && ok "$PREFIX-data is dm-crypt" || bad "$PREFIX-data is not dm-crypt"
nft list table inet "$PREFIX" 2>/dev/null | grep -qE 'ip daddr 169\.254\.169\.254 meta skuid != 0 .*drop' && ok "IMDS guard: access to 169.254.169.254 by non-root is dropped" || bad "no IMDS guard rule in nft table inet $PREFIX"
df -h "/var/lib/$PREFIX" | awk 'NR==2{print "       data disk used "$5" ("$3"/"$2")"}'
free -m | awk '/Mem:/{print "       memory available "$7" MiB of "$2" MiB (writes to the root go to memory)"}'

echo "== 5. network and identity"
T=$(curl -s -m 3 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token)
R=$(curl -s -m 3 -H "X-aws-ec2-metadata-token: $T" http://169.254.169.254/latest/meta-data/placement/region)
role=$(curl -s -m 3 -H "X-aws-ec2-metadata-token: $T" http://169.254.169.254/latest/meta-data/iam/security-credentials/)
[ -n "$role" ] && ok "instance role: $role" || bad "cannot get the instance role credentials"
hosts="kms secretsmanager"; [ "$SCB" = b ] && hosts="$hosts s3"
for h in $hosts; do
  c=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 "https://$h.$R.amazonaws.com/")
  [ "$c" != 000 ] && ok "$h.$R.amazonaws.com  reachable (HTTP ${c})" || bad "$h.$R.amazonaws.com  not reachable"
done

if [ "$SCB" = b ]; then
  echo "== 6. app versions (launcher registry)"
  if [ -f /run/keyd/registry.json ]; then
    while read -r u a v h; do
      [ -n "$u" ] || continue
      s=$(systemctl is-active "$u" 2>&1)
      [ "$s" = active ] && ok "$a ${v} (${u}, sha256 ${h:0:12}...)" || bad "$a $v is registered, but $u is $s"
    done < <(python3 -c 'import json; [print(k, v["app"], v["version"], v["sha256"]) for k, v in json.load(open("/run/keyd/registry.json"))["units"].items()]' 2>/dev/null)
    journalctl -u "$PREFIX-launcher" -b -o cat --no-pager 2>/dev/null | grep '"event": "deploy"' | grep '"result": "deny"' | tail -3 | sed 's/^/       launcher refused: /'
  else bad "no /run/keyd/registry.json (the launcher deployed no app)"; fi
fi
result
