#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# tests/lp-biz-selftest.sh - offline test of lp/biz/release.sh, lp/biz/seal.sh, lp/biz/node-health.sh (and the lp/90-cleanup.sh
# not-found / tag-index handling). No AWS: the AWS CLI is tests/stub/aws (fixtures + jmespath) behind a wrapper that keeps
# S3 objects in a local directory and swaps the ASG fixtures when an instance is terminated; cosign and the SSM helper
# are stubs. Everything runs in a copy of the repository in a temp dir.
#   bash tests/lp-biz-selftest.sh            prints PASS/FAIL per case; exit 1 on any failure (KEEP=1 keeps the temp dir)
set -u
SRC="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; [ -n "${KEEP:-}" ] && echo "temp dir kept: $T" || trap 'rm -rf "$T"' EXIT
R="$T/repo"; FX="$T/fx"; BIN="$T/bin"; S3="$T/s3"; mkdir -p "$R" "$FX" "$BIN" "$S3"
# copy of the repository: the git-tracked files; outside a git work tree (e.g. the unpacked delivery zip) every file
# except local state and real ids (.git .state lp/lp.env config.env lp/policy/rendered *.raw)
if [ "$(git -C "$SRC" rev-parse --show-toplevel 2>/dev/null)" = "$(cd "$SRC" && pwd -P)" ]; then
  (cd "$SRC" && git ls-files -co --exclude-standard -z | xargs -0 tar cf - 2>/dev/null) | (cd "$R" && tar xf -)
else
  (cd "$SRC" && find . -type f ! -path './.git/*' ! -path './.state/*' ! -path './lp/lp.env' ! -path './config.env' \
     ! -path './lp/policy/rendered/*' ! -name '*.raw' -print0 | xargs -0 tar cf - 2>/dev/null) | (cd "$R" && tar xf -)
fi
cp "$SRC/tests/stub/aws" "$BIN/aws-stub"; chmod +x "$BIN/aws-stub"
# ---- aws wrapper: s3 cp / s3api head-object / list-objects-v2 on $S3/<bucket>/<key>; terminate swaps the ASG fixtures
cat > "$BIN/aws" <<'EOS'
#!/bin/bash
D="$AWS_STUB_DIR"; S3="$S3ROOT"
loc() { local u="${1#s3://}"; echo "$S3/$u"; }
if [ "${1:-} ${2:-}" = "kms encrypt" ]; then   # keep the plaintext bytes KMS would get ($D/kms-plaintext.last)
  prev=""; for x in "$@"; do [ "$prev" = --plaintext ] && cp "${x#fileb://}" "$D/kms-plaintext.last"; prev="$x"; done
fi
case "${1:-} ${2:-}" in
  "s3 cp")
    shift 2; a=()
    while [ $# -gt 0 ]; do case "$1" in --only-show-errors) shift ;; --content-type) shift 2 ;; *) a+=("$1"); shift ;; esac; done
    src="${a[0]}"; dst="${a[1]}"; echo "s3 cp $src $dst" >> "$D/calls.log"
    if [[ "$src" == s3://* ]]; then f=$(loc "$src")
      [ -f "$f" ] || { echo "fatal error: An error occurred (404) when calling the HeadObject operation: Key \"${src#s3://*/}\" does not exist" >&2; exit 1; }
      cp "$f" "$dst"
    else t=$(loc "$dst"); case "$t" in */) t="$t$(basename "$src")" ;; esac
      if [ -n "${AWS_FAIL_PUT:-}" ] && [[ "$t" == *"$AWS_FAIL_PUT" ]]; then echo "upload failed: simulated crash" >&2; exit 1; fi
      mkdir -p "$(dirname "$t")"; cp "$src" "$t"; fi
    exit 0 ;;
  "s3api head-object")
    b=""; k=""; shift 2; while [ $# -gt 0 ]; do case "$1" in --bucket) b="$2"; shift 2 ;; --key) k="$2"; shift 2 ;; *) shift ;; esac; done
    echo "s3api head-object --key=$k" >> "$D/calls.log"
    [ -f "$S3/$b/$k" ] || { printf '\nAn error occurred (404) when calling the HeadObject operation: Not Found\n' >&2; exit 254; }
    wc -c < "$S3/$b/$k" | tr -d ' '; exit 0 ;;
  "s3api list-objects-v2")
    b=""; p=""; shift 2; while [ $# -gt 0 ]; do case "$1" in --bucket) b="$2"; shift 2 ;; --prefix) p="$2"; shift 2 ;; *) shift ;; esac; done
    (cd "$S3/$b" 2>/dev/null && find "$p" -type f 2>/dev/null | sort | tr '\n' '\t'); echo; exit 0 ;;
  "autoscaling terminate-instance-in-auto-scaling-group")
    echo "autoscaling terminate-instance-in-auto-scaling-group $*" >> "$D/calls.log"
    [ ! -f "$D/on-terminate.sh" ] || bash "$D/on-terminate.sh" "$@"
    echo "Terminating EC2 instance"; exit 0 ;;
esac
exec "$(dirname "$0")/aws-stub" "$@"
EOS
chmod +x "$BIN/aws"
# ---- cosign stub: the "signature" is sha256(manifest) (verify-blob recomputes it); public-key prints the reference key
cat > "$BIN/cosign" <<EOS
#!/bin/bash
sha() { shasum -a 256 "\$1" | cut -d' ' -f1; }
case "\$1" in
  public-key) cat "$T/cosign.pub" ;;
  sign-blob) out=""; f=""; shift; while [ \$# -gt 0 ]; do case "\$1" in --output-signature) out="\$2"; shift 2 ;; --key) shift 2 ;; --*) shift ;; *) f="\$1"; shift ;; esac; done
             if [ -n "\${COSIGN_BADSIG:-}" ]; then echo "SIG:bad" > "\$out"; else echo "SIG:\$(sha "\$f")" > "\$out"; fi ;;
  verify-blob) sig=""; f=""; shift; while [ \$# -gt 0 ]; do case "\$1" in --signature|--key) [ "\$1" = --signature ] && sig="\$2"; shift 2 ;; --*) shift ;; *) f="\$1"; shift ;; esac; done
             [ "\$(cat "\$sig")" = "SIG:\$(sha "\$f")" ] && { echo "Verified OK"; exit 0; }; echo "invalid signature" >&2; exit 1 ;;
  *) echo "cosign stub: \$*" >&2; exit 1 ;;
esac
EOS
chmod +x "$BIN/cosign"
# ---- SSM helper stub: records the script, prints $FX/remote.txt as the instance's stdout
printf '#!/bin/sh\necho "ss $1" >> "%s/calls.log"\ncp "$2" "%s/ss-last.sh"\necho "ssm-run: status Success"\necho "---- stdout"\ncat "%s/remote.txt"\n' "$FX" "$FX" "$FX" > "$BIN/ss-stub"
chmod +x "$BIN/ss-stub"
export PATH="$BIN:$PATH" AWS_STUB_DIR="$FX" S3ROOT="$S3" SS="$BIN/ss-stub" RETRY_DENIED_N=1
echo "-----BEGIN PUBLIC KEY-----stub-----END PUBLIC KEY-----" > "$T/cosign.pub"
fails=0; n=0
pass() { n=$((n + 1)); echo "PASS: $1"; }
fail() { n=$((n + 1)); echo "FAIL: $1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1"; echo "  expected: $3"; echo "  got:      $2"; [ -z "${DEBUG:-}" ] || sed 's/^/  | /' <<<"${o:-}" | tail -n 15; fi; }
has() { grep -qE -- "$2" <<<"$1"; }   # has <text> <ERE>

P=nitrotpmec2; PU=NITROTPMEC2; A=123456789012; REG=ap-northeast-1; VPC=vpc-xxxxxxxxxxxxxxxxx; BKT="$P-$A-$REG"
SIGNARN="arn:aws:kms:$REG:$A:key/sign-1"; KEYARN="arn:aws:kms:$REG:$A:key/rel-b"; KEYA="arn:aws:kms:$REG:$A:key/rel-a"
Z=$(printf '0%.0s' $(seq 1 96)); P4A=$(printf 'a%.0s' $(seq 1 96)); P4C=$(printf 'c%.0s' $(seq 1 96))
tagsP='[{"Key":"Project","Value":"'$P'"}]'
lpenv() {   # lpenv [SCHEME] [ENABLE_SSM]
  cat > "$R/lp/lp.env" <<EOF
PREFIX=$P
REGION=$REG
ACCOUNT=$A
VPC=$VPC
SUBNETS="subnet-xxxxxxxx subnet-yyyyyyyy"
BUILDER_SUBNET=subnet-xxxxxxxx
SCHEME=${1:-b}
ENABLE_SSM=${2:-false}
APPS="wallet web trade-svc"
EOF
}
st() { printf '%s=%q\n' "$1" "$2" >> "$R/.state/state.env"; }
state() {   # deployed scheme B state (prod ami-0aaa and lab ami-0ccc recorded)
  rm -rf "$R/.state"; mkdir -p "$R/.state"; cp "$T/cosign.pub" "$R/.state/cosign.pub"
  st B_BUCKET "$BKT"; st SIGN_KEY_ARN "$SIGNARN"; st B_RELEASE_KEY_ARN "$KEYARN"; st A_RELEASE_KEY_ARN "$KEYA"
  st B_PROD_AMI ami-0aaa; st B_PROD_PCR4 "$P4A"; st LP_IMG_ami_0aaa "prod snap-0aaa $P4A"
  st B_LAB_AMI ami-0ccc; st B_LAB_PCR4 "$P4C"; st LP_IMG_ami_0ccc "lab snap-0ccc $P4C"
  st B_APPS "wallet web trade-svc"; st B_ASG "$P-b-asg"
}
fx() { printf '%s\n' "$2" > "$FX/$1.json"; }
# asg_fx <iid> <ami> <profile> <lifecycle>: the ASG lists one instance
asg_fx() {
  fx autoscaling.describe-auto-scaling-groups '[{"match":{},"out":{"AutoScalingGroups":[{"AutoScalingGroupName":"'$P'-b-asg","Tags":'"$tagsP"',"LaunchTemplate":{"LaunchTemplateId":"lt-1","Version":"3"},"Instances":[{"InstanceId":"'$1'","LifecycleState":"'${4:-InService}'"}]}]}}]'
  fx ec2.describe-instances '[{"match":{},"out":{"Reservations":[{"Instances":[{"InstanceId":"'$1'","ImageId":"'$2'","InstanceType":"m8a.large","IamInstanceProfile":{"Arn":"arn:aws:iam::'$A':instance-profile/'$3'"},"State":{"Name":"running"}}]}]}}]'
}
# asg_fxn <iid>:<ami>:<profile>[:<lifecycle>]...: the ASG lists these instances (none: an empty ASG)
asg_fxn() {
  local ins="" res="" x id am pr ls
  for x in "$@"; do IFS=: read -r id am pr ls <<<"$x"
    ins="$ins${ins:+,}{\"InstanceId\":\"$id\",\"LifecycleState\":\"${ls:-InService}\"}"
    res="$res${res:+,}{\"InstanceId\":\"$id\",\"ImageId\":\"$am\",\"InstanceType\":\"m8a.large\",\"IamInstanceProfile\":{\"Arn\":\"arn:aws:iam::$A:instance-profile/$pr\"},\"State\":{\"Name\":\"running\"}}"
  done
  fx autoscaling.describe-auto-scaling-groups '[{"match":{},"out":{"AutoScalingGroups":[{"AutoScalingGroupName":"'$P'-b-asg","Tags":'"$tagsP"',"LaunchTemplate":{"LaunchTemplateId":"lt-1","Version":"3"},"Instances":['"$ins"']}]}}]'
  fx ec2.describe-instances '[{"match":{},"out":{"Reservations":[{"Instances":['"$res"']}]}}]'
}
# console sample in the format of <P>-evidence (journal+console prefix "[ts] <unit>[pid]: "), one boot
# mkconsole <file> [knobs as VAR=value: APPV (trade-svc version in the registry), ACT (trade-svc state), KEYD (allow line
#   for trade-svc: yes|no), P4 (PCR4 hex), CUT (yes: PCR4 line cut by another console line), OLD (yes: image without the
#   per-app keyd line), DENY (yes: launcher deny line for web), END (no: block not complete), SEQ (begin line seq=),
#   LAST (per-app keyd lines for trade-svc: none|allow|deny), RST (restarts of app-trade-svc.service)]
mkconsole() {
  local f="$1" APPV=1.0.0 ACT=active/running KEYD=yes P4=$P4A CUT=no OLD=no DENY=no END=yes SEQ="" LAST=none RST="" kv; shift
  for kv in "$@"; do local "${kv%%=*}=${kv#*=}"; done
  e() { printf '[   39.7%02d] %s-evidence[19251]: %s-EVIDENCE %s\n' "$RANDOM" "$P" "$PU" "$1"; }
  {
    printf '[   38.52] python3[3100]: {"event": "deploy", "app": "wallet", "result": "allow", "unit": "app-wallet.service", "version": "1.0.0", "sha256": "%s"}\n' "$(printf '1%.0s' $(seq 1 64))"
    if [ "$DENY" = yes ]; then printf '[   38.60] python3[3100]: {"event": "deploy", "app": "web", "result": "deny", "reason": "bad-signature", "detail": "x"}\n'
    else printf '[   38.60] python3[3100]: {"event": "deploy", "app": "web", "result": "allow", "unit": "app-web.service", "version": "1.0.0", "sha256": "%s"}\n' "$(printf '2%.0s' $(seq 1 64))"; fi
    printf '[   38.70] python3[3100]: {"event": "deploy", "app": "trade-svc", "result": "allow", "unit": "app-trade-svc.service", "version": "%s", "sha256": "%s"}\n' "$APPV" "$(printf '3%.0s' $(seq 1 64))"
    printf '[   39.29] demo-app[3104]: {"event": "demo", "secret": "wallet", "version": "1", "status": 200, "sha256": "x", "len": 65}\n'
    e "begin 2026-10-30T00:00:00Z boot_id=5558de23${SEQ:+ seq=$SEQ}"; e "build-info:"; e "git=abc1234 scheme=b profile=prod"
    e "cosign_pub_sha256=$(shasum -a 256 "$T/cosign.pub" | cut -d' ' -f1)"
    e "cmdline:  console=ttyS0 rd.shell=0 root=overlay:MAPPER=verityroot"
    e "tpm2_pcrread sha384:0,4,7,12,13"; e "  sha384:"; e "    0 : 0x$(printf '6%.0s' $(seq 1 96))"
    if [ "$CUT" = yes ]; then printf '[   39.73] %s-evidence[19251]: %s-EVIDENCE     4 : 0x%s[   39.86] audit: type=1131 audit(1792611883.542:211): pid=1 uid=0\n' "$P" "$PU" "$(tr a-f A-F <<<"${P4:0:60}")"
    else e "    4 : 0x$(tr a-f A-F <<<"$P4")"; fi
    e "    7 : 0x$(printf '9%.0s' $(seq 1 96))"; e "    12: 0x$Z"; e "    13: 0x$Z"
    e "findmnt /"; e "TARGET SOURCE           FSTYPE  OPTIONS"
    e "/      OverlayOS_rootfs overlay rw,relatime,seclabel,lowerdir=/run/overlay/rootfsbase,upperdir=/run/overlay/overlayfs/rw"
    e "findmnt /var/lib/$P"; e "TARGET          SOURCE                  FSTYPE OPTIONS"
    e "/var/lib/$P /dev/mapper/$P-data xfs    rw,nosuid,nodev,noatime"
    e "dmsetup table"; e "$P-data: 0 41943040 crypt (crypt parameters not printed)"
    e "verityroot: 0 2553520 verity 1 259:3 259:3 4096 4096 319190 319191 sha256 4b20 e4b4 1 panic_on_corruption"
    e "is-active $P-imds-guard: active"; e "is-active $P-data-disk: active"; e "is-active keyd: active"
    e "is-active $P-launcher: active"; e "is-active amazon-ssm-agent: inactive"
    e "is-active app-trade-svc.service: $ACT"; e "is-active app-wallet.service: active/running"; e "is-active app-web.service: active/running"
    [ -z "$RST" ] || { e "restarts app-trade-svc.service: $RST"; e "restarts app-wallet.service: 0"; }
    e "systemctl --failed: "; e "keyd socket: srw-rw-rw-. 1 root root 0 Oct 21 19:44 /run/keyd/sock/keyd.sock"
    e "registry:"
    e '{"units": {"app-trade-svc.service": {"app": "trade-svc", "sha256": "'"$(printf '3%.0s' $(seq 1 64))"'", "version": "'"$APPV"'"}, "app-wallet.service": {"app": "wallet", "sha256": "1111", "version": "1.0.0"}}}'
    e "keyd MainPID=2985 status:"; e "CapEff:	0000000000000000"; e "NoNewPrivs:	1"
    e "nft list table inet $P"; e "table inet $P {"; e "		ip daddr 169.254.169.254 meta skuid != 0 counter packets 0 bytes 0 drop"; e "}"
    e "rpm -q openssh-server cloud-init: package openssh-server is not installed package cloud-init is not installed"
    e "keyd journal (last 5):"
    e '{"pid": 3105, "secret": "wallet", "unit": "app-wallet.service", "app": "wallet", "result": "allow", "ts": "x", "ms": 771}'
    if [ "$OLD" = no ]; then
      e "keyd results per app (this boot):"
      [ "$KEYD" = yes ] && e "keyd allow app=trade-svc n=2"
      [ "$KEYD" = yes ] || e "keyd deny app=trade-svc n=3"
      e "keyd allow app=wallet n=1"
      case "$LAST" in
        allow) e "keyd last app=trade-svc result=allow secret=trade-svc.datasource.credential ts=2026-10-30T00:05:00Z" ;;
        deny) e "keyd last app=trade-svc result=deny secret=trade-svc.datasource.credential ts=2026-10-30T00:05:00Z" ;;
      esac
      [ "$LAST" = none ] || e "keyd last-deny app=trade-svc secret=trade-svc.datasource.credential reason=internal ts=2026-10-30T00:01:00Z detail=ClientError(?An error occurred (ResourceNotFoundException) when calling the GetSecretValue operation: Secrets Manager can?t find the specified secret.?)"
    elif [ "$KEYD" = yes ]; then
      e '{"pid": 3107, "secret": "trade-svc.datasource.credential", "unit": "app-trade-svc.service", "app": "trade-svc", "result": "allow", "ts": "x", "ms": 700}'
    fi
    [ "$END" = no ] || e "end"
  } > "$f"
}
console_fx() { fx ec2.get-console-output '[{"match":{},"out":{"Output":'"$(jq -Rs . < "$1")"'}}]'; }
base_fx() {   # sealing + SSM + secrets fixtures (no secret exists)
  fx kms.encrypt '[{"match":{},"out":{"CiphertextBlob":"Y3Q="}}]'
  fx secretsmanager.describe-secret '[{"match":{},"error":"ResourceNotFoundException: Secrets Manager cannot find the specified secret."}]'
  fx secretsmanager.create-secret '[{"match":{},"out":{"ARN":"arn:x"}}]'
  fx secretsmanager.put-secret-value '[{"match":{},"out":{"ARN":"arn:x"}}]'
  fx ssm.describe-instance-information '[{"match":{},"out":{"InstanceInformationList":[{"PingStatus":"Online"}]}}]'
  rm -f "$FX/on-terminate.sh"; : > "$FX/remote.txt"
}
calls() { grep -c -- "$1" "$FX/calls.log" 2>/dev/null || true; }
rel() { : > "$FX/calls.log"; o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash lp/biz/release.sh "$@" 2>&1 </dev/null); rc=$?; }
seal() { : > "$FX/calls.log"; o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash lp/biz/seal.sh "$@" 2>&1 </dev/null); rc=$?; }
cur() { jq -r .manifest "$S3/$BKT/releases/trade-svc/current.json" 2>/dev/null; }
mkdir -p "$T/app/bin"; printf '#!/bin/sh\necho trade\n' > "$T/app/bin/trade-svc"; chmod 755 "$T/app/bin/trade-svc"; echo "a=1" > "$T/app/conf"
printf 'pw-1' > "$T/pw1"; printf 'pw-2' > "$T/pw2"

lpenv; state; base_fx; asg_fx i-0aaa ami-0aaa "$P-b-role"
# ================================================================================ 1. release.sh: arguments (no AWS call)
rel; check "release: no --app -> usage (exit 2)" "$rc $(has "$o" 'usage: lp/biz/release.sh' && echo usage)" "2 usage"
rel --help; check "release --help prints the usage incl. the demo-app secret note" "$rc $(has "$o" 'seal a secret named <app>' && echo note)" "2 note"
rel --app Trade --version 1.0.0 --dir "$T/app" --exec bin/trade-svc; check "release: bad app name refused" "$rc $(has "$o" "lowercase letters" && echo y)" "1 y"
rel --app trade-svc --version 1.0.0 --rollback 0.9; check "release: --version + --rollback refused" "$rc $(has "$o" 'exclude each other' && echo y)" "1 y"
rel --app trade-svc --version 1/2 --dir "$T/app" --exec bin/trade-svc; check "release: bad version refused" "$rc $(has "$o" "version '1/2'" && echo y)" "1 y"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec /bin/sh; check "release: absolute --exec refused" "$rc $(has "$o" 'relative' && echo y)" "1 y"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec ../app/bin/trade-svc; check "release: --exec with .. refused" "$rc $(has "$o" "no '.', '..'" && echo y)" "1 y"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec conf; check "release: non-executable --exec refused" "$rc $(has "$o" 'not an executable file' && echo y)" "1 y"
rel --app trade-svc --version 1.0.0 --exec bin/trade-svc; check "release: new release without --dir refused" "$rc $(has "$o" 'needs --dir' && echo y)" "1 y"
rel --app trade-svc --rollback 1.0.0 --dir "$T/app"; check "release: --rollback with --dir refused" "$rc $(has "$o" 'takes no --dir' && echo y)" "1 y"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc --rollout none --check; check "release: --check with --rollout none refused" "$rc $(has "$o" '--check needs --rollout' && echo y)" "1 y"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc --rollout fast; check "release: unknown --rollout refused" "$rc $(has "$o" "refresh, restart or none" && echo y)" "1 y"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc --reseal; check "release: --reseal without --secret refused" "$rc $(has "$o" 'needs --secret' && echo y)" "1 y"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc --secret 'a/b'; check "release: bad --secret name refused before any AWS call" "$rc $(has "$o" "no '/'" && echo y) $(wc -l < "$FX/calls.log" | tr -d ' ')" "1 y 0"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc --secret "x=$T/nofile"; check "release: --secret with a missing file refused" "$rc $(has "$o" 'not a readable file' && echo y)" "1 y"

# ================================================================================ 2. scheme / SSM / app list (before any write)
lpenv a; rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc
check "release: scheme A refused with the lp/apps + APPS + 10-deploy + seal.sh pointer, no AWS call" \
  "$rc $(has "$o" 'add the app under lp/apps/trade-svc.*APPS.*lp/10-deploy.sh.*lp/biz/seal.sh' && echo y) $(wc -l < "$FX/calls.log" | tr -d ' ')" "1 y 0"
lpenv b false; rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc --rollout restart
check "release: --rollout restart with ENABLE_SSM=false stops (no AWS call)" "$rc $(has "$o" 'needs the lab image \(ENABLE_SSM=true' && echo y) $(wc -l < "$FX/calls.log" | tr -d ' ')" "1 y 0"
rel --app shop --version 1.0.0 --dir "$T/app" --exec bin/trade-svc --rollout none
check "release: app not in B_APPS stops with the APPS + redeploy hint" "$rc $(has "$o" 'add it to APPS in lp.env and run lp/10-deploy.sh' && echo y)" "1 y"
asg_fx i-0old ami-0zzz "$P-b-role"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc
check "release --rollout refresh: ASG not in its deployed state (old AMI) -> stops before anything is uploaded" \
  "$rc $(has "$o" 'not in its deployed state' && echo y) $(calls 's3 cp')" "1 y 0"
asg_fx i-0aaa ami-0aaa "$P-b-role"

# ================================================================================ 3. release / immutable versions / rollback
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc --rollout none
check "release 1.0.0 (--rollout none): DONE release, current.json -> 1.0.0, tarball/manifest/sig uploaded" \
  "$rc $(has "$o" '^DONE +release' && echo rel) $(cur) $(ls "$S3/$BKT/releases/trade-svc" | tr '\n' ' ')" \
  "0 rel releases/trade-svc/trade-svc-1.0.0.manifest.json current.json trade-svc-1.0.0.manifest.json trade-svc-1.0.0.manifest.json.sig trade-svc-1.0.0.tar.gz "
check "release: current.json is uploaded last" "$(grep '^s3 cp .* s3://' "$FX/calls.log" | tail -1 | grep -c 'current.json$')" "1"
up_order() { grep '^s3 cp [^s].* s3://' "$FX/calls.log" | awk '{d = $NF; if (d ~ /\/$/) d = $(NF - 1); print d}' | sed 's|.*/||' | tr '\n' ' '; }
check "(fix1) release: upload order tarball, .sig, manifest, then current.json" "$(up_order)" \
  "trade-svc-1.0.0.tar.gz trade-svc-1.0.0.manifest.json.sig trade-svc-1.0.0.manifest.json current.json "
check "(fix1) first release: DONE current with the history line (was none)" "$(has "$o" '^DONE +current +releases/trade-svc/current.json -> trade-svc 1.0.0 \(was none\)' && echo y)" "y"
SHA1=$(shasum -a 256 "$S3/$BKT/releases/trade-svc/trade-svc-1.0.0.tar.gz" | cut -d' ' -f1)
check "release: the uploaded tarball is the signed sha256" "$(jq -r .sha256 "$S3/$BKT/releases/trade-svc/trade-svc-1.0.0.manifest.json")" "$SHA1"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc --rollout none
check "release 1.0.0 again: SKIP release + current, nothing uploaded" "$rc $(has "$o" '^SKIP +release' && echo rel) $(has "$o" '^SKIP +current' && echo cur) $(grep -c '^s3 cp [^s]' "$FX/calls.log")" "0 rel cur 0"
sleep 1; touch "$T/app/bin/trade-svc" "$T/app/conf"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc --rollout none
check "release 1.0.0 after touching the files (times only): still SKIP (reproducible package)" "$rc $(has "$o" '^SKIP +release' && echo rel)" "0 rel"
echo "a=2" > "$T/app/conf"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc --rollout none
check "release 1.0.0 with changed content: stops (versions are immutable), nothing uploaded" "$rc $(has "$o" 'Versions are immutable' && echo y) $(grep -c '^s3 cp [^s]' "$FX/calls.log") $(cur)" "1 y 0 releases/trade-svc/trade-svc-1.0.0.manifest.json"
echo "a=1" > "$T/app/conf"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc --rollout none
check "content restored: SKIP again" "$rc $(has "$o" '^SKIP +release' && echo rel)" "0 rel"
cp "$T/app/bin/trade-svc" "$T/app/bin/trade-svc2"
rel --app trade-svc --version 1.0.0 --dir "$T/app" --exec bin/trade-svc2 --rollout none
check "same version, other --exec: stops (immutable)" "$rc $(has "$o" 'Versions are immutable' && echo y)" "1 y"
rm "$T/app/bin/trade-svc2"
echo "a=2" > "$T/app/conf"
rel --app trade-svc --version 1.0.1 --dir "$T/app" --exec bin/trade-svc --rollout none
check "release 1.0.1: current.json -> 1.0.1" "$rc $(cur)" "0 releases/trade-svc/trade-svc-1.0.1.manifest.json"
check "(fix1) release 1.0.1: history line (was 1.0.0)" "$(has "$o" '^DONE +current .*\(was releases/trade-svc/trade-svc-1.0.0.manifest.json\)' && echo y)" "y"
rel --app trade-svc --rollback 1.0.0 --rollout none
check "rollback 1.0.0: verified, current.json -> 1.0.0, nothing else uploaded" "$rc $(has "$o" '^OK +rollback .*verified' && echo ok) $(cur) $(grep -c '^s3 cp [^s].*s3://' "$FX/calls.log")" "0 ok releases/trade-svc/trade-svc-1.0.0.manifest.json 1"
rel --app trade-svc --rollback 1.0.0 --rollout none
check "rollback 1.0.0 again: SKIP current" "$rc $(has "$o" '^SKIP +current' && echo y)" "0 y"
rel --app trade-svc --rollback 9.9 --rollout none
check "rollback to a version never released: stops, lists the released versions" "$rc $(has "$o" 'does not exist.*released versions: 1.0.0 1.0.1' && echo y)" "1 y"
cp "$S3/$BKT/releases/trade-svc/trade-svc-1.0.1.tar.gz" "$T/t.bak"; echo junk >> "$S3/$BKT/releases/trade-svc/trade-svc-1.0.1.tar.gz"
rel --app trade-svc --rollback 1.0.1 --rollout none
check "rollback to a version whose tarball was replaced: stops (sha256 != signed), current unchanged" "$rc $(has "$o" 'tarball sha256 .* != signed' && echo y) $(cur)" "1 y releases/trade-svc/trade-svc-1.0.0.manifest.json"
cp "$T/t.bak" "$S3/$BKT/releases/trade-svc/trade-svc-1.0.1.tar.gz"
cp "$S3/$BKT/releases/trade-svc/trade-svc-1.0.1.manifest.json.sig" "$T/s.bak"; echo "SIG:bad" > "$S3/$BKT/releases/trade-svc/trade-svc-1.0.1.manifest.json.sig"
rel --app trade-svc --rollback 1.0.1 --rollout none
check "rollback to a version with a bad signature: stops, current unchanged" "$rc $(has "$o" 'does not verify with .state/cosign.pub' && echo y) $(cur)" "1 y releases/trade-svc/trade-svc-1.0.0.manifest.json"
cp "$T/s.bak" "$S3/$BKT/releases/trade-svc/trade-svc-1.0.1.manifest.json.sig"
rel --app trade-svc --version 1.0.1 --dir "$T/app" --exec bin/trade-svc --rollout none
check "release 1.0.1 again after the rollback: SKIP release, current.json back to 1.0.1 (DONE current)" "$rc $(has "$o" '^SKIP +release' && echo r) $(has "$o" '^DONE +current' && echo c) $(cur)" "0 r c releases/trade-svc/trade-svc-1.0.1.manifest.json"
# (fix1) the new release is verified locally BEFORE anything is uploaded; current.json moves only after a complete upload
export COSIGN_BADSIG=1
rel --app trade-svc --version 2.0.0 --dir "$T/app" --exec bin/trade-svc --rollout none
unset COSIGN_BADSIG
check "(fix1) new release whose signature does not verify: stops before any upload, current.json unchanged" \
  "$rc $(has "$o" 'new signature of trade-svc 2.0.0 does not verify with .state/cosign.pub.*nothing uploaded' && echo y) $(grep -c '^s3 cp [^s].*s3://' "$FX/calls.log") $(find "$S3/$BKT/releases/trade-svc" -name '*2.0.0*' | wc -l | tr -d ' ') $(cur)" \
  "1 y 0 0 releases/trade-svc/trade-svc-1.0.1.manifest.json"
export AWS_FAIL_PUT=trade-svc-1.1.0.manifest.json
rel --app trade-svc --version 1.1.0 --dir "$T/app" --exec bin/trade-svc --rollout none
unset AWS_FAIL_PUT
check "(fix1) crash after tarball + .sig (manifest upload fails): stops, no manifest, current.json unchanged" \
  "$rc $(cd "$S3/$BKT/releases/trade-svc" && find . -name '*1.1.0*' | sed 's|^\./||' | sort | tr '\n' ' ')$(cur)" \
  "1 trade-svc-1.1.0.manifest.json.sig trade-svc-1.1.0.tar.gz releases/trade-svc/trade-svc-1.0.1.manifest.json"
rel --app trade-svc --version 1.1.0 --dir "$T/app" --exec bin/trade-svc --rollout none
check "(fix1) re-run after that crash: DONE release (signature + sha verified), current.json -> 1.1.0 (was 1.0.1)" \
  "$rc $(has "$o" '^DONE +release .*verified, uploaded' && echo r) $(has "$o" '^DONE +current .*\(was releases/trade-svc/trade-svc-1.0.1.manifest.json\)' && echo c) $(cur) $(jq -r .sha256 "$S3/$BKT/releases/trade-svc/trade-svc-1.1.0.manifest.json" | grep -c "$(shasum -a 256 "$S3/$BKT/releases/trade-svc/trade-svc-1.1.0.tar.gz" | cut -d' ' -f1)")" \
  "0 r c releases/trade-svc/trade-svc-1.1.0.manifest.json 1"
# (fix 4c) malformed current.json: a clear FAIL line, nothing written
cp "$S3/$BKT/releases/trade-svc/current.json" "$T/cur.bak"; echo 'not json' > "$S3/$BKT/releases/trade-svc/current.json"
rel --app trade-svc --rollback 1.0.1 --rollout none
check "(fix4c) malformed current.json: FAIL line naming it, exit 1, current.json untouched" \
  "$rc $(has "$o" 'FAIL: s3://.*/releases/trade-svc/current.json is malformed .*not json' && echo y) $(cat "$S3/$BKT/releases/trade-svc/current.json")" "1 y not json"
echo '{"other":1}' > "$S3/$BKT/releases/trade-svc/current.json"
rel --app trade-svc --version 1.1.0 --dir "$T/app" --exec bin/trade-svc --rollout none
check "(fix4c) current.json without a manifest string: FAIL line, exit 1" "$rc $(has "$o" 'current.json is malformed' && echo y)" "1 y"
cp "$T/cur.bak" "$S3/$BKT/releases/trade-svc/current.json"

# ================================================================================ 4. rollout refresh (+ --check on the console)
mkconsole "$T/con-ok.txt" APPV=1.0.2; console_fx "$T/con-ok.txt"
{ declare -f fx asg_fx; echo "P=$P; A=$A; tagsP='$tagsP'; FX=$FX; asg_fx i-0new ami-0aaa $P-b-role"; } > "$FX/on-terminate.sh"
rel --app trade-svc --version 1.0.2 --dir "$T/app" --exec bin/trade-svc --check
check "refresh --check: terminate i-0aaa without decrement, replacement i-0new, check passes" \
  "$rc $(calls 'terminate-instance-in-auto-scaling-group.*--instance-id i-0aaa --no-should-decrement-desired-capacity') $(has "$o" '^DONE +rollout +refresh: instance\(s\) i-0aaa replaced by i-0new \(launch template unchanged\) in [0-9]+s' && echo roll) $(grep -cE '^OK +check' <<<"$o") $(has "$o" 'check passed' && echo passed)" \
  "0 1 roll 3 passed"
check "refresh: no launch template / ASG update / instance refresh call" "$(grep -cE 'create-launch-template-version|update-auto-scaling-group|start-instance-refresh' "$FX/calls.log")" "0"
asg_fx i-0aaa ami-0aaa "$P-b-role"; mkconsole "$T/con-nokeyd.txt" APPV=1.0.2 KEYD=no; console_fx "$T/con-nokeyd.txt"
rel --app trade-svc --version 1.0.2 --dir "$T/app" --exec bin/trade-svc --check
check "refresh --check without a keyd allow for the app: FAIL check, exit 1" "$rc $(has "$o" '^FAIL +check .*no keyd allow for app trade-svc' && echo y)" "1 y"
asg_fx i-0aaa ami-0aaa "$P-b-role"; mkconsole "$T/con-old.txt" APPV=1.0.1 ACT=failed/failed; console_fx "$T/con-old.txt"
rel --app trade-svc --version 1.0.2 --dir "$T/app" --exec bin/trade-svc --check
check "refresh --check: registry shows another version + app failed -> 2 FAIL lines" "$rc $(grep -cE '^FAIL +check' <<<"$o")" "1 2"
asg_fx i-0aaa ami-0aaa "$P-b-role"; mkconsole "$T/con-old5.txt" APPV=1.0.2 OLD=yes; console_fx "$T/con-old5.txt"
rel --app trade-svc --version 1.0.2 --dir "$T/app" --exec bin/trade-svc --check
check "refresh --check on an image without the per-app keyd line: falls back to the last 5 keyd lines" "$rc $(has "$o" 'keyd allow for app trade-svc this boot \(n=1\)' && echo y)" "0 y"
# (fix 4a) two instances: replaced one after the other, each checked before the next is touched
mkconsole "$T/con-ok.txt" APPV=1.0.2; console_fx "$T/con-ok.txt"
asg_fxn "i-0a1:ami-0aaa:$P-b-role" "i-0a2:ami-0aaa:$P-b-role"
{ declare -f fx asg_fxn; echo "P=$P; A=$A; tagsP='$tagsP'; FX=$FX"; cat <<EOF
case " \$* " in
  *" i-0a1 "*) asg_fxn i-0n1:ami-0aaa:$P-b-role i-0a2:ami-0aaa:$P-b-role ;;
  *" i-0a2 "*) asg_fxn i-0n1:ami-0aaa:$P-b-role i-0n2:ami-0aaa:$P-b-role ;;
esac
EOF
} > "$FX/on-terminate.sh"
rel --app trade-svc --version 1.0.2 --dir "$T/app" --exec bin/trade-svc --check
l_chk1=$(grep -nE '^OK +check +i-0n1:' <<<"$o" | head -1 | cut -d: -f1); l_term2=$(grep -n 'terminated i-0a2' <<<"$o" | head -1 | cut -d: -f1)
check "(fix4a) 2-instance refresh --check: i-0a1 -> i-0n1, i-0a2 -> i-0n2, 6 OK checks, i-0n1 checked before i-0a2 is terminated" \
  "$rc $(calls 'instance-id i-0a1 ') $(calls 'instance-id i-0a2 ') $(has "$o" 'replaced by i-0n1 i-0n2' && echo roll) $(grep -cE '^OK +check' <<<"$o") $([ -n "$l_chk1" ] && [ -n "$l_term2" ] && [ "$l_chk1" -lt "$l_term2" ] && echo ordered)" \
  "0 1 1 roll 6 ordered"
mkconsole "$T/con-nokeyd.txt" APPV=1.0.2 KEYD=no; console_fx "$T/con-nokeyd.txt"
asg_fxn "i-0a1:ami-0aaa:$P-b-role" "i-0a2:ami-0aaa:$P-b-role"
rel --app trade-svc --version 1.0.2 --dir "$T/app" --exec bin/trade-svc --check
check "(fix4a) 2-instance refresh --check failing on the first replacement: stops, i-0a2 never terminated" \
  "$rc $(calls 'instance-id i-0a1 ') $(calls 'instance-id i-0a2 ') $(has "$o" 'check FAILED on i-0n1 .*rollout stopped, not replaced: i-0a2' && echo stop)" "1 1 0 stop"
# an instance already Pending before the rollout is not taken as the replacement
asg_fxn "i-0aaa:ami-0aaa:$P-b-role" "i-0pend:ami-0aaa:$P-b-role:Pending"
{ declare -f fx asg_fxn; echo "P=$P; A=$A; tagsP='$tagsP'; FX=$FX; asg_fxn i-0new:ami-0aaa:$P-b-role i-0pend:ami-0aaa:$P-b-role"; } > "$FX/on-terminate.sh"
rel --app trade-svc --version 1.0.2 --dir "$T/app" --exec bin/trade-svc
check "(fix4a) refresh: the instance that was Pending before (i-0pend) is not the replacement of i-0aaa (i-0new is)" \
  "$rc $(has "$o" 'i-0aaa replaced by i-0new ' && echo y)" "0 y"
asg_fxn
rel --app trade-svc --version 1.0.2 --dir "$T/app" --exec bin/trade-svc
check "(fix4a) refresh on an empty ASG: stops before anything is published, nothing terminated" \
  "$rc $(has "$o" 'not in its deployed state' && echo y) $(grep -c '^s3 cp [^s].*s3://' "$FX/calls.log") $(calls terminate-instance)" "1 y 0 0"
rm -f "$FX/on-terminate.sh"; asg_fx i-0aaa ami-0aaa "$P-b-role"

# ================================================================================ 5. rollout restart (SSM)
lpenv b true; asg_fx i-0lab ami-0ccc "$P-b-lab-role"
cat > "$FX/remote.txt" <<EOF
LP_RC 0
LP_MS 4100
LP_DEPLOY {"event": "deploy", "app": "trade-svc", "result": "allow", "unit": "app-trade-svc.service", "version": "1.0.2", "sha256": "x"}
LP_ACTIVE active
LP_REGISTRY {"units": {"app-trade-svc.service": {"app": "trade-svc", "sha256": "x", "version": "1.0.2"}}}
LP_KEYD {"pid": 9, "secret": "trade-svc.datasource.credential", "unit": "app-trade-svc.service", "app": "trade-svc", "result": "allow", "ts": "x", "ms": 700}
EOF
rel --app trade-svc --version 1.0.2 --dir "$T/app" --exec bin/trade-svc --rollout restart --check
check "restart --check: SSM script restarts $P-launcher on i-0lab, 4 checks OK, no terminate" \
  "$rc $(grep -c "systemctl restart $P-launcher" "$FX/ss-last.sh") $(calls '^ss i-0lab') $(grep -cE '^OK +check' <<<"$o") $(calls terminate-instance) $(has "$o" 'restart: .* in [0-9]+s' && echo t)" "0 1 1 4 0 t"
sed -i.bak 's/"result": "allow", "unit": "app-trade-svc.service", "version": "1.0.2"/"result": "deny", "reason": "bad-signature", "detail": "x"/; s/^LP_ACTIVE active/LP_ACTIVE inactive/; s/^LP_RC 0/LP_RC 1/' "$FX/remote.txt"
rel --app trade-svc --version 1.0.2 --dir "$T/app" --exec bin/trade-svc --rollout restart --check
check "restart --check: launcher exit 1 (WARN with the refused app) + deny + app inactive -> FAIL, exit 1" "$rc $(has "$o" '^WARN +rollout .*refused: trade-svc bad-signature' && echo w) $(has "$o" "launcher result for trade-svc after the restart: 'deny" && echo d) $(has "$o" 'app-trade-svc.service .inactive' && echo i)" "1 w d i"
fx ssm.describe-instance-information '[{"match":{},"out":{"InstanceInformationList":[]}}]'
rel --app trade-svc --version 1.0.2 --dir "$T/app" --exec bin/trade-svc --rollout restart
check "restart: instance not SSM Online -> stops before anything is published" "$rc $(has "$o" 'not SSM Online' && echo y) $(grep -c '^s3 cp' "$FX/calls.log")" "1 y 0"
base_fx; lpenv b false; asg_fx i-0aaa ami-0aaa "$P-b-role"

# ================================================================================ 6. seal.sh
seal --app trade-svc --secret datasource.credential
check "seal: no terminal and no file -> refused" "$rc $(has "$o" 'no terminal to ask for the value; use --secret datasource.credential=<file>' && echo y) $(calls 'kms encrypt')" "1 y 0"
for bad in 'a/b' '.x' 'x..y' "$(printf 'x%.0s' $(seq 1 129))" ''; do
  seal --app trade-svc --secret "$bad=$T/pw1"
  check "seal: name '${bad:0:12}' refused (name rule), no AWS call" "$rc $(wc -l < "$FX/calls.log" | tr -d ' ')" "1 0"
done
seal --app trade-svc --secret "x=$T/pw1" --secret "x=$T/pw2"; check "seal: same name twice refused" "$rc $(has "$o" 'given twice' && echo y)" "1 y"
head -c 4097 /dev/zero | tr '\0' x > "$T/big"; seal --app trade-svc --secret "x=$T/big"; check "seal: value > 4096 bytes refused" "$rc $(has "$o" '4097 bytes' && echo y)" "1 y"
: > "$T/empty"; seal --app trade-svc --secret "x=$T/empty"; check "seal: empty file refused" "$rc" "1"
seal --app trade-svc --secret "trade-svc.datasource.credential=$T/pw1" --secret "redis.credential=$T/pw2"
check "seal: 2 new secrets sealed (create-secret $P/b-<name>, app context), recorded" \
  "$rc $(calls "create-secret .*--name=$P/b-trade-svc.datasource.credential") $(calls "create-secret .*--name=$P/b-redis.credential") $(calls 'kms encrypt .*--encryption-context=app=trade-svc') $(has "$o" 'seal: 2 sealed, 0 skipped' && echo s) $(cat "$R/.state/sealed-b.list" | tr '\n' ',')" \
  "0 1 1 2 s trade-svc.datasource.credential trade-svc,redis.credential trade-svc,"
check "(fix4b) seal: no hash (prefix) of the plaintext in the output" "$(grep -ciE 'sha256|[0-9a-f]{12}\.\.\.' <<<"$o")" "0"
# no release key yet (deployment from zero, seal before the first deploy) -> clear stop, no AWS call
cp "$R/.state/state.env" "$T/st.seal"; grep -v '^B_RELEASE_KEY_ARN=' "$T/st.seal" > "$R/.state/state.env"
seal --app trade-svc --secret "redis.credential=$T/pw2"
check "seal without the release key -> stops: 'run lp/10-deploy.sh --only release-key first', no AWS call" \
  "$rc $(has "$o" "the release key alias/$P-b-release does not exist yet .*run lp/10-deploy.sh --only release-key first" && echo y) $(wc -l < "$FX/calls.log" | tr -d ' ')" "1 y 0"
cp "$T/st.seal" "$R/.state/state.env"
fx secretsmanager.describe-secret '[{"match":{},"out":{"Name":"x","ARN":"arn:x","Tags":'"$tagsP"'}}]'
seal --app trade-svc --secret "redis.credential=$T/pw2"
check "seal: existing secret -> SKIP, no encrypt / write" "$rc $(has "$o" '^SKIP +secret redis.credential' && echo y) $(calls 'kms encrypt') $(calls 'put-secret-value')" "0 y 0 0"
seal --app trade-svc --secret "redis.credential=$T/pw2" --reseal
check "seal --reseal: existing secret overwritten (put-secret-value)" "$rc $(calls "put-secret-value .*--secret-id=$P/b-redis.credential") $(calls create-secret)" "0 1 0"
seal --app web --secret "redis.credential=$T/pw2"
check "seal: name sealed for another app (recorded) -> stops without --reseal" "$rc $(has "$o" 'sealed by lp/biz/seal.sh for app trade-svc, not web' && echo y)" "1 y"
fx secretsmanager.describe-secret '[{"match":{},"out":{"Name":"x","DeletedDate":"2026-10-30T00:00:00Z","Tags":'"$tagsP"'}}]'
seal --app trade-svc --secret "redis.credential=$T/pw2"
check "seal: secret scheduled for deletion -> stops" "$rc $(has "$o" 'scheduled for deletion' && echo y)" "1 y"
fx secretsmanager.describe-secret '[{"match":{},"out":{"Name":"x","Tags":[{"Key":"Project","Value":"other"}]}}]'
seal --app trade-svc --secret "redis.credential=$T/pw2" --reseal
check "seal: secret tagged for another project -> stops" "$rc $(has "$o" 'tagged Project=other' && echo y) $(calls put-secret-value)" "1 y 0"
fx secretsmanager.describe-secret '[{"match":{},"error":"AccessDeniedException: User is not authorized; the secret does not exist for you"}]'
seal --app trade-svc --secret "redis.credential=$T/pw2"
check "seal: describe-secret AccessDenied (free text 'does not exist') is an error, not 'absent'" "$rc $(has "$o" 'describe-secret .* failed' && echo y) $(calls create-secret)" "1 y 0"
base_fx
seal --app newapp --secret "k=$T/pw1"
check "seal: app not in the image's app list -> warning, sealed anyway" "$rc $(has "$o" 'WARNING: app newapp is not in' && echo y)" "0 y"
lpenv a; seal --app trade-svc --secret "k=$T/pw1"
check "seal scheme A: secret $P/a-k under the A release key" "$rc $(calls "create-secret .*--name=$P/a-k") $(calls "kms encrypt .*--key-id=$KEYA")" "0 1 1"
lpenv
# terminal input (pty): twice the same value -> sealed; the temporary plaintext under .state/ is gone afterwards
pty_run() {   # pty_run <input1> <input2> <args...>
  python3 - "$@" <<'PY'
import os, pty, sys, time, select, termios
i1, i2, args = sys.argv[1], sys.argv[2], sys.argv[3:]
pid, fd = pty.fork()
if pid == 0:
    if os.environ.get("PTY_RAW"):   # non-canonical input: lines longer than the tty line limit (macOS 1024 bytes)
        a = termios.tcgetattr(0); a[3] &= ~termios.ICANON; a[6][termios.VMIN] = 1; a[6][termios.VTIME] = 0
        termios.tcsetattr(0, termios.TCSANOW, a)
    os.execvp("bash", ["bash", "lp/biz/seal.sh"] + args)
def send(b):
    while b:
        b = b[os.write(fd, b):]
out, sent = b"", 0
while True:
    r, _, _ = select.select([fd], [], [], 10)
    if not r: break
    try: d = os.read(fd, 4096)
    except OSError: break
    if not d: break
    out += d
    if sent == 0 and b"not echoed" in out: time.sleep(0.3); send((i1 + "\n").encode()); sent = 1
    elif sent == 1 and b"again" in out: time.sleep(0.3); send((i2 + "\n").encode()); sent = 2
_, st = os.waitpid(pid, 0)
sys.stdout.write(out.decode(errors="replace"))
sys.exit(os.WEXITSTATUS(st))
PY
}
: > "$FX/calls.log"; o=$(cd "$R" && LP_ENV="$R/lp/lp.env" pty_run 's3cr3t' 's3cr3t' --app trade-svc --secret tty.secret 2>&1); rc=$?
check "seal (terminal): value typed twice -> sealed, not echoed, no plaintext left under .state/" \
  "$rc $(calls "create-secret .*--name=$P/b-tty.secret") $(grep -c 's3cr3t' <<<"$o") $(find "$R/.state" -name '.pt.*' | wc -l | tr -d ' ')" "0 1 0 0"
: > "$FX/calls.log"; o=$(cd "$R" && LP_ENV="$R/lp/lp.env" pty_run 'one' 'two' --app trade-svc --secret tty.secret2 2>&1); rc=$?
check "seal (terminal): two different values -> stops, nothing sealed, no plaintext left" "$rc $(has "$o" 'the two values differ' && echo y) $(calls create-secret) $(find "$R/.state" -name '.pt.*' | wc -l | tr -d ' ')" "1 y 0 0"
rm -f "$FX/kms-plaintext.last"; WS='  s3 c\r3t  '
: > "$FX/calls.log"; o=$(cd "$R" && LP_ENV="$R/lp/lp.env" pty_run "$WS" "$WS" --app trade-svc --secret tty.ws 2>&1); rc=$?
check "(fix2) seal (terminal): leading / trailing spaces and a backslash are kept: KMS gets exactly the typed bytes" \
  "$rc $(calls "create-secret .*--name=$P/b-tty.ws") $(cmp -s "$FX/kms-plaintext.last" <(printf '%s' "$WS") && echo same-bytes)" "0 1 same-bytes"
LONG=$(python3 -c 'print("\u00e9" * 2100, end="")')   # 2100 characters, 4200 bytes in UTF-8
: > "$FX/calls.log"; o=$(cd "$R" && LP_ENV="$R/lp/lp.env" LC_ALL=en_US.UTF-8 PTY_RAW=1 pty_run "$LONG" "$LONG" --app trade-svc --secret tty.long 2>&1); rc=$?
check "(fix2) seal (terminal): 2100 characters = 4200 bytes -> refused (limit in bytes), nothing sealed, no plaintext left" \
  "$rc $(has "$o" '4200 bytes, longer than 4096 bytes' && echo y) $(calls create-secret) $(find "$R/.state" -name '.pt.*' | wc -l | tr -d ' ')" "1 y 0 0"

# ================================================================================ 7. release.sh + --secret (seal.sh from release)
rel --app trade-svc --version 1.0.3 --dir "$T/app" --exec bin/trade-svc --secret "rel.secret=$T/pw1" --rollout none
check "release --secret: release DONE, then seal.sh seals rel.secret for app trade-svc" "$rc $(has "$o" '^DONE +release' && echo r) $(has "$o" '^SEALED +secret rel.secret' && echo s)" "0 r s"

# ================================================================================ 8. node-health.sh
pcrt() { (P="$1"; NH_SOURCE_ONLY=1; source "$R/lp/biz/node-health.sh"; printf '%s|%s|%s' "$(pcr 4)" "$(pcr 12)" "$(pcr 13)"); }
SAMPLE="  sha384:
    0 : 0x$(printf '6%.0s' $(seq 1 96))
    4 : 0x$(tr a-f A-F <<<"$P4C")
    12: 0x$Z
    13: 0x$Z"
check "node-health pcr(): '4 :' and '12:' lines, uppercase -> lowercase without 0x" "$(pcrt "$SAMPLE")" "$P4C|$Z|$Z"
check "node-health pcr(): PCR 0 is not taken for 4 / 12 / 13" "$(pcrt "    0 : 0xAB")" "||"
nh() { : > "$FX/calls.log"; o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash lp/biz/node-health.sh "$@" 2>&1); rc=$?; }
fx ec2.describe-instances '[{"match":{},"out":{"Reservations":[{"Instances":[{"InstanceId":"i-0aaa","ImageId":"ami-0aaa"}]}]}}]'
mkconsole "$T/nh-ok.txt"; console_fx "$T/nh-ok.txt"; nh --console i-0123456789abcdef0
check "node-health --console (prod sample): RESULT: OK, expected PCR4 from .state (AMI), no [FAIL]" \
  "$rc $(tail -1 <<<"$o") $(grep -c '^\[FAIL\]' <<<"$o") $(has "$o" '^\[OK\] +PCR4 matches the expected value' && echo p4) $(has "$o" 'trade-svc 1.0.0' && echo app)" "0 RESULT: OK 0 p4 app"
nh --console i-0123456789abcdef0 "$P4C"; check "node-health --console with another expected PCR4: FAIL" "$rc $(has "$o" '^\[FAIL\] PCR4 differs from the expected value' && echo y)" "1 y"
mkconsole "$T/nh-cut.txt" CUT=yes; console_fx "$T/nh-cut.txt"; nh --console i-0123456789abcdef0
check "node-health --console: PCR4 line cut by another console line -> FAIL (incomplete), not a wrong value" "$rc $(has "$o" '^\[FAIL\] PCR4 incomplete' && echo y)" "1 y"
mkconsole "$T/nh-noend.txt" END=no; console_fx "$T/nh-noend.txt"; nh --console i-0123456789abcdef0
check "node-health --console: no complete evidence block -> FAIL" "$rc $(has "$o" 'evidence block on the console yet' && echo y) $(tail -1 <<<"$o" | grep -c '^RESULT: FAIL')" "1 y 1"
mkconsole "$T/nh-app.txt" ACT=failed/failed DENY=yes; console_fx "$T/nh-app.txt"; nh --console i-0123456789abcdef0
check "node-health --console: failed app unit + launcher deny -> FAIL lines" "$rc $(grep -c '^\[FAIL\] app-trade-svc.service: failed/failed' <<<"$o") $(grep -c '^\[FAIL\] launcher refused to deploy web: bad-signature' <<<"$o")" "1 1 1"
mkconsole "$T/nh-deny.txt" KEYD=no; console_fx "$T/nh-deny.txt"; nh --console i-0123456789abcdef0
check "node-health --console: keyd denies -> WARN, still OK" "$rc $(grep -c '^\[WARN\] there are denies' <<<"$o")" "0 1"
# several blocks (boot print + re-prints) with console noise in between: the LAST complete block counts
mkconsole "$T/nh-b1.txt" P4=$P4C ACT=failed/failed SEQ=1; mkconsole "$T/nh-b2.txt" SEQ=2; mkconsole "$T/nh-b3.txt" P4=$P4C ACT=failed/failed SEQ=3 END=no
{ cat "$T/nh-b1.txt"; for i in $(seq 1 30); do printf '[  100.%02d] app-x[9]: java.lang.IllegalStateException: noise %s\n' "$i" "$i"; done; cat "$T/nh-b2.txt" "$T/nh-b3.txt"; } > "$T/nh-multi.txt"
console_fx "$T/nh-multi.txt"; nh --console i-0123456789abcdef0
check "node-health --console: 3 blocks + noise -> the last COMPLETE one (seq=2, good PCR4, apps active): RESULT: OK" \
  "$rc $(tail -1 <<<"$o") $(grep -c '^\[FAIL\]' <<<"$o") $(has "$o" 'seq=2' && echo seq2) $(has "$o" 'seq=[13]' && echo other)" "0 RESULT: OK 0 seq2 "
mkconsole "$T/nh-first.txt"; console_fx "$T/nh-first.txt"; nh --console i-0123456789abcdef0
check "node-health --console: first-boot block of an older image (no seq=) still accepted" "$rc $(tail -1 <<<"$o")" "0 RESULT: OK"
# per-app last keyd result / last deny reason + restarts in the evidence -> WARN with the seal hint
mkconsole "$T/nh-cust.txt" ACT=activating/auto-restart KEYD=no LAST=deny RST=37 SEQ=4; console_fx "$T/nh-cust.txt"; nh --console i-0123456789abcdef0
check "node-health --console: own app last keyd deny (ResourceNotFoundException) + 37 restarts -> deny reason shown, FAIL with seal + restart hint, restarts WARN" \
  "$(has "$o" 'last deny of trade-svc in this boot: reason=internal secret=trade-svc.datasource.credential .*ResourceNotFoundException' && echo reason) $(has "$o" '^\[FAIL\] the last keyd result of app trade-svc is deny \(internal, secret trade-svc.datasource.credential, Secrets Manager has no '"$P"'/b-trade-svc.datasource.credential \(not sealed yet\)\). If the secret it reads is not sealed yet: lp/biz/seal.sh --app trade-svc --secret trade-svc.datasource.credential, then run systemctl restart app-trade-svc on the instance \(or replace the instance\)' && echo hint) $(has "$o" '^\[WARN\] app-trade-svc.service restarted automatically 37 times since this boot' && echo rst) $(has "$o" 'app-wallet.service restarted automatically' && echo wallet) $(tail -1 <<<"$o")" \
  "reason hint rst  RESULT: FAIL (see the [FAIL] lines above)"
mkconsole "$T/nh-active.txt" LAST=deny RST=12 SEQ=5; console_fx "$T/nh-active.txt"; nh --console i-0123456789abcdef0
check "node-health --console: crash loop caught while the unit is active/running (last deny + 12 restarts) -> still FAIL" \
  "$rc $(has "$o" '^\[OK\] +app-trade-svc.service: active/running' && echo act) $(has "$o" '^\[FAIL\] the last keyd result of app trade-svc is deny.*restarted automatically 12 times since this boot' && echo fail)" "1 act fail"
mkconsole "$T/nh-norst.txt" LAST=deny RST=0 SEQ=6; console_fx "$T/nh-norst.txt"; nh --console i-0123456789abcdef0
check "node-health --console: last keyd deny but no restart (app keeps running) -> WARN only, RESULT: OK" \
  "$rc $(has "$o" '^\[WARN\] the last keyd result of app trade-svc is deny' && echo warn) $(tail -1 <<<"$o")" "0 warn RESULT: OK"
mkconsole "$T/nh-fixed.txt" LAST=allow RST=0 SEQ=9; console_fx "$T/nh-fixed.txt"; nh --console i-0123456789abcdef0
check "node-health --console: after seal + restart (last result allow, 0 restarts) -> old deny shown as info only, RESULT: OK" \
  "$rc $(has "$o" 'last deny of .* in this boot' && echo info) $(has "$o" 'the last keyd result of app trade-svc is deny' && echo warn) $(has "$o" 'restarted automatically' && echo rst) $(tail -1 <<<"$o")" "0 info   RESULT: OK"
fx ec2.get-console-output '[{"match":{},"error":"UnauthorizedOperation: You are not authorized to perform this operation."}]'
nh --console i-0123456789abcdef0; check "node-health --console: get-console-output error -> FAIL" "$rc $(has "$o" 'cannot read the console output.*UnauthorizedOperation' && echo y)" "1 y"
nh --console bogus; check "node-health --console: bad instance id -> usage (exit 2)" "$rc" "2"
o=$(bash "$R/lp/biz/node-health.sh" 2>&1); rc=$?
[ "$(id -u)" = 0 ] || check "node-health on the instance as non-root -> exit 2 with a hint" "$rc $(has "$o" 'run as root' && echo y)" "2 y"

# ================================================================================ 9. ci/sign-release.sh --sha-only, ci/seal-secret.sh name rule
s1=$(cd "$R" && bash ci/sign-release.sh trade-svc 1.0.0 "$T/app" bin/trade-svc --sha-only 2>/dev/null)
mkdir -p "$T/app2"; cp -Rp "$T/app/." "$T/app2/"; sleep 1; touch "$T/app2/conf"
s2=$(cd "$R" && bash ci/sign-release.sh trade-svc 1.0.0 "$T/app2" bin/trade-svc --sha-only 2>/dev/null)
check "sign-release --sha-only: same files in another dir with other times -> same sha256" "$s2" "$s1"
chmod 700 "$T/app2/bin/trade-svc"; s3=$(cd "$R" && bash ci/sign-release.sh trade-svc 1.0.0 "$T/app2" bin/trade-svc --sha-only 2>/dev/null)
[ "$s3" != "$s1" ] && pass "sign-release --sha-only: a mode change changes the sha256" || fail "sign-release --sha-only: a mode change changes the sha256"
o=$(cd "$R" && bash ci/seal-secret.sh b 'x..y' trade-svc "$T/pw1" 2>&1); check "ci/seal-secret.sh: '..' refused" "$? $(has "$o" 'bad secret name' && echo y)" "1 y"
: > "$FX/calls.log"; o=$(cd "$R" && bash ci/seal-secret.sh b 'a.b_c-d' trade-svc "$T/pw1" 2>&1); check "ci/seal-secret.sh: dotted name accepted" "$?" "0"
if [ "$(id -u)" != 0 ]; then
  mkdir -p "$T/app3"; cp -Rp "$T/app/." "$T/app3/"; mkdir "$T/app3/locked"; echo x > "$T/app3/locked/f"; chmod 000 "$T/app3/locked"
  o=$(cd "$R" && bash ci/sign-release.sh trade-svc 1.0.0 "$T/app3" bin/trade-svc --sha-only 2>&1); rc=$?
  chmod 755 "$T/app3/locked"
  check "(fix4d) sign-release: an unreadable directory fails the packing (no sha256 printed)" "$([ "$rc" -ne 0 ] && echo fail) $(grep -cE '^[0-9a-f]{64}$' <<<"$o")" "fail 0"
fi
: > "$FX/calls.log"; o=$(cd "$R" && B_BUCKET="$BKT" SIGN_KEY_ARN="$SIGNARN" COSIGN=cosign bash ci/sign-release.sh trade-svc 7.0.0 "$T/app" bin/trade-svc 2>&1); rc=$?
check "(fix1) ci/sign-release.sh on its own (default upload): tarball, .sig, manifest, then current.json" "$rc $(up_order) $(cur)" \
  "0 trade-svc-7.0.0.tar.gz trade-svc-7.0.0.manifest.json.sig trade-svc-7.0.0.manifest.json current.json  releases/trade-svc/trade-svc-7.0.0.manifest.json"
tar tzf "$S3/$BKT/releases/trade-svc/trade-svc-1.0.0.tar.gz" | head -3 | tr '\n' ' ' > "$T/members"
check "release tarball members: ./, ./bin/, ... (GNU format, as before)" "$(cut -c1-20 "$T/members")" "./ ./bin/ ./bin/trad"

# ================================================================================ 10. lp/90-cleanup.sh (not-found by code, tag index errors)
# the real infra/99-cleanup.sh --yes: an instance terminated long ago is still in the tag index while EC2 no longer
# returns it (describe-instances: empty Reservations -> text "None"): gone, not remaining
for o2 in autoscaling.describe-auto-scaling-groups ec2.describe-launch-templates ec2.describe-images ec2.describe-snapshots ec2.describe-volumes ec2.describe-network-interfaces ec2.describe-security-groups secretsmanager.list-secrets kms.list-aliases; do
  fx "$o2" '[{"match":{},"out":{}}]'; done
fx ec2.describe-instances '[{"match":{},"out":{"Reservations":[]}}]'
fx s3api.head-bucket '[{"match":{},"error":"404: Not Found"}]'
fx iam.get-role '[{"match":{},"error":"NoSuchEntity: The role cannot be found."}]'
fx iam.get-instance-profile '[{"match":{},"error":"NoSuchEntity: The instance profile cannot be found."}]'
fx kms.describe-key '[{"match":{},"error":"NotFoundException: Key does not exist"}]'
fx resourcegroupstaggingapi.get-resources "[{\"match\":{},\"out\":{\"ResourceTagMappingList\":[{\"ResourceARN\":\"arn:aws:ec2:$REG:$A:instance/i-0123456789abcdef0\"}]}}]"
cp -Rp "$R/.state" "$T/state.keep"
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash lp/90-cleanup.sh --yes 2>&1); rc=$?
rm -rf "$R/.state"; mv "$T/state.keep" "$R/.state"   # (--yes removed .state/; the cases below need it)
check "cleanup --yes: instance gone from EC2 but still in the tag index -> gone (99-cleanup final check), exit 0" \
  "$rc $(has "$o" 'cleanup complete: no resource tagged' && echo y) $(has "$o" 'still tagged' && echo stilltagged)" "0 y "
# scheme A: the scheme A ops policy has no S3 / sign-key permission -> the cleanup makes no S3 call at all (bucket
# step skipped with a line, sign alias not probed) and still completes
lpenv a; cp -Rp "$R/.state" "$T/state.keep"; : > "$FX/calls.log"
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash lp/90-cleanup.sh --yes 2>&1); rc=$?
rm -rf "$R/.state"; mv "$T/state.keep" "$R/.state"
check "cleanup --yes SCHEME=a: no S3 call, bucket step skipped with a line, no describe-key alias/<P>-sign (list-aliases is kms:ListAliases), exit 0" \
  "$rc $(has "$o" 'skip: SCHEME=a: no S3 bucket' && echo skip) $(grep -cE '^s3(api)? ' "$FX/calls.log") $(grep -c "describe-key.*alias/$P-sign" "$FX/calls.log") $(has "$o" 'cleanup complete: no resource tagged' && echo y)" \
  "0 skip 0 0 y"
fx resourcegroupstaggingapi.get-resources "[{\"match\":{},\"out\":{\"ResourceTagMappingList\":[{\"ResourceARN\":\"arn:aws:s3:::$BKT\"}]}}]"
: > "$FX/calls.log"; o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash lp/90-cleanup.sh --dry-run 2>&1); rc=$?
check "cleanup --dry-run SCHEME=a: a tagged bucket in the tag index -> reported as a scheme B resource, no S3 call" \
  "$rc $(has "$o" "bucket/$BKT\(scheme B resource" && echo left) $(grep -cE '^s3(api)? ' "$FX/calls.log")" "0 left 0"
printf '#!/bin/bash\necho "99 $*"\n' > "$R/infra/99-cleanup.sh"
for o2 in autoscaling.describe-auto-scaling-groups ec2.describe-instances ec2.describe-launch-templates ec2.describe-images ec2.describe-snapshots ec2.describe-volumes ec2.describe-network-interfaces ec2.describe-security-groups secretsmanager.list-secrets kms.list-aliases; do
  fx "$o2" '[{"match":{},"out":{}}]'; done
fx s3api.head-bucket '[{"match":{},"error":"404: Not Found"}]'
fx iam.get-role '[{"match":{},"error":"NoSuchEntity: The role cannot be found."}]'
fx iam.get-instance-profile '[{"match":{},"error":"NoSuchEntity: The instance profile cannot be found."}]'
fx kms.describe-key '[{"match":{},"error":"NotFoundException: Key does not exist"}]'
fx resourcegroupstaggingapi.get-resources '[{"match":{},"out":{"ResourceTagMappingList":[]}}]'
cl() { o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash lp/90-cleanup.sh --dry-run 2>&1); rc=$?; }
cl; check "cleanup --dry-run: everything NotFound by code -> nothing of $P found" "$rc $(has "$o" "nothing of $P found" && echo y)" "0 y"
fx kms.describe-key '[{"match":{},"error":"AccessDeniedException: key does not exist or you are not authorized"}]'
cl; check "cleanup: AccessDenied with free text 'does not exist' -> unverified (not gone)" "$rc $(has "$o" 'unverified:kms-key/' && echo y)" "0 y"
fx resourcegroupstaggingapi.get-resources '[{"match":{},"error":"ThrottlingException: Rate exceeded"}]'
cl; check "cleanup: tag-index listing error -> stops (exit 1), not 'nothing listed'" "$rc $(has "$o" 'FAIL: resourcegroupstaggingapi get-resources failed .*ThrottlingException' && echo y)" "1 y"

# ================================================================================ 11. env-check: own apps without a sealed secret
# lp/00-env-check.sh SCHEME=a against the stub (most other sections FAIL / WARN without fixtures; only the new section is
# checked). Endpoint probes: a stub `timeout` (no network).
mkdir -p "$T/bin-ec"; printf '#!/bin/sh\nexit 0\n' > "$T/bin-ec/timeout"; chmod +x "$T/bin-ec/timeout"
cat > "$R/lp/lp.env" <<EOF
PREFIX=$P
REGION=$REG
ACCOUNT=$A
VPC=$VPC
SUBNETS="subnet-xxxxxxxx subnet-yyyyyyyy"
BUILDER_SUBNET=subnet-xxxxxxxx
ENABLE_SSM=true
APPS="wallet web nitro-demo trade-svc ops-app"
EOF
fx sts.get-caller-identity '[{"match":{},"out":{"Account":"'$A'","Arn":"arn:aws:sts::'$A':assumed-role/ops-role/i-0123456789abcdef0"}}]'
fx secretsmanager.list-secrets '[{"match":{},"out":{"SecretList":[{"Name":"'$P'/a-trade-svc.db.password","Tags":'"$tagsP"'},{"Name":"'$P'/a-wallet","Tags":'"$tagsP"'}]}}]'
echo "ops-app.token ops-app" > "$R/.state/sealed-a.list"
ec() { o=$(cd "$R" && PATH="$T/bin-ec:$PATH" LP_ENV="$R/lp/lp.env" bash lp/00-env-check.sh 2>&1); rc=$?; }
ec
check "env-check SCHEME=a: unsealed own app nitro-demo -> WARN with the seal / release-key hint; trade-svc (Secrets Manager <P>/a-trade-svc.*) and ops-app (.state/sealed-a.list) OK; demo apps not listed" \
  "$(has "$o" '^\[WARN\] app nitro-demo has no sealed secret yet; seal before deploying if it reads one' && echo warn) $(has "$o" 'lp/biz/seal.sh --app nitro-demo --secret <name>' && echo hint) $(has "$o" 'lp/10-deploy.sh --only release-key first' && echo rk) $(has "$o" '^\[OK\] +app trade-svc: secret\(s\) in Secrets Manager: trade-svc.db.password' && echo sm) $(has "$o" '^\[OK\] +app ops-app: sealed secret\(s\) recorded in .state/sealed-a.list: ops-app.token' && echo rec) $(grep -cE '^\[(OK|WARN)\] +app (wallet|web)[ :]' <<<"$o") $(grep -c 'has no sealed secret yet' <<<"$o") $(tail -1 <<<"$o" | grep -c '^env-check: ')" \
  "warn hint rk sm rec 0 1 1"
check "env-check SCHEME=a: demo apps with CONSOLE=true (as shipped) -> no CONSOLE warning" "$(grep -c 'has no CONSOLE=true' <<<"$o")" "0"
cp "$R/lp/apps/web/app.env" "$T/web.env"; grep -v '^CONSOLE=' "$T/web.env" > "$R/lp/apps/web/app.env"
fx secretsmanager.list-secrets '[{"match":{},"error":"AccessDeniedException: not authorized to perform secretsmanager:ListSecrets"}]'
ec
check "env-check SCHEME=a: demo app web without CONSOLE=true (app.env from an older version) -> WARN with the fix" \
  "$(grep -c '^\[WARN\] demo app web: lp/apps/web/app.env has no CONSOLE=true' <<<"$o") $(grep -c 'fix: add the line CONSOLE=true to lp/apps/web/app.env' <<<"$o") $(grep -c 'demo app wallet' <<<"$o")" "1 1 0"
cp "$T/web.env" "$R/lp/apps/web/app.env"
check "env-check SCHEME=a: Secrets Manager not listable -> WARN for nitro-demo and trade-svc (only .state/sealed-a.list checked), ops-app OK" \
  "$(grep -c 'has no sealed secret yet' <<<"$o") $(has "$o" 'Secrets Manager could not be listed' && echo note) $(has "$o" '^\[OK\] +app ops-app: sealed' && echo rec)" "2 note rec"
lpenv; rm -f "$R/.state/sealed-a.list"

echo; echo "lp-biz-selftest: $n case(s), $fails failure(s)"
[ "$fails" = 0 ]
