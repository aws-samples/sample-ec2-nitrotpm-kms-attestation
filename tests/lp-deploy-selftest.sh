#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# tests/lp-deploy-selftest.sh - offline logic test of lp/10-deploy.sh (no AWS): build fingerprint, image change
# (rotation), ENABLE_SSM switch and resume decisions. The AWS CLI is replaced by tests/stub/aws (fixtures + jmespath),
# the SSM helper by a stub (SS=), cosign by a stub; everything runs in a copy of the repo in a temp dir.
#   bash tests/lp-deploy-selftest.sh            prints PASS/FAIL per case; exit 1 on any failure
set -u
SRC="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; [ -n "${KEEP:-}" ] && echo "temp dir kept: $T" || trap 'rm -rf "$T"' EXIT   # KEEP=1: keep it for debugging
R="$T/repo"; FX="$T/fx"; BIN="$T/bin"; mkdir -p "$R" "$FX" "$BIN"
# copy of the repository: the git-tracked files; outside a git work tree (e.g. the unpacked delivery zip) every file
# except local state and real ids (.git .state lp/lp.env config.env lp/policy/rendered *.raw)
if [ "$(git -C "$SRC" rev-parse --show-toplevel 2>/dev/null)" = "$(cd "$SRC" && pwd -P)" ]; then
  (cd "$SRC" && git ls-files -z | xargs -0 tar cf - 2>/dev/null) | (cd "$R" && tar xf -)
else
  (cd "$SRC" && find . -type f ! -path './.git/*' ! -path './.state/*' ! -path './lp/lp.env' ! -path './config.env' \
     ! -path './lp/policy/rendered/*' ! -name '*.raw' -print0 | xargs -0 tar cf - 2>/dev/null) | (cd "$R" && tar xf -)
fi
cp "$SRC/tests/stub/aws" "$BIN/aws"; chmod +x "$BIN/aws"
printf '#!/bin/sh\ncat "%s/cosign.pub.ref"\n' "$T" > "$BIN/cosign"; chmod +x "$BIN/cosign"
printf '#!/bin/sh\ncp "$2" "%s/ss-last.sh"\necho "ssm-run: status Success"\necho "---- stdout"\ncat "%s/remote.txt"\n' "$FX" "$FX" > "$BIN/ss-stub"; chmod +x "$BIN/ss-stub"
export PATH="$BIN:$PATH" AWS_STUB_DIR="$FX" SS="$BIN/ss-stub" SHIP="$BIN/ship-stub"
# infra/ssm-ship.sh stub: keep the shipped file (the staged build description) for inspection
printf '#!/bin/sh\ncp "$2" "%s/shipped.tgz"; echo "$3" > "%s/shipped.dst"\n' "$FX" "$FX" > "$BIN/ship-stub"; chmod +x "$BIN/ship-stub"
fails=0; n=0
pass() { n=$((n + 1)); echo "PASS: $1"; }
fail() { n=$((n + 1)); echo "FAIL: $1"; fails=$((fails + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1"; echo "  expected: $3"; echo "  got:      $2"; fi; }

P=nitrotpmec2; A=123456789012; REG=ap-northeast-1; VPC=vpc-xxxxxxxxxxxxxxxxx
BOUND="arn:aws:iam::$A:policy/$P-boundary"
SIGNARN="arn:aws:kms:$REG:$A:key/sign-1"; KEYARN="arn:aws:kms:$REG:$A:key/rel-b"; BKT="$P-$A-$REG"
ROLE_PROD="arn:aws:iam::$A:role/$P-b-role"; ROLE_LAB="arn:aws:iam::$A:role/$P-b-lab-role"
Z=$(printf '0%.0s' $(seq 1 96)); P4A=$(printf 'a%.0s' $(seq 1 96)); P4B=$(printf 'b%.0s' $(seq 1 96)); P4C=$(printf 'c%.0s' $(seq 1 96))
lpenv() {   # lpenv [ENABLE_SSM] [APPS]
  cat > "$R/lp/lp.env" <<EOF
PREFIX=$P
REGION=$REG
ACCOUNT=$A
VPC=$VPC
SUBNETS="subnet-xxxxxxxx subnet-yyyyyyyy"
BUILDER_SUBNET=subnet-xxxxxxxx
SCHEME=b
ENABLE_SSM=${1:-false}
APPS="${2:-wallet web}"
EOF
}
fp() { (cd "$R" && LP_ENV="$R/lp/lp.env" bash -c 'source lp/lib-lp.sh; lp_load_env; lp_gen_config; lp_build_fp' 2>/dev/null); }
fx() { printf '%s\n' "$2" > "$FX/$1.json"; }
# $T/mkpol.sh "<pcr4...>" "<role arn...>": write the kms.get-key-policy fixture (rendered infra/policies template)
cat > "$T/mkpol.sh" <<EOS
#!/bin/bash
pol=\$(sed -e "s|__ACCOUNT__|$A|g" -e "s|__OPERATOR_ARN__|arn:aws:iam::$A:user/t|g" -e "s|__VPC__|$VPC|g" \\
        -e "s|__ROLE_ARN__|\$(printf '%s\n' \$2 | jq -R . | jq -cs .)|g" -e "s|__PCR4_LIST__|\$(printf '%s\n' \$1 | jq -R . | jq -cs .)|g" \\
        -e "s|__PCR12_LIST__|\"$Z\"|g" -e "s|__PCR13_LIST__|\"$Z\"|g" "$R/infra/policies/release-key-policy.json.tpl" | jq -c .)
printf '[{"match":{},"out":{"Policy":%s}}]\n' "\$(jq -Rs . <<<"\$pol")" > "$FX/kms.get-key-policy.json"
EOS
chmod +x "$T/mkpol.sh"
tagsP='[{"Key":"Project","Value":"'$P'"}]'

# ---- fixtures of a complete deployment; knobs: RUN_AMI / RUN_TYPE / RUN_PROF (ASG instance), RUN_IID, LT_AMI / LT_ROLE /
# LT_TYPE (pinned version 3), LT_ALL (all versions of lt-1, JSON), LT_DEF (its default version), ROLE_IPS (instance
# profiles of a role, JSON), PROF_USERS (reservations of instances with a given profile, JSON), POL_P4 / POL_ROLES (key
# policy), LAB_ROLE (absent|present), BSTATE (build host), CONSOLE (file with the console output of RUN_IID),
# CONSOLE_ERR ("Code: message": get-console-output fails)
fixtures() {
  fx sts.get-caller-identity '[{"match":{},"out":{"Account":"'$A'","Arn":"arn:aws:iam::'$A':user/t"}}]'
  fx iam.get-policy '[{"match":{},"out":{"Policy":{"Arn":"'$BOUND'"}}}]'
  fx kms.describe-key '[{"match":{"--key-id":"alias/'$P'-sign"},"out":{"KeyMetadata":{"KeyId":"sign-1","Arn":"'$SIGNARN'"}}},
    {"match":{"--key-id":"sign-1"},"out":{"KeyMetadata":{"KeyId":"sign-1","Arn":"'$SIGNARN'"}}},
    {"match":{"--key-id":"alias/'$P'-b-release"},"out":{"KeyMetadata":{"KeyId":"rel-b","Arn":"'$KEYARN'"}}},
    {"match":{"--key-id":"rel-b"},"out":{"KeyMetadata":{"KeyId":"rel-b","Arn":"'$KEYARN'"}}}]'
  fx kms.list-resource-tags '[{"match":{},"out":{"Tags":[{"TagKey":"Project","TagValue":"'$P'"}]}}]'
  bash "$T/mkpol.sh" "$POL_P4" "$POL_ROLES"
  fx s3api.head-bucket '[{"match":{},"out":{"BucketRegion":"'$REG'"}}]'
  fx s3api.get-bucket-tagging '[{"match":{},"out":{"TagSet":'"$tagsP"'}}]'
  fx s3api.get-public-access-block '[{"match":{},"out":{"PublicAccessBlockConfiguration":{"BlockPublicAcls":true,"IgnorePublicAcls":true,"BlockPublicPolicy":true,"RestrictPublicBuckets":true}}}]'
  fx s3api.get-bucket-versioning '[{"match":{},"out":{"Status":"Enabled"}}]'
  fx s3api.get-bucket-policy '[{"match":{},"out":{"Policy":"{\"Statement\":[{\"Sid\":\"DenyNonTLS\"}]}"}}]'
  fx s3api.head-object '[{"match":{},"out":{"ContentLength":40}}]'
  fx ec2.describe-images '[{"match":{"--image-ids":"ami-0aaa"},"out":{"Images":[{"ImageId":"ami-0aaa","State":"available"}]}},
    {"match":{"--image-ids":"ami-0bbb"},"out":{"Images":[{"ImageId":"ami-0bbb","State":"available"}]}},
    {"match":{"--image-ids":"ami-0ccc"},"out":{"Images":[{"ImageId":"ami-0ccc","State":"available"}]}},
    {"match":{"--image-ids":"ami-0dead"},"out":{"Images":[]}},
    {"match":{"--image-ids":"ami-0pend"},"out":{"Images":[{"ImageId":"ami-0pend","State":"pending"}]}},
    {"match":{"--image-ids":"ami-0gone"},"error":"InvalidAMIID.NotFound: The image id '[ami-0gone]' does not exist"}]'
  fx ec2.describe-instances '[{"match":{"--instance-ids":"i-0b0b"},"out":{"Reservations":[{"Instances":[{"InstanceId":"i-0b0b","ImageId":"ami-al2023","State":{"Name":"'$BSTATE'"}}]}]}},
    {"match":{"--instance-ids":"'$RUN_IID'"},"out":{"Reservations":[{"Instances":[{"InstanceId":"'$RUN_IID'","ImageId":"'$RUN_AMI'","InstanceType":"'$RUN_TYPE'","IamInstanceProfile":{"Arn":"arn:aws:iam::'$A':instance-profile/'$RUN_PROF'"},"State":{"Name":"running"}}]}]}},
    {"match":{},"out":{"Reservations":'"$PROF_USERS"'}}]'
  local rp='{"PolicyName":"'$P'-b-instance","PolicyDocument":{"Statement":[{"Sid":"ReadSchemeSecrets","Resource":"arn:aws:secretsmanager:'$REG':'$A':secret:'$P'/b-*"},{"Sid":"DecryptReleaseKey","Resource":"'$KEYARN'"},{"Sid":"GetReleases","Resource":"arn:aws:s3:::'$BKT'/releases/*"}]}}'
  local labrole='{"match":{"--role-name":"'$P'-b-lab-role"},"error":"NoSuchEntity: The role with name '$P'-b-lab-role cannot be found."}'
  [ "$LAB_ROLE" = present ] && labrole='{"match":{"--role-name":"'$P'-b-lab-role"},"out":{"Role":{"Arn":"'$ROLE_LAB'","RoleName":"'$P'-b-lab-role","PermissionsBoundary":{"PermissionsBoundaryArn":"'$BOUND'"}}}}'
  fx iam.get-role '[{"match":{"--role-name":"'$P'-b-role"},"out":{"Role":{"Arn":"'$ROLE_PROD'","RoleName":"'$P'-b-role","PermissionsBoundary":{"PermissionsBoundaryArn":"'$BOUND'"}}}},
    '"$labrole"',
    {"match":{"--role-name":"'$P'-builder-role"},"out":{"Role":{"Arn":"arn:aws:iam::'$A':role/'$P'-builder-role","RoleName":"'$P'-builder-role","PermissionsBoundary":{"PermissionsBoundaryArn":"'$BOUND'"}}}}]'
  fx iam.list-role-tags '[{"match":{},"out":{"Tags":'"$tagsP"'}}]'
  fx iam.get-role-policy '[{"match":{"--role-name":"'$P'-builder-role"},"out":{"PolicyName":"'$P'-builder"}},{"match":{},"out":'"$rp"'}]'
  fx iam.list-attached-role-policies '[{"match":{"--role-name":"'$P'-b-lab-role"},"out":{"AttachedPolicies":[{"PolicyArn":"arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"}]}},{"match":{},"out":{"AttachedPolicies":[]}}]'
  fx iam.get-instance-profile '[{"match":{"--instance-profile-name":"'$P'-b-role"},"out":{"InstanceProfile":{"Arn":"arn:aws:iam::'$A':instance-profile/'$P'-b-role","Roles":[{"RoleName":"'$P'-b-role"}]}}},
    {"match":{"--instance-profile-name":"'$P'-b-lab-role"},"out":{"InstanceProfile":{"Arn":"arn:aws:iam::'$A':instance-profile/'$P'-b-lab-role","Roles":[{"RoleName":"'$P'-b-lab-role"}]}}},
    {"match":{"--instance-profile-name":"x-foreign"},"out":{"InstanceProfile":{"Arn":"arn:aws:iam::'$A':instance-profile/x-foreign","Roles":[]}}},
    {"match":{"--instance-profile-name":"'$P'-builder-role"},"out":{"InstanceProfile":{"Roles":[{"RoleName":"'$P'-builder-role"}]}}}]'
  local asg='{"AutoScalingGroupName":"'$P'-b-asg","Tags":'"$tagsP"',
    "LaunchTemplate":{"LaunchTemplateId":"lt-1","Version":"3"},"Instances":[{"InstanceId":"'$RUN_IID'","LifecycleState":"InService"}]}'
  fx autoscaling.describe-auto-scaling-groups '[{"match":{"--auto-scaling-group-names":"'$P'-b-asg"},"out":{"AutoScalingGroups":['"$asg"']}},
    {"match":{},"out":{"AutoScalingGroups":['"$asg"']}}]'
  local lt_all=${LT_ALL:-'[{"VersionNumber":3,"LaunchTemplateData":{"ImageId":"'$LT_AMI'","IamInstanceProfile":{"Name":"'$LT_ROLE'"}}}]'}
  # pinned version 3 (probe_asg); without --versions: every version of lt-1 (LT_ALL; delete_other_role, rollback hint)
  fx ec2.describe-launch-template-versions '[{"match":{"--versions":"3"},"out":{"LaunchTemplateVersions":[{"VersionNumber":3,"LaunchTemplateData":{"ImageId":"'$LT_AMI'","IamInstanceProfile":{"Name":"'$LT_ROLE'"},"InstanceType":"'$LT_TYPE'"}}]}},
    {"match":{},"out":{"LaunchTemplateVersions":'"$lt_all"'}}]'
  fx ec2.describe-launch-templates '[{"match":{},"out":{"LaunchTemplates":[{"LaunchTemplateId":"lt-1","LaunchTemplateName":"'$P'-b-asg","DefaultVersionNumber":'$LT_DEF',"LatestVersionNumber":3}]}}]'
  fx iam.list-instance-profiles-for-role '[{"match":{},"out":{"InstanceProfiles":'"$(jq -c 'map({InstanceProfileName: .})' <<<"$ROLE_IPS")"'}}]'
  fx iam.list-instance-profile-tags '[{"match":{"--instance-profile-name":"x-foreign"},"out":{"Tags":[{"Key":"Project","Value":"other"}]}},{"match":{},"out":{"Tags":'"$tagsP"'}}]'
  fx iam.list-role-policies '[{"match":{},"out":{"PolicyNames":["'$P'-b-instance"]}}]'
  for o in delete-role-policy detach-role-policy remove-role-from-instance-profile delete-instance-profile delete-role; do fx "iam.$o" '[{"match":{},"out":{}}]'; done
  fx secretsmanager.describe-secret '[{"match":{},"out":{"ARN":"arn:aws:secretsmanager:'$REG':'$A':secret:'$P'/b-x","Tags":'"$tagsP"'}}]'
  fx ssm.describe-instance-information '[{"match":{},"out":{"InstanceInformationList":[{"PingStatus":"Online"}]}}]'
  fx ec2.get-console-output '[{"match":{},"out":{"Output":'"$(jq -Rs . < "${CONSOLE:-/dev/null}")"'}}]'
  [ -z "$CONSOLE_ERR" ] || fx ec2.get-console-output '[{"match":{},"error":"'"$CONSOLE_ERR"'"}]'
  : > "$FX/remote.txt"
}
defaults() { RUN_AMI=ami-0aaa; RUN_IID=i-0aaa; RUN_TYPE=m8a.large; RUN_PROF=$P-b-role; LT_AMI=ami-0aaa; LT_ROLE=$P-b-role; LT_TYPE=m8a.large
  LT_ALL=; LT_DEF=3; ROLE_IPS='["'$P'-b-role"]'; PROF_USERS='[]'
  POL_P4=$P4A; POL_ROLES=$ROLE_PROD; LAB_ROLE=absent; BSTATE=stopped; CONSOLE=; CONSOLE_ERR=; }
# deployed state (image of record ami-0aaa / PCR4 A, fingerprint = what lp.env asks for right now)
st() { printf '%s=%q\n' "$1" "$2" >> "$R/.state/state.env"; }
deployed_state() {
  rm -rf "$R/.state"; mkdir -p "$R/.state"
  cp "$T/cosign.pub.ref" "$R/.state/cosign.pub"
  st B_BUCKET "$BKT"; st SIGN_KEY_ARN "$SIGNARN"; st B_RELEASE_KEY_ARN "$KEYARN"; st B_ROLE_ARN "$ROLE_PROD"; st BUILDER_ID i-0b0b
  local f; f=$(fp)
  st B_PROD_AMI ami-0aaa; st B_PROD_SNAP snap-0aaa; st B_PROD_PCR4 "$P4A"; st B_PROD_PCR12 "$Z"; st LP_IMG_ami_0aaa "prod snap-0aaa $P4A"
  st LP_BUILD_FP "$f"; st LP_AMI_FP "$f"; st LP_AMI_VAR prod; st B_APPS "wallet web"; st B_ASG "$P-b-asg"; st LP_PCR_VERIFIED i-0aaa
  st LP_SEALED_B_WALLET "$KEYARN"; st LP_SEALED_B_WEB "$KEYARN"
  printf x1 > "$R/.state/b-wallet.txt"; printf x2 > "$R/.state/b-web.txt"
  local smoke; smoke="i-0aaa|$KEYARN|wallet:$(shasum -a 256 "$R/.state/b-wallet.txt" | cut -d' ' -f1)|web:$(shasum -a 256 "$R/.state/b-web.txt" | cut -d' ' -f1)"
  st LP_SMOKE_OK "$smoke"
}
# plan <dry 0|1> [steps]: "<step>=<RESULT>" for every step (probes only, sourced with TEST_SOURCE_ONLY)
plan() {
  (cd "$R" && LP_ENV="$R/lp/lp.env" TEST_SOURCE_ONLY=1 bash -c '
     if [ "$1" = 1 ]; then set -- --dry-run; else set --; fi
     source lp/10-deploy.sh
     for s in ${STEPS_SEL:-$STEPS}; do P_RESULT=""; "probe_${s//-/_}"; printf "%s=%s " "$s" "$P_RESULT"; echo "$s $P_RESULT $P_MSG" >> "'"$T"'/msgs.txt"; done' _ "$1" 2>"$T/plan.err") | sed 's/ $//'
}
ALL_SKIP="sign-key=SKIP bucket=SKIP release-demo=SKIP release-key=SKIP builder=SKIP build=SKIP upload=SKIP instance-role=SKIP approve=SKIP asg=SKIP verify-pcr=SKIP drop-old=SKIP seal=SKIP smoke=SKIP stop-builder=SKIP"

openssl ecparam -name prime256v1 -genkey -noout 2>/dev/null | openssl ec -pubout 2>/dev/null > "$T/cosign.pub.ref"
[ -s "$T/cosign.pub.ref" ] || echo "-----BEGIN PUBLIC KEY-----stub-----END PUBLIC KEY-----" > "$T/cosign.pub.ref"

# ================================================================================ 1. fingerprint (lp_build_fp, infra/20-build.sh)
lpenv; defaults; deployed_state
F0=$(fp)
[[ "$F0" =~ ^[0-9a-f]{16}$ ]] && pass "fingerprint is 16 hex ($F0)" || fail "fingerprint is 16 hex (got '$F0')"
check "fingerprint is stable" "$(fp)" "$F0"
mkdir -p "$R/launcher/ec2poc_launcher/__pycache__" "$R/keyd/.pytest_cache"
touch "$R/launcher/ec2poc_launcher/__pycache__/x.cpython-39.pyc" "$R/launcher/ec2poc_launcher/.DS_Store" "$R/keyd/keyd/y.pyc"
check "__pycache__ / .pyc / .DS_Store / .pytest_cache do not change the fingerprint" "$(fp)" "$F0"
f1=$(ls "$R"/image/common/root/usr/local/sbin/* | head -1); chmod 0600 "$f1"
F1=$(fp); [ "$F1" != "$F0" ] && pass "a file mode change changes the fingerprint" || fail "a file mode change changes the fingerprint"
chmod 0755 "$f1"; check "mode restored -> fingerprint back" "$(fp)" "$F0"
cp "$R/infra/20-build.sh" "$T/20b"; echo "# x" >> "$R/infra/20-build.sh"
F2=$(fp); [ "$F2" != "$F0" ] && pass "infra/20-build.sh is a build input" || fail "infra/20-build.sh is a build input"
cp "$T/20b" "$R/infra/20-build.sh"
lpenv true; F3=$(fp); [ -n "$F3" ] && [ "$F3" != "$F0" ] && pass "ENABLE_SSM changes the fingerprint" || fail "ENABLE_SSM changes the fingerprint"
lpenv false wallet; F4=$(fp); [ -n "$F4" ] && [ "$F4" != "$F0" ] && pass "APPS changes the fingerprint" || fail "APPS changes the fingerprint"
lpenv
mv "$R/.state/cosign.pub" "$T/pub.bak"
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash -c 'source lp/lib-lp.sh; lp_load_env; lp_gen_config; lp_build_fp' 2>&1); rc=$?
check "scheme B without .state/cosign.pub: no fingerprint (exit 3)" "$rc $(grep -c 'cosign.pub missing' <<<"$o")" "3 1"
mv "$T/pub.bak" "$R/.state/cosign.pub"
if [ "$(id -u)" != 0 ]; then
  chmod 000 "$f1"
  o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash -c 'source lp/lib-lp.sh; lp_load_env; lp_gen_config; lp_build_fp' 2>&1); rc=$?
  check "unreadable build input: fingerprint fails loudly (exit 1, no value)" "$rc $(grep -cE '^[0-9a-f]{16}$' <<<"$o")" "1 0"
  chmod 0755 "$f1"
fi
check "fingerprint unchanged after the checks" "$(fp)" "$F0"
# scheme A: python caches / .DS_Store under lp/apps/<app>/files neither change the fingerprint nor reach the image
sed -i.bak 's/^SCHEME=b/SCHEME=a/' "$R/lp/lp.env"; FA=$(fp)
mkdir -p "$R/lp/apps/wallet/files/bin/__pycache__" "$R/lp/apps/wallet/files/.pytest_cache"
touch "$R/lp/apps/wallet/files/bin/__pycache__/m.cpython-39.pyc" "$R/lp/apps/wallet/files/bin/z.pyc" "$R/lp/apps/wallet/files/.DS_Store" "$R/lp/apps/wallet/files/.pytest_cache/v"
check "scheme A: caches under lp/apps/wallet/files do not change the fingerprint" "$(fp)" "$FA"
: > "$FX/remote.txt"
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash -c 'source lp/lib-lp.sh; lp_load_env; lp_gen_config; BUILDER_ID=i-0b0b NO_WAIT=1 bash infra/20-build.sh a prod' 2>&1); rc=$?
mkdir -p "$T/stage"; tar xzf "$FX/shipped.tgz" -C "$T/stage" 2>/dev/null
check "scheme A staging (infra/20-build.sh, SSM stubbed): rc 0, fingerprint file written, no cache file in the image" \
  "$rc $(grep -c "echo $FA > " "$FX/ss-last.sh") $(find "$T/stage" \( -name '*.pyc' -o -name __pycache__ -o -name .DS_Store -o -name .pytest_cache \) | wc -l | tr -d ' ') $(ls "$T/stage/desc/root/opt/apps/wallet/bin")" \
  "0 1 0 demo-app"
check "scheme A staging: EXEC is 0755 in the image" "$(stat -f %Lp "$T/stage/desc/root/opt/apps/wallet/bin/demo-app" 2>/dev/null || stat -c %a "$T/stage/desc/root/opt/apps/wallet/bin/demo-app")" "755"
# EXTRA_PACKAGES: part of the fingerprint, rendered into the staged appliance.kiwi + build-info; bad names refused
check "no EXTRA_PACKAGES: no package line added to appliance.kiwi" "$(grep -c 'corretto' "$T/stage/desc/appliance.kiwi")" "0"
cp "$R/lp/lp.env" "$T/lpenv.xp"; echo 'EXTRA_PACKAGES="java-21-amazon-corretto-headless  fontconfig"' >> "$R/lp/lp.env"; FX1=$(fp)
check "EXTRA_PACKAGES changes the fingerprint" "$([ -n "$FX1" ] && [ "$FX1" != "$FA" ] && echo changed)" "changed"
rm -rf "$T/stage"; mkdir -p "$T/stage"; : > "$FX/remote.txt"
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash -c 'source lp/lib-lp.sh; lp_load_env; lp_gen_config; BUILDER_ID=i-0b0b NO_WAIT=1 bash infra/20-build.sh a prod' 2>&1); rc=$?
tar xzf "$FX/shipped.tgz" -C "$T/stage" 2>/dev/null
check "EXTRA_PACKAGES staging: rc 0, both <package> lines in <packages type=\"image\">, build-info line, fingerprint $FX1" \
  "$rc $(awk '/<packages type="image">/{f=1} /<\/packages>/{f=0} f && /<package name="(java-21-amazon-corretto-headless|fontconfig)"\/>/' "$T/stage/desc/appliance.kiwi" | wc -l | tr -d ' ') $(grep -c 'extra_packages=java-21-amazon-corretto-headless fontconfig" >> ' "$FX/ss-last.sh") $(grep -c "echo $FX1 > " "$FX/ss-last.sh")" \
  "0 2 1 1"
for bad in 'java;id' '-x' 'a/b' 'jav*'; do
  cp "$T/lpenv.xp" "$R/lp/lp.env"; printf 'EXTRA_PACKAGES="%s"\n' "$bad" >> "$R/lp/lp.env"
  o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash -c 'source lp/lib-lp.sh; lp_load_env' 2>&1); rc=$?
  check "EXTRA_PACKAGES '$bad' refused by lp_load_env" "$rc $(grep -c 'EXTRA_PACKAGES: ' <<<"$o")" "1 1"
done
echo "EXTRA_PACKAGES='java;id'" >> "$R/config.env"   # (config.env is what infra/20-build.sh reads; fp() regenerates it)
o=$(cd "$R" && BUILD_FP_ONLY=1 bash infra/20-build.sh a prod 2>&1); rc=$?
check "EXTRA_PACKAGES 'java;id' refused by infra/20-build.sh too" "$rc $(grep -c "EXTRA_PACKAGES: bad package name" <<<"$o")" "1 1"
cp "$T/lpenv.xp" "$R/lp/lp.env"; check "EXTRA_PACKAGES removed: fingerprint back to $FA" "$(fp)" "$FA"
rm -rf "$R/lp/apps/wallet/files/bin/__pycache__" "$R/lp/apps/wallet/files/.pytest_cache" "$R/lp/apps/wallet/files/bin/z.pyc" "$R/lp/apps/wallet/files/.DS_Store"
# app.env CONSOLE (default false = journal only; the demo apps set CONSOLE=true), evidence timer in the image
mkdir -p "$R/lp/apps/trade/files/bin"; printf '#!/bin/sh\nexec sleep 1000\n' > "$R/lp/apps/trade/files/bin/run"
printf 'EXEC=bin/run\nENVIRONMENT="LOG_PATH=/tmp/logs"\n' > "$R/lp/apps/trade/app.env"
cp "$R/lp/lp.env" "$T/lpenv.c"; sed -i.c 's/^APPS=.*/APPS="wallet web trade"/' "$R/lp/lp.env"; FC0=$(fp)
stage_a() { rm -rf "$T/stage"; mkdir -p "$T/stage"; rm -f "$FX/shipped.tgz"; : > "$FX/remote.txt"
  o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash -c 'source lp/lib-lp.sh; lp_load_env; lp_gen_config; BUILDER_ID=i-0b0b NO_WAIT=1 bash infra/20-build.sh a prod' 2>&1); rc=$?
  [ ! -f "$FX/shipped.tgz" ] || tar xzf "$FX/shipped.tgz" -C "$T/stage" 2>/dev/null; }
outp() { grep -hE '^Standard(Output|Error)=' "$T/stage/desc/root/etc/systemd/system/app-$1.service" | tr '\n' ' ' | sed 's/ $//'; }
stage_a
check "CONSOLE: demo apps (CONSOLE=true) journal+console, own app trade (no CONSOLE) journal only; ENVIRONMENT line kept" \
  "$rc|$(outp wallet)|$(outp web)|$(outp trade)|$(grep -c '^Environment=LOG_PATH=/tmp/logs$' "$T/stage/desc/root/etc/systemd/system/app-trade.service")" \
  "0|StandardOutput=journal+console StandardError=journal+console|StandardOutput=journal+console StandardError=journal+console|StandardOutput=journal StandardError=journal|1"
check "rendered units: no __OUTPUT__ placeholder left, no journal+console in the own-app unit" \
  "$(grep -rc '__OUTPUT__' "$T/stage/desc/root/etc/systemd/system/" | awk -F: '{s+=$2} END {print s+0}') $(grep -c '^[^#].*console' "$T/stage/desc/root/etc/systemd/system/app-trade.service")" "0 0"
check "evidence timer in the staged image: $P-evidence.timer -> $P-evidence.service every 3 min, enabled in config.sh; script prints seq=" \
  "$(grep -cx "Unit=$P-evidence.service" "$T/stage/desc/root/etc/systemd/system/$P-evidence.timer") $(grep -cx 'OnUnitInactiveSec=3min' "$T/stage/desc/root/etc/systemd/system/$P-evidence.timer") $(grep -c "$P-evidence.timer" "$T/stage/desc/config.sh") $(grep -c 'boot_id=.* seq=\$SEQ' "$T/stage/desc/root/usr/local/sbin/$P-evidence") $(grep -c 'keyd last-deny app=' "$T/stage/desc/root/usr/local/sbin/$P-evidence")" "1 1 1 1 1"
echo 'CONSOLE=false' >> "$R/lp/apps/trade/app.env"; FC1=$(fp); stage_a
check "CONSOLE=false explicit: journal only; app.env is a build input (fingerprint changes)" "$rc|$(outp trade)|$([ "$FC1" != "$FC0" ] && echo fp)" "0|StandardOutput=journal StandardError=journal|fp"
sed -i.c 's/^CONSOLE=false/CONSOLE=true/' "$R/lp/apps/trade/app.env"; stage_a
check "CONSOLE=true on an own app: journal+console" "$rc|$(outp trade)" "0|StandardOutput=journal+console StandardError=journal+console"
for bad in yes TRUE 1 '"maybe"'; do
  printf 'EXEC=bin/run\nCONSOLE=%s\n' "$bad" > "$R/lp/apps/trade/app.env"; stage_a
  check "app.env CONSOLE=$bad refused (true or false), nothing shipped" "$([ $rc -ne 0 ] && echo stop) $(grep -c "lp/apps/trade/app.env:2: CONSOLE '.*' must be true or false" <<<"$o") $([ -f "$FX/shipped.tgz" ] && echo shipped)" "stop 1 "
done
printf 'EXEC=bin/run\nCONSOL=true\n' > "$R/lp/apps/trade/app.env"; stage_a
check "app.env unknown key (typo CONSOL) refused, the message lists CONSOLE" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'unknown key CONSOL (EXEC, ENVIRONMENT, CONSOLE)' <<<"$o")" "stop 1"
rm -rf "$R/lp/apps/trade" "$R/lp/lp.env.c" "$R/lp/apps/trade/app.env.c"; cp "$T/lpenv.c" "$R/lp/lp.env"
mv "$R/lp/lp.env.bak" "$R/lp/lp.env"; check "back to scheme B: fingerprint $F0" "$(fp)" "$F0"

# ================================================================================ 2. unchanged deployment: everything SKIP
fixtures
check "unchanged, --dry-run probes: all SKIP" "$(plan 1)" "$ALL_SKIP"
check "unchanged, real probes: all SKIP" "$(plan 0)" "$ALL_SKIP"
SUM0=$(shasum "$R/.state/state.env"); : > "$FX/calls.log"
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" bash lp/10-deploy.sh --dry-run 2>&1); rc=$?
check "unchanged, lp/10-deploy.sh --dry-run: rc 0, 15 skipped" "$rc $(grep -c '^dry-run: 15 step(s) would be skipped, 0 step(s) would do work' <<<"$o")" "0 1"
check "--dry-run writes nothing to the state" "$(shasum "$R/.state/state.env")" "$SUM0"
WRITES=$(grep -vE '^[a-z0-9]+ (describe|get|list|head)-' "$FX/calls.log" || true)
check "--dry-run made only describe/get/list/head calls" "$WRITES" ""

# ================================================================================ 3. ENABLE_SSM switch (prod -> lab)
lpenv true; defaults; deployed_state; fixtures
SWITCH="sign-key=SKIP bucket=SKIP release-demo=SKIP release-key=SKIP builder=FIX build=CREATE upload=CREATE instance-role=CREATE approve=FIX asg=FIX verify-pcr=CREATE drop-old=CREATE seal=SKIP smoke=CREATE stop-builder=CREATE"
check "ENABLE_SSM false -> true, --dry-run: build/upload/lab role/approve/asg/verify-pcr/drop-old work" "$(plan 1)" "$SWITCH"
grep -q "^drop-old CREATE .*delete the role $P-b-role" "$T/msgs.txt" && pass "switch: drop-old will delete the prod role" || fail "switch: drop-old will delete the prod role ($(grep '^drop-old' "$T/msgs.txt" | tail -1))"

# ================================================================================ 4. build input change (same profile)
lpenv; defaults; deployed_state; echo "# changed" >> "$R/image/common/config.sh"
fixtures
CHG="sign-key=SKIP bucket=SKIP release-demo=SKIP release-key=SKIP builder=FIX build=CREATE upload=CREATE instance-role=SKIP approve=FIX asg=FIX verify-pcr=CREATE drop-old=CREATE seal=SKIP smoke=CREATE stop-builder=CREATE"
check "build input changed, --dry-run: build/upload/approve/asg/verify-pcr/drop-old work" "$(plan 1)" "$CHG"
FN=$(fp)

# ================================================================================ 5. resume (real probes, build host running)
BSTATE=running; fixtures
printf 'LP_BFP=%s\nLP_BDONE=none\nLP_BALIVE=1\nLP_UFP=\nLP_UALIVE=0\n' "$FN" > "$FX/remote.txt"
check "build running on the build host with this fingerprint -> RESUME" "$(STEPS_SEL="builder build upload" plan 0)" "builder=SKIP build=RESUME upload=CREATE"
printf 'LP_BFP=%s\nLP_BDONE=0\nLP_BALIVE=0\nLP_UFP=\nLP_UALIVE=0\n' "$FN" > "$FX/remote.txt"
check "build finished with this fingerprint -> FIX (collect)" "$(STEPS_SEL=build plan 0)" "build=FIX"
printf 'LP_BFP=%s\nLP_BDONE=0\nLP_BALIVE=0\nLP_UFP=\nLP_UALIVE=0\n' "$F0" > "$FX/remote.txt"
check "finished build on the host has the OLD fingerprint -> CREATE (rebuild)" "$(STEPS_SEL=build plan 0)" "build=CREATE"
printf 'LP_BFP=%s\nLP_BDONE=1\nLP_BALIVE=0\nLP_UFP=\nLP_UALIVE=0\n' "$FN" > "$FX/remote.txt"
check "failed build (rc 1) with this fingerprint -> CREATE (start again)" "$(STEPS_SEL=build plan 0)" "build=CREATE"
st LP_BUILD_FP "$FN"; st B_PROD_PCR4 "$P4B"
check "build collected (LP_BUILD_FP == fingerprint) -> build SKIP" "$(STEPS_SEL=build plan 0)" "build=SKIP"
printf 'LP_BFP=%s\nLP_BDONE=0\nLP_BALIVE=0\nLP_UFP=%s\nLP_UALIVE=1\n' "$FN" "$FN" > "$FX/remote.txt"
check "upload running with this fingerprint -> RESUME" "$(STEPS_SEL=upload plan 0)" "upload=RESUME"
printf 'LP_BFP=%s\nLP_BDONE=0\nLP_BALIVE=0\nLP_UFP=%s\nLP_UAMI=ami-0bbb\nLP_USNAP=snap-0bbb\nLP_UALIVE=0\n' "$FN" "$FN" > "$FX/remote.txt"
check "upload finished with this fingerprint -> FIX (collect)" "$(STEPS_SEL=upload plan 0)" "upload=FIX"
printf 'LP_BFP=%s\nLP_BDONE=0\nLP_BALIVE=0\nLP_UFP=%s\nLP_UAMI=ami-0aaa\nLP_USNAP=snap-0aaa\nLP_UALIVE=0\n' "$FN" "$F0" > "$FX/remote.txt"
check "upload log on the host is the OLD image -> CREATE" "$(STEPS_SEL=upload plan 0)" "upload=CREATE"
printf 'LP_BFP=%s\nLP_BDONE=0\nLP_BALIVE=0\nLP_UFP=%s\nLP_UAMI=ami-0dead\nLP_USNAP=snap-0dead\nLP_UALIVE=0\n' "$FN" "$FN" > "$FX/remote.txt"
check "upload with this fingerprint but its AMI deregistered (drop-old) -> CREATE (upload again)" "$(STEPS_SEL=upload plan 0)" "upload=CREATE"
printf 'LP_BFP=%s\nLP_BDONE=0\nLP_BALIVE=0\nLP_UFP=%s\nLP_UAMI=ami-0pend\nLP_USNAP=snap-0pend\nLP_UALIVE=0\n' "$FN" "$FN" > "$FX/remote.txt"
check "upload with this fingerprint, its AMI still pending (interrupted run) -> FIX (collect, no second upload)" "$(STEPS_SEL=upload plan 0)" "upload=FIX"
printf 'LP_BFP=%s\nLP_BDONE=0\nLP_BALIVE=0\nLP_UFP=%s\nLP_UAMI=ami-0gone\nLP_USNAP=snap-0gone\nLP_UALIVE=0\n' "$FN" "$FN" > "$FX/remote.txt"
check "upload with this fingerprint, describe-images (InvalidAMIID.NotFound) -> CREATE (upload again)" "$(STEPS_SEL=upload plan 0)" "upload=CREATE"

# ================================================================================ 6. rotation after upload (real probes)
# upload collected: image of record ami-0bbb (PCR4 B); the ASG still runs ami-0aaa; the key policy approves only A
st B_PROD_AMI ami-0bbb; st B_PROD_SNAP snap-0bbb; st LP_IMG_ami_0bbb "prod snap-0bbb $P4B"; st LP_AMI_FP "$FN"; BSTATE=stopped; fixtures
ROT="build=SKIP upload=SKIP approve=FIX asg=FIX verify-pcr=CREATE drop-old=CREATE"
check "uploaded, not approved: approve FIX, asg FIX (roll), verify-pcr CREATE, drop-old CREATE" "$(STEPS_SEL="build upload approve asg verify-pcr drop-old" plan 0)" "$ROT"
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" TEST_SOURCE_ONLY=1 bash -c 'source lp/10-deploy.sh; want_approval; echo "$A_PCR4|$A_OLD|$A_ROLES"' 2>&1)
check "approve wants new + old PCR4 (old instance still running)" "$o" "$P4B|$P4A|$ROLE_PROD"
grep -q '^drop-old CREATE .*(after verify-pcr' "$T/msgs.txt" && pass "drop-old waits for verify-pcr" || fail "drop-old waits for verify-pcr"
POL_P4="$P4A $P4B"; fixtures
check "approved old + new: approve SKIP, asg still FIX" "$(STEPS_SEL="approve asg" plan 0)" "approve=SKIP asg=FIX"
RUN_AMI=ami-0bbb; RUN_IID=i-0bbb; LT_AMI=ami-0bbb; fixtures
check "rolled (instance on ami-0bbb): asg SKIP, approve SKIP (old kept until drop-old), verify-pcr CREATE" "$(STEPS_SEL="approve asg verify-pcr" plan 0)" "approve=SKIP asg=SKIP verify-pcr=CREATE"
# verify-pcr: console evidence of i-0bbb
ev() { printf '[   50.1] %s-evidence[100]: %s-EVIDENCE %s\n' "$P" "$(tr a-z A-Z <<<"$P")" "$1"; }
{ ev "begin 2026-10-30T00:00:00Z boot_id=x"; ev "build-info:"; ev "git=abc1234 scheme=b profile=prod"
  ev "cosign_pub_sha256=$(shasum -a 256 "$T/cosign.pub.ref" | cut -d' ' -f1)"; ev "tpm2_pcrread sha384:0,4,7,12,13"; ev "  sha384:"
  ev "    4 : 0x$(tr a-f A-F <<<"$P4B")"; ev "    12: 0x$Z"; ev "    13: 0x$Z"; ev "end"; } > "$T/console-ok.txt"
CONSOLE="$T/console-ok.txt"; fixtures
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" TEST_SOURCE_ONLY=1 bash -c 'source lp/10-deploy.sh; do_verify_pcr' 2>&1); rc=$?
check "verify-pcr: console PCR4 == reference -> ok, LP_PCR_VERIFIED recorded" "$rc $(grep -c '^LP_PCR_VERIFIED=i-0bbb$' "$R/.state/state.env")" "0 1"
sed "s/0x$(tr a-f A-F <<<"$P4B")/0x$(tr a-f A-F <<<"$P4C")/" "$T/console-ok.txt" > "$T/console-bad.txt"; CONSOLE="$T/console-bad.txt"; fixtures
cp "$R/.state/state.env" "$T/st.bak"; grep -v '^LP_PCR_VERIFIED=' "$T/st.bak" > "$R/.state/state.env"
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" TEST_SOURCE_ONLY=1 bash -c 'source lp/10-deploy.sh; do_verify_pcr' 2>&1); rc=$?
check "verify-pcr: PCR4 mismatch -> stops (rc != 0), nothing recorded" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'PCR4 mismatch' <<<"$o") $(grep -c '^LP_PCR_VERIFIED=i-0bbb$' "$R/.state/state.env")" "stop 1 0"
cp "$T/st.bak" "$R/.state/state.env"; CONSOLE="$T/console-ok.txt"; fixtures
check "verified: verify-pcr SKIP, drop-old CREATE" "$(STEPS_SEL="verify-pcr drop-old" plan 0)" "verify-pcr=SKIP drop-old=CREATE"
grep -q '^drop-old CREATE .*deregister ami-0aaa' "$T/msgs.txt" && ! grep '^drop-old' "$T/msgs.txt" | tail -1 | grep -q 'after verify-pcr' \
  && pass "drop-old: drop PCR4 A, deregister ami-0aaa (verify-pcr passed)" || fail "drop-old message ($(grep '^drop-old' "$T/msgs.txt" | tail -1))"
# dropped: registry has only ami-0bbb, the policy approves only B
grep -v '^LP_IMG_ami_0aaa=' "$R/.state/state.env" > "$T/s" && mv "$T/s" "$R/.state/state.env"; POL_P4=$P4B; fixtures
check "dropped: approve SKIP, drop-old SKIP" "$(STEPS_SEL="approve drop-old" plan 0)" "approve=SKIP drop-old=SKIP"
POL_P4="$P4A $P4B"; fixtures
check "old PCR4 still in the policy (registry clean) -> drop-old CREATE" "$(STEPS_SEL="drop-old" plan 0)" "drop-old=CREATE"

# ================================================================================ 7. switch rotation: roles of old + new image
lpenv true; defaults; deployed_state
st B_LAB_AMI ami-0ccc; st B_LAB_SNAP snap-0ccc; st B_LAB_PCR4 "$P4C"; st B_LAB_PCR12 "$Z"; st LP_IMG_ami_0ccc "lab snap-0ccc $P4C"
st B_LAB_ROLE_ARN "$ROLE_LAB"; FL=$(fp); st LP_BUILD_FP "$FL"; st LP_AMI_FP "$FL"; st LP_AMI_VAR lab
LAB_ROLE=present; fixtures
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" TEST_SOURCE_ONLY=1 bash -c 'source lp/10-deploy.sh; want_approval; echo "$A_PCR4|$A_OLD|$A_ROLES"' 2>&1)
check "switch uploaded: approve wants lab PCR4 + old prod PCR4, lab role + prod role" "$o" "$P4C|$P4A|$ROLE_LAB $ROLE_PROD"
check "switch uploaded: build/upload/instance-role SKIP, approve/asg FIX" "$(STEPS_SEL="build upload instance-role approve asg" plan 0)" "build=SKIP upload=SKIP instance-role=SKIP approve=FIX asg=FIX"
grep -q "^asg FIX .*$P-b-lab-role" "$T/msgs.txt" && pass "switch: the new launch template version uses the lab role" || fail "switch: asg message ($(grep '^asg' "$T/msgs.txt" | tail -1))"

# ================================================================================ 8. do_approve / do_drop_old (infra scripts stubbed)
cat > "$R/infra/70-release-key.sh" <<EOS
#!/bin/bash
set -a; . "$R/.state/state.env"; set +a
echo "70 \$* ROLE_ARNS=\$ROLE_ARNS EXTRA_PCR4=\$EXTRA_PCR4" >> "$FX/infra.txt"
v=\$(tr a-z A-Z <<<"B_\$2_PCR4"); bash "$T/mkpol.sh" "\${!v} \$EXTRA_PCR4" "\$ROLE_ARNS"
EOS
printf '#!/bin/bash\necho "95 $*" >> "%s/infra.txt"\n' "$FX" > "$R/infra/95-prune-amis.sh"
lpenv; defaults; deployed_state; echo "# changed" >> "$R/image/common/config.sh"; FN=$(fp)
st LP_BUILD_FP "$FN"; st B_PROD_PCR4 "$P4B"; st B_PROD_AMI ami-0bbb; st B_PROD_SNAP snap-0bbb; st LP_IMG_ami_0bbb "prod snap-0bbb $P4B"; st LP_AMI_FP "$FN"
fixtures; : > "$FX/infra.txt"
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" TEST_SOURCE_ONLY=1 bash -c 'source lp/10-deploy.sh; sleep() { :; }; do_approve' 2>&1); rc=$?
check "do_approve: 70-release-key with old PCR4 as EXTRA, prod role; ${S:-B}_OLD_PCR4 recorded" \
  "$rc|$(cat "$FX/infra.txt")|$(grep -c "^B_OLD_PCR4=$P4A\$" "$R/.state/state.env")" "0|70 b prod ROLE_ARNS=$ROLE_PROD EXTRA_PCR4=$P4A|1"
check "after do_approve: approve SKIP" "$(STEPS_SEL=approve plan 0)" "approve=SKIP"
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" TEST_SOURCE_ONLY=1 bash -c 'source lp/10-deploy.sh; do_drop_old' 2>&1); rc=$?
check "do_drop_old before the roll / verify-pcr: refuses" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'verify-pcr has not passed' <<<"$o")" "stop 1"
RUN_AMI=ami-0bbb; RUN_IID=i-0bbb; LT_AMI=ami-0bbb; POL_P4="$P4A $P4B"; fixtures; st LP_PCR_VERIFIED i-0bbb; : > "$FX/infra.txt"
o=$(cd "$R" && LP_ENV="$R/lp/lp.env" TEST_SOURCE_ONLY=1 bash -c 'source lp/10-deploy.sh; do_drop_old' 2>&1); rc=$?
check "do_drop_old: policy back to the new PCR4 only, prune ami-0aaa, registry + B_OLD_PCR4 cleared" \
  "$rc|$(tr '\n' ';' < "$FX/infra.txt")|$(grep -c '^LP_IMG_ami_0aaa=\|^B_OLD_PCR4=' "$R/.state/state.env")|$(grep -c '^LP_IMG_ami_0bbb=' "$R/.state/state.env")" \
  "0|70 b prod ROLE_ARNS=$ROLE_PROD EXTRA_PCR4=;95 ami-0aaa;|0|1"
check "after do_drop_old: approve SKIP, drop-old SKIP" "$(STEPS_SEL="approve drop-old" plan 0)" "approve=SKIP drop-old=SKIP"

# ================================================================================ fix round 1
# fn '<code>': run <code> with the functions of lp/10-deploy.sh sourced (sleep is a no-op that counts in $T/sleeps); sets o, rc
fn() { : > "$T/sleeps"; o=$(cd "$R" && LP_ENV="$R/lp/lp.env" TEST_SOURCE_ONLY=1 bash -c 'source lp/10-deploy.sh; sleep() { echo x >> "'"$T"'/sleeps"; }; '"$1" 2>&1); rc=$?; }
sleeps() { wc -l < "$T/sleeps" | tr -d ' '; }
calls() { grep -c -- "$1" "$FX/calls.log" || true; }
cp "$SRC/infra/70-release-key.sh" "$R/infra/70-release-key.sh"; cp "$SRC/infra/95-prune-amis.sh" "$R/infra/95-prune-amis.sh"

# ---- 9. (fix 1) INSTANCE_TYPE-only change / instance profile: the running instance's type and profile count
lpenv; echo "INSTANCE_TYPE=m8a.xlarge" >> "$R/lp/lp.env"; defaults; deployed_state; fixtures
check "INSTANCE_TYPE changed: no rebuild, launch template differs -> asg FIX, verify-pcr CREATE" \
  "$(STEPS_SEL="build upload approve asg verify-pcr" plan 0)" "build=SKIP upload=SKIP approve=SKIP asg=FIX verify-pcr=CREATE"
LT_TYPE=m8a.xlarge; fixtures
check "INSTANCE_TYPE: new launch template version pinned, instance still m8a.large -> asg FIX (stale instance)" "$(STEPS_SEL="asg" plan 0)" "asg=FIX"
grep '^asg FIX' "$T/msgs.txt" | tail -1 | grep -q 'i-0aaa ami-0aaa m8a.large' && pass "asg FIX names the stale instance and its type" || fail "asg FIX message ($(grep '^asg' "$T/msgs.txt" | tail -1))"
fn 'stale_instances; echo "cur=[$(cur_iid)]"'
check "INSTANCE_TYPE: stale_instances lists the old instance, cur_iid empty" "$o" "i-0aaa ami-0aaa m8a.large $P-b-role
cur=[]"
RUN_IID=i-0new; RUN_TYPE=m8a.xlarge; fixtures
check "INSTANCE_TYPE: replacement on m8a.xlarge InService -> asg SKIP, verify-pcr CREATE (new instance)" "$(STEPS_SEL="asg verify-pcr" plan 0)" "asg=SKIP verify-pcr=CREATE"
lpenv; defaults; deployed_state; RUN_PROF=$P-b-lab-role; fixtures
check "instance runs another instance profile than the pinned version -> asg FIX, verify-pcr CREATE" "$(STEPS_SEL="asg verify-pcr" plan 0)" "asg=FIX verify-pcr=CREATE"
fn 'ASG_ACT=wait; do_asg'
check "do_asg waits while the instance has the old profile (60 polls, then stops)" "$([ $rc -ne 0 ] && echo stop) $(sleeps) $(grep -c 'stale one still there' <<<"$o")" "stop 60 1"
fn 'do_drop_old'
check "do_drop_old refuses while an instance with another profile runs" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'verify-pcr has not passed\|stale instance' <<<"$o")" "stop 1"
RUN_PROF=$P-b-role; fixtures
check "instance profile back to the pinned one -> asg SKIP" "$(STEPS_SEL="asg" plan 0)" "asg=SKIP"

# ---- 10. (fix 1) infra/60-asg.sh: terminates (no decrement) an instance that differs in AMI, type or profile
FX2="$T/fx2"; BIN2="$T/bin2"; mkdir -p "$FX2/after" "$BIN2"
cat > "$BIN2/aws" <<EOS
#!/bin/bash
"$BIN/aws" "\$@"; rc=\$?
[ "\$1 \$2" != "autoscaling terminate-instance-in-auto-scaling-group" ] || cp "$FX2/after/"*.json "$FX2/"
exit \$rc
EOS
chmod +x "$BIN2/aws"
f2() { printf '%s\n' "$2" > "$FX2/$1.json"; }
mk60() {   # mk60 <old type> <old profile> [console error]: ASG lists i-0old (ami-0aaa); after a terminate: i-0new
  rm -f "$FX2"/*.json "$FX2/after"/*.json; : > "$FX2/calls.log"
  local inst='[{"match":{"--instance-ids":"i-0old"},"out":{"Reservations":[{"Instances":[{"ImageId":"ami-0aaa","InstanceType":"'$1'","IamInstanceProfile":{"Arn":"arn:aws:iam::'$A':instance-profile/'$2'"}}]}]}},
    {"match":{"--instance-ids":"i-0new"},"out":{"Reservations":[{"Instances":[{"ImageId":"ami-0aaa","InstanceType":"'$NEWT'","IamInstanceProfile":{"Arn":"arn:aws:iam::'$A':instance-profile/'$NEWP'"}}]}]}}]'
  f2 ec2.describe-instances "$inst"
  f2 ec2.describe-security-groups '[{"match":{},"out":{"SecurityGroups":[{"GroupId":"sg-1"}]}}]'
  f2 ec2.describe-tags '[{"match":{},"out":{"Tags":[{"Value":"'$P'"}]}}]'
  f2 autoscaling.describe-tags '[{"match":{},"out":{"Tags":[{"Value":"'$P'"}]}}]'
  f2 ec2.describe-launch-templates '[{"match":{},"out":{"LaunchTemplates":[{"LaunchTemplateId":"lt-1"}]}}]'
  f2 ec2.create-launch-template-version '[{"match":{},"out":{"LaunchTemplateVersion":{"VersionNumber":4}}}]'
  f2 ec2.modify-launch-template '[{"match":{},"out":{}}]'
  f2 autoscaling.update-auto-scaling-group '[{"match":{},"out":{}}]'
  f2 autoscaling.terminate-instance-in-auto-scaling-group '[{"match":{},"out":{"Activity":{"Description":"Terminating i-0old"}}}]'
  f2 autoscaling.describe-auto-scaling-groups '[{"match":{},"out":{"AutoScalingGroups":[{"Instances":[{"InstanceId":"i-0old","LifecycleState":"InService"}]}]}}]'
  printf '%s\n' '[{"match":{},"out":{"AutoScalingGroups":[{"Instances":[{"InstanceId":"i-0new","LifecycleState":"InService"}]}]}}]' > "$FX2/after/autoscaling.describe-auto-scaling-groups.json"
  if [ -n "${3:-}" ]; then f2 ec2.get-console-output '[{"match":{},"error":"'"$3"'"}]'
  else f2 ec2.get-console-output '[{"match":{},"out":{"Output":"'"$(tr a-z A-Z <<<"$P")"'-EVIDENCE end\n"}}]'; fi
  f2 ec2.describe-images '[{"match":{},"out":{"Images":[{}]}}]'
  f2 ec2.describe-instance-types '[{"match":{},"out":{"InstanceTypes":[{}]}}]'
}
run60() {   # run60 <profile> <type>: infra/60-asg.sh b prod <type> with ASG_NAME=<P>-b-asg PROFILE=<profile>
  o=$(cd "$R" && AWS_STUB_DIR="$FX2" PATH="$BIN2:$PATH" ASG_NAME="$P-b-asg" PROFILE="$1" bash infra/60-asg.sh b prod "$2" 2>&1); rc=$?
  TERM_CALLS=$(grep -c '^autoscaling terminate-instance-in-auto-scaling-group --instance-id=i-0old --no-should-decrement-desired-capacity=' "$FX2/calls.log" || true)
  IIDREC=$(sed -n 's/^B_PROD_IID=//p' "$R/.state/state.env")
}
lpenv; defaults; deployed_state
NEWT=m8a.xlarge; NEWP=$P-b-role; mk60 m8a.large "$P-b-role"; run60 prod m8a.xlarge
check "60-asg: type differs -> terminate i-0old without decrement, wait, replacement i-0new recorded" "$rc $TERM_CALLS $IIDREC" "0 1 i-0new"
NEWT=m8a.large; NEWP=$P-b-lab-role; mk60 m8a.large "$P-b-role"; run60 lab m8a.large
check "60-asg: profile differs -> terminate i-0old without decrement, replacement i-0new recorded" "$rc $TERM_CALLS $IIDREC" "0 1 i-0new"
NEWT=m8a.large; NEWP=$P-b-role; mk60 m8a.large "$P-b-role"; run60 prod m8a.large
check "60-asg: AMI, type and profile match -> no terminate, i-0old kept" "$rc $TERM_CALLS $IIDREC" "0 0 i-0old"
mk60 m8a.large "$P-b-role" "AccessDenied: not authorized to perform ec2:GetConsoleOutput"; run60 prod m8a.large
check "60-asg: console read AccessDenied -> stops with the error (not swallowed)" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'get-console-output i-0old: .*AccessDenied' <<<"$o")" "stop 1"

# ---- 11. (fix 2) console reads: only not-found means "no output yet"
lpenv; defaults; deployed_state; CONSOLE_ERR="AccessDenied: You are not authorized to perform this operation."; fixtures
fn 'do_verify_pcr'
check "verify-pcr: console AccessDenied stops at once with the real error (no polling)" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'AccessDenied' <<<"$o") $(sleeps)" "stop 1 0"
CONSOLE_ERR="Throttling: Rate exceeded"; fixtures; fn 'do_verify_pcr'
check "verify-pcr: console Throttling stops with the real error" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'Throttling' <<<"$o") $(sleeps)" "stop 1 0"
CONSOLE_ERR="InvalidInstanceID.NotFound: The instance ID 'i-0aaa' does not exist"; fixtures; fn 'do_verify_pcr'
check "verify-pcr: console NotFound = no output yet: polls 60 times, then stops" "$([ $rc -ne 0 ] && echo stop) $(sleeps) $(grep -c 'no complete' <<<"$o")" "stop 60 1"
CONSOLE_ERR="AccessDenied: You are not authorized to perform this operation."; fixtures; fn 'do_smoke'
check "smoke: console AccessDenied stops at once with the real error" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'AccessDenied' <<<"$o") $(sleeps)" "stop 1 0"

# ---- 12. (fix 4) failed verify-pcr: message, rerun repeats it, drop-old refuses
lpenv; defaults; deployed_state; echo "# changed" >> "$R/image/common/config.sh"; FN=$(fp)
st LP_BUILD_FP "$FN"; st B_PROD_PCR4 "$P4B"; st B_PROD_AMI ami-0bbb; st B_PROD_SNAP snap-0bbb; st LP_IMG_ami_0bbb "prod snap-0bbb $P4B"; st LP_AMI_FP "$FN"
grep -v '^LP_PCR_VERIFIED=' "$R/.state/state.env" > "$T/s" && mv "$T/s" "$R/.state/state.env"
RUN_AMI=ami-0bbb; RUN_IID=i-0bbb; LT_AMI=ami-0bbb; POL_P4="$P4A $P4B"; CONSOLE="$T/console-bad.txt"
LT_ALL='[{"VersionNumber":2,"LaunchTemplateData":{"ImageId":"ami-0aaa"}},{"VersionNumber":3,"LaunchTemplateData":{"ImageId":"ami-0bbb"}}]'; fixtures
fn 'do_verify_pcr'; o1="$o"
check "verify-pcr mismatch: stops, says the instance cannot decrypt, both PCR4 stay approved, no rollback promised" \
  "$([ $rc -ne 0 ] && echo stop) $(grep -c 'cannot decrypt (fail-safe' <<<"$o") $(grep -c 'Both PCR4 values (old and new image) stay approved' <<<"$o") $(grep -c 'no automatic rollback' <<<"$o")" "stop 1 1 1"
grep -qF "aws autoscaling update-auto-scaling-group --auto-scaling-group-name $P-b-asg --launch-template LaunchTemplateId=lt-1,Version=2" <<<"$o" \
  && grep -qF "terminate-instance-in-auto-scaling-group --instance-id i-0bbb --no-should-decrement-desired-capacity" <<<"$o" \
  && pass "verify-pcr mismatch: exact manual rollback (pin version 2 = ami-0aaa, terminate i-0bbb)" || fail "rollback hint ($(grep -o 'roll back by hand.*' <<<"$o" | cut -c1-300))"
check "verify-pcr failed: rerun probes verify-pcr CREATE again, approve SKIP (old + new approved), drop-old waits" \
  "$(STEPS_SEL="approve verify-pcr drop-old" plan 0)" "approve=SKIP verify-pcr=CREATE drop-old=CREATE"
grep '^drop-old' "$T/msgs.txt" | tail -1 | grep -q 'after verify-pcr' && pass "drop-old message: after verify-pcr" || fail "drop-old message ($(grep '^drop-old' "$T/msgs.txt" | tail -1))"
fn 'do_verify_pcr'
check "rerun: verify-pcr fails the same way, nothing recorded" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'PCR4 mismatch' <<<"$o") $(grep -c '^LP_PCR_VERIFIED=' "$R/.state/state.env") $([ "$(grep -o 'verify-pcr FAILED.*' <<<"$o")" = "$(grep -o 'verify-pcr FAILED.*' <<<"$o1")" ] && echo same)" "stop 1 0 same"
: > "$FX/calls.log"; fn 'do_drop_old'
check "drop-old refuses after the failed verify-pcr (no key policy / AMI change)" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'verify-pcr has not passed' <<<"$o") $(grep -cE '^(kms put-key-policy|ec2 deregister-image)' "$FX/calls.log")" "stop 1 0"
sed "s/0x$(tr a-f A-F <<<"$P4B")/0x$(tr a-f A-F <<<"$P4A")/" "$T/console-ok.txt" > "$T/console-old.txt"; CONSOLE="$T/console-old.txt"; fixtures
fn 'do_verify_pcr'
check "verify-pcr: live PCR4 == the old approved PCR4 -> stops and warns that it CAN decrypt" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'CAN decrypt' <<<"$o")" "stop 1"

# ---- 13. (fix 3) delete_other_role: references, foreign instance profile, list errors
lpenv true; defaults; deployed_state
st B_LAB_AMI ami-0ccc; st B_LAB_SNAP snap-0ccc; st B_LAB_PCR4 "$P4C"; st B_LAB_PCR12 "$Z"; st LP_IMG_ami_0ccc "lab snap-0ccc $P4C"
st B_LAB_ROLE_ARN "$ROLE_LAB"; FL=$(fp); st LP_BUILD_FP "$FL"; st LP_AMI_FP "$FL"; st LP_AMI_VAR lab
LAB_ROLE=present; LT_AMI=ami-0ccc; LT_ROLE=$P-b-lab-role
LT_ALL='[{"VersionNumber":1,"LaunchTemplateData":{"IamInstanceProfile":{"Name":"'$P'-b-role"}}},{"VersionNumber":2,"LaunchTemplateData":{"IamInstanceProfile":{"Arn":"arn:aws:iam::'$A':instance-profile/'$P'-b-role"}}},{"VersionNumber":3,"LaunchTemplateData":{"IamInstanceProfile":{"Name":"'$P'-b-lab-role"}}}]'
fixtures; : > "$FX/calls.log"; cp "$R/.state/state.env" "$T/st13"
fn 'delete_other_role'
check "delete_other_role: only old non-default versions use the prod profile -> logged as stale, role + profile deleted" \
  "$rc $(grep -c 'stale version, unusable after drop-old' <<<"$o") $(calls "^iam remove-role-from-instance-profile --instance-profile-name=$P-b-role") $(calls "^iam delete-instance-profile --instance-profile-name=$P-b-role") $(calls "^iam delete-role --role-name=$P-b-role") $(grep -c '^B_ROLE_ARN=' "$R/.state/state.env")" "0 2 1 1 1 0"
check "delete_other_role: instance profile tag checked before the role is removed from it" \
  "$(grep -nE "^iam (list-instance-profile-tags|remove-role-from-instance-profile)" "$FX/calls.log" | cut -d' ' -f2 | tr '\n' ' ')" "list-instance-profile-tags remove-role-from-instance-profile "
rd() { cp "$T/st13" "$R/.state/state.env"; fixtures; : > "$FX/calls.log"; fn 'delete_other_role'; DEL=$(grep -cE '^iam (delete-|detach-|remove-)' "$FX/calls.log" || true); }
LT_DEF=2; rd
check "delete_other_role: the DEFAULT version of $P-b-asg uses the prod profile -> refuses, names it, nothing deleted" \
  "$([ $rc -ne 0 ] && echo stop) $(grep -c "launch template $P-b-asg (lt-1) version 2 (default)" <<<"$o") $DEL" "stop 1 0"
LT_DEF=3; LT_ROLE=$P-b-role; rd
check "delete_other_role: an ASG's pinned version uses the prod profile -> refuses, names the ASG, nothing deleted" \
  "$([ $rc -ne 0 ] && echo stop) $(grep -c "ASG $P-b-asg (launch template lt-1 version 3) uses $P-b-role" <<<"$o") $DEL" "stop 1 0"
LT_ROLE=$P-b-lab-role; PROF_USERS='[{"Instances":[{"InstanceId":"i-0zzz"}]}]'; rd
check "delete_other_role: an instance uses the prod profile -> refuses, nothing deleted" "$([ $rc -ne 0 ] && echo stop) $(grep -c "instance(s) i-0zzz use $P-b-role" <<<"$o") $DEL" "stop 1 0"
PROF_USERS='[]'; ROLE_IPS='["'$P'-b-role","x-foreign"]'; rd
check "delete_other_role: the role is also in a foreign instance profile -> refuses before any change" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'x-foreign, which is tagged Project=other' <<<"$o") $DEL" "stop 1 0"
ROLE_IPS='["'$P'-b-role"]'; cp "$T/st13" "$R/.state/state.env"; fixtures; fx iam.list-role-policies '[{"match":{},"error":"AccessDenied: not authorized to perform iam:ListRolePolicies"}]'
: > "$FX/calls.log"; fn 'delete_other_role'; DEL=$(grep -cE '^iam (delete-|detach-|remove-)' "$FX/calls.log" || true)
check "delete_other_role: a failing list call stops with the error (not read as empty), nothing deleted" "$([ $rc -ne 0 ] && echo stop) $(grep -c 'list-role-policies.*AccessDenied' <<<"$o") $DEL" "stop 1 0"

# ---- 14. (fix 5) NOTFOUND_RE: only real not-found codes are "absent"; fingerprint computed once per run
lpenv; defaults; deployed_state; fixtures
qc() { fx zz.err '[{"match":{},"error":"'"$1"': some message"}]'; fn 'q x aws zz err; echo "absent[$x]"'; grep -q '^absent\[\]$' <<<"$o" && echo absent || echo error; }
QR=""; for c in InvalidInstanceID.NotFound InvalidAMIID.NotFound InvalidLaunchTemplateId.NotFound InvalidLaunchTemplateName.NotFoundException \
                InvalidLaunchTemplateId.VersionNotFound NoSuchEntity NotFoundException ResourceNotFoundException ParameterNotFound NoSuchBucket 404; do QR="$QR $(qc "$c")"; done
check "q: not-found codes -> absent" "$QR" "$(printf ' absent%.0s' $(seq 1 11))"
QR=""; for c in InvalidInstanceID.Malformed InvalidLaunchTemplateName.MalformedException InvalidAMIID.Malformed AccessDenied Throttling ValidationError StubNoFixture; do QR="$QR $(qc "$c")"; done
check "q: *.Malformed / AccessDenied / Throttling / validation -> error (stops)" "$QR" "$(printf ' error%.0s' $(seq 1 7))"
fx zz.err '[{"match":{},"error":"AccessDenied: User is not authorized; resource does not exist or Not Found"}]'; fn 'q x aws zz err; echo "absent[$x]"'
check "q: 'does not exist' / 'Not Found' in the message of another error is not a not-found" "$(grep -c '^absent' <<<"$o")" "0"
# qt: tag reads of a resource that may not be ours (ReadKmsOwn: ops reads only keys tagged Project=<P>)
fx zz.err '[{"match":{},"error":"AccessDeniedException: User is not authorized to perform: kms:ListResourceTags"}]'
fn 'RETRY_DENIED_N=3 qt x aws zz err; echo "v[$x]"'
check "qt: AccessDenied -> retried (new key tag), then empty (= not ours)" "$(grep -c '^v\[\]$' <<<"$o") $(sleeps)" "1 2"
fx zz.err '[{"match":{},"error":"NotFoundException: no such key"}]'; fn 'qt x aws zz err; echo "v[$x]"'
check "qt: not found -> empty, no retry" "$(grep -c '^v\[\]$' <<<"$o") $(sleeps)" "1 0"
fx zz.err '[{"match":{},"error":"ThrottlingException: slow down"}]'; fn 'qt x aws zz err; echo "v[$x]"'
check "qt: other errors stop" "$([ $rc -ne 0 ] && echo stop) $(grep -c '^v\[' <<<"$o") $(sleeps)" "stop 0 0"
fx kms.list-resource-tags '[{"match":{},"error":"AccessDeniedException: User is not authorized to perform: kms:ListResourceTags"}]'
fn 'probe_release_key'
check "release-key probe: alias points to a key ops may not read (foreign tag) -> refuses it as not ours" \
  "$([ $rc -ne 0 ] && echo stop) $(grep -c "alias/$P-b-release exists but its key is not tagged Project=$P (not ours" <<<"$o") $(sleeps)" "stop 1 9"
fixtures
fn 'eval "$(declare -f lp_build_fp | sed "1s/lp_build_fp/lp_build_fp_real/")"; lp_build_fp() { echo x >> "'"$T"'/fpcalls"; lp_build_fp_real; }
    : > "'"$T"'/fpcalls"; for s in $STEPS; do "probe_${s//-/_}"; done; echo "after-probes $(wc -l < "'"$T"'/fpcalls")"; reload_state; probe_build; echo "after-reload $(wc -l < "'"$T"'/fpcalls")"'
check "fingerprint: computed once for all 15 probes, again after reload_state" "$(grep -E '^after-' <<<"$o" | tr -s ' ' | tr '\n' ';')" "after-probes 1;after-reload 2;"

# ---- 15. (live 2026-10-31) wait_ssm_online (infra/lib.sh, build host): AccessDenied right after the admin attached the ops
# policies (IAM propagation in SSM) is logged and polled again; other errors stop; never Online -> fails after n polls
wso() { : > "$T/wso"; fn 'aws() { echo x >> "'"$T"'/wso"; n=$(wc -l < "'"$T"'/wso"); if [ "$n" -le '"$1"' ]; then echo "An error occurred '"$2"'" >&2; return 254; fi; echo '"$3"'; }
    p=$(wait_ssm_online i-0123456789abcdef0 '"${4:-40}"' 15) && echo "online[$p]" || echo "notonline[$p]"'; }
wso 2 "(AccessDeniedException) when calling the DescribeInstanceInformation operation: User x is not authorized to perform: ssm:DescribeInstanceInformation" Online
check "wait_ssm_online: AccessDenied twice (IAM propagation) -> logged, polled again, Online" \
  "$(grep -c '^online\[Online\]$' <<<"$o") $(grep -c "AccessDenied for 'ssm describe-instance-information'" <<<"$o") $(sleeps)" "1 2 2"
wso 1 "(ThrottlingException) when calling the DescribeInstanceInformation operation: Rate exceeded" Online
check "wait_ssm_online: another error stops at once with the error" \
  "$(grep -c '^online' <<<"$o") $(grep -c 'ThrottlingException' <<<"$o") $(sleeps)" "0 1 0"
wso 0 x None 3
check "wait_ssm_online: never Online -> fails after the polls" "$(grep -c '^notonline\[None\]$' <<<"$o") $(sleeps)" "1 2"

# ---- 16. evidence re-printed: the parser takes the LAST complete block; own apps WARN (never fail)
lpenv; defaults; deployed_state; RUN_AMI=ami-0aaa; RUN_IID=i-0aaa
evb() {   # evb <seq> <pcr4> [extra evidence lines...]: one block of the console sample (seq "" = older image)
  local q="$1" p4="$2"; shift 2
  ev "begin 2026-10-30T00:0$q:00Z boot_id=x${q:+ seq=$q}"; ev "build-info:"; ev "git=abc1234 scheme=b profile=prod"
  ev "cosign_pub_sha256=$(shasum -a 256 "$T/cosign.pub.ref" | cut -d' ' -f1)"; ev "tpm2_pcrread sha384:0,4,7,12,13"; ev "  sha384:"
  ev "    4 : 0x$(tr a-f A-F <<<"$p4")"; ev "    12: 0x$Z"; ev "    13: 0x$Z"
  local l; for l in "$@"; do ev "$l"; done
}
noise() { local nl; for nl in $(seq 1 "$1"); do printf '[  120.%03d] java[777]: \tat org.springframework.boot.SpringApplication.run(SpringApplication.java:%s)\n' "$nl" "$nl"; done; }
{ evb 1 "$P4C"; ev "end"; noise 200; evb 2 "$P4A"; ev "end"; noise 5; evb 3 "$P4C"; } > "$T/console-multi.txt"
CONSOLE="$T/console-multi.txt"; fixtures; grep -v '^LP_PCR_VERIFIED=' "$R/.state/state.env" > "$T/s" && mv "$T/s" "$R/.state/state.env"
fn 'do_verify_pcr'
check "verify-pcr: blocks seq=1 (other PCR4), 200 lines of noise, seq=2 (reference), seq=3 incomplete -> the last COMPLETE block passes" \
  "$rc $(grep -c '^LP_PCR_VERIFIED=i-0aaa$' "$R/.state/state.env") $(sleeps)" "0 1 0"
fn 'evidence_block i-0aaa | grep -m1 begin'
check "evidence_block: begin line of the block it took (seq=2)" "$o" "$(tr a-z A-Z <<<"$P")-EVIDENCE begin 2026-10-30T00:02:00Z boot_id=x seq=2"
{ noise 3; evb "" "$P4A"; ev "end"; noise 3; } > "$T/console-first.txt"; CONSOLE="$T/console-first.txt"; fixtures
fn 'do_verify_pcr'; check "verify-pcr: the single first-boot block (older image, no seq=) is accepted" "$rc" "0"
{ ev "    4 : 0x$(tr a-f A-F <<<"$P4A")"; ev "    12: 0x$Z"; ev "end"; noise 3; evb 5 "$P4A"; } > "$T/console-cut.txt"; CONSOLE="$T/console-cut.txt"; fixtures
fn 'do_verify_pcr'
check "verify-pcr: only the tail of a flushed block + an incomplete one -> no complete block (polls, then the 'no complete' stop)" \
  "$([ $rc -ne 0 ] && echo stop) $(sleeps) $(grep -c 'no complete' <<<"$o")" "stop 60 1"
# own apps (APPS without the demo apps): unit state, restarts, last keyd result / deny from the evidence
lpenv false "wallet web trade-svc"; defaults; deployed_state
CUSTD="keyd last-deny app=trade-svc secret=trade-svc.datasource.credential reason=internal ts=2026-10-30T00:03:00Z detail=ClientError(?An error occurred (ResourceNotFoundException) when calling the GetSecretValue operation: Secrets Manager can?t find the specified secret.?)"
{ evb 4 "$P4A" "is-active app-trade-svc.service: activating/auto-restart" "is-active app-wallet.service: active/running" "is-active app-web.service: active/running" \
    "restarts app-trade-svc.service: 12" "restarts app-wallet.service: 0" "keyd results per app (this boot):" "keyd deny app=trade-svc n=13" "keyd allow app=wallet n=1" \
    "keyd last app=trade-svc result=deny secret=trade-svc.datasource.credential ts=2026-10-30T00:03:00Z" "keyd last app=wallet result=allow secret=wallet ts=x" "$CUSTD"; ev "end"
  for a in wallet web; do printf '[  130.1] demo-app[42]: {"event": "demo", "secret": "%s", "version": "1", "status": 200, "sha256": "%s", "len": 2}\n' "$a" "$(shasum -a 256 "$R/.state/b-$a.txt" | cut -d' ' -f1)"; done
} > "$T/console-cust.txt"
CONSOLE="$T/console-cust.txt"; fixtures
fn 'app_check "$(lp_evidence_last "$EVID" < "'"$T"'/console-cust.txt")"; printf "%s" "$APP_LINES"; echo "n=$APP_NWARN"'
check "app_check: trade-svc crash-looping + keyd internal ResourceNotFoundException -> WARN with the cause and the exact fix (seal + restart), demo apps not checked" \
  "$(grep -c "^WARN app trade-svc: not active (activating/auto-restart), 12 automatic restart(s) this boot; keyd internal for secret trade-svc.datasource.credential (ClientError(?An error occurred (ResourceNotFoundException) .*) = $P/b-trade-svc.datasource.credential does not exist in Secrets Manager (not sealed)\$" <<<"$o") $(grep -cF "     if it reads a secret that is not sealed yet: lp/biz/seal.sh --app trade-svc --secret trade-svc.datasource.credential, then on the instance systemctl restart app-trade-svc (or replace the instance); app log: journalctl -u app-trade-svc -b" <<<"$o") $(grep -cE 'app (wallet|web)' <<<"$o") $(grep '^n=' <<<"$o")" "1 1 0 n=1"
fn 'do_smoke; echo "smoke rc=$?"'
check "do_smoke: demo apps 200 -> smoke passes (rc 0, LP_SMOKE_OK) although the own app is down; the WARN + hint are logged" \
  "$rc $(grep -c '^smoke rc=0$' <<<"$o") $(grep -c 'smoke (own apps): WARN app trade-svc: not active' <<<"$o") $(grep -c 'smoke (own apps):      if it reads a secret that is not sealed yet: lp/biz/seal.sh --app trade-svc --secret trade-svc.datasource.credential' <<<"$o") $(grep -c '^LP_SMOKE_OK=' "$R/.state/state.env")" "0 1 1 1 1"
fn 'summary'
check "summary (smoke skipped this run): own apps line with the WARN count, the WARN and the seal hint" \
  "$(grep -c "^own apps       : trade-svc (boot evidence of i-0aaa) - 1 WARN, the deploy itself is complete\$" <<<"$o") $(grep -c '^  WARN app trade-svc: not active' <<<"$o") $(grep -c '^       if it reads a secret that is not sealed yet: lp/biz/seal.sh --app trade-svc' <<<"$o")" "1 1 1"
sed -e 's/activating\/auto-restart/active\/running/' -e 's/restarts app-trade-svc.service: 12/restarts app-trade-svc.service: 0/' \
    -e 's/keyd last app=trade-svc result=deny/keyd last app=trade-svc result=allow/' "$T/console-cust.txt" > "$T/console-fixed.txt"
CONSOLE="$T/console-fixed.txt"; fixtures; fn 'summary'
check "summary after seal + restart (active, 0 restarts, last keyd result allow): OK line, no WARN" \
  "$(grep -c '^own apps       : trade-svc (boot evidence of i-0aaa)$' <<<"$o") $(grep -c '^  OK   app trade-svc: active/running, last keyd result: allow$' <<<"$o") $(grep -c WARN <<<"$o")" "1 1 0"
grep -v 'keyd last\|restarts app-' "$T/console-cust.txt" > "$T/console-old.txt"; CONSOLE="$T/console-old.txt"; fixtures; fn 'summary'
check "summary, older image (no per-app lines): not active + keyd deny count -> WARN with '<name>' in the hint" \
  "$(grep -c '^  WARN app trade-svc: not active (activating/auto-restart); keyd deny$' <<<"$o") $(grep -c 'lp/biz/seal.sh --app trade-svc --secret <name>' <<<"$o")" "1 1"
grep -v 'trade-svc' "$T/console-cust.txt" > "$T/console-norel.txt"; CONSOLE="$T/console-norel.txt"; fixtures; fn 'summary'
check "summary, scheme B app without a unit (not released yet) -> INFO, no WARN" "$(grep -c '^  INFO app trade-svc: no app-trade-svc.service in the boot evidence' <<<"$o") $(grep -c WARN <<<"$o")" "1 0"
CONSOLE_ERR="AccessDenied: not authorized"; fixtures; fn 'summary; echo "rc=$?"'
check "summary: console read error -> one WARN line, the summary still completes (never fatal)" "$(grep -c '^  WARN cannot read the console of i-0aaa' <<<"$o") $(grep -c '^rc=0$' <<<"$o") $(grep -c '^clean up' <<<"$o")" "1 1 1"
lpenv; defaults; deployed_state; fixtures; fn 'summary'
check "summary without own apps (APPS = demo apps): no own apps line" "$(grep -c 'own apps' <<<"$o")" "0"

echo "cases: $n, failures: $fails"
[ "$fails" = 0 ]
