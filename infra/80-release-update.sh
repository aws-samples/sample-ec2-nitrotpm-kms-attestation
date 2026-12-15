#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC1090,SC2034,SC2155  # shell variables are used by sourced files, remote scripts and heredocs
# Case 9A: scheme A release of a new image version with zero policy gap.
#   usage: infra/80-release-update.sh a <new-variant> [phase...]
#   phases (default all, in this order): build upload approve refresh drop oldcheck
#   RU_TS=<ts> continues an earlier run (raw log appended; one full run takes longer than 15 minutes, so it is usually run in phases).
# build    VARIANT_PATCH=image/variants/a-<new-variant>.sh infra/20-build.sh a prod <new-variant>
#          (a-prod2.sh: demo-app prints version 2; COLLECT_ONLY / NO_WAIT passed through)
# upload   infra/30-upload.sh a <new-variant>
# approve  remembers the image of record (A_PROD_AMI / _SNAP / _PCR4 / _PCR7 / _PCR12, A_PROD_IID) in
#          .state/release-update-a.env, then EXTRA_PCR4=<old PCR4> infra/70-release-key.sh a <new-variant>
#          (old + new PCR4 approved) and waits 60 s (KMS key policy propagation)
# refresh  new version of launch template $PREFIX-a-prod = its $Default version with ImageId and the root (/dev/xvda)
#          snapshot of the new variant, made the default; update-auto-scaling-group $PREFIX-a-prod to that version NUMBER
#          (pinned: the lp ops policy allows UpdateAutoScalingGroup only with a numbered version, and has no
#          StartInstanceRefresh, lp/policy/README.md), then every InService instance not on the new AMI is terminated
#          through the ASG (terminate-instance-in-auto-scaling-group, desired capacity kept: single instance, terminate
#          then launch); wait (max 14 min) for exactly one InService instance on the new AMI, then the new instance's
#          serial console: PCR4 == new PCR4, demo wallet + web 200 version "2", sha256 as sealed
# drop     infra/70-release-key.sh a <new-variant> (no EXTRA_PCR4: old PCR4 removed), then the new variant becomes the
#          A prod image of record: A_PROD_{AMI,SNAP,PCR4,PCR7,PCR12} := A_<NEW>_*, A_PROD_IID := the refreshed instance
# oldcheck one instance from the OLD AMI in a temporary ASG $PREFIX-a-old (prod instance profile, infra/60-asg.sh):
#          console PCR4 == old PCR4 and demo 403 kms-denied; the ASG + launch template are deleted again
# Every step is timed (TIMING lines). Output: tests/out/release-update-a-<ts>.txt (raw),
# tests/out/release-update-a-summary.md (regenerated after every phase from the raw log).
source "$(dirname "$0")/../tests/lib-e2e.sh"
SCHEME=${1:-}; NEW=${2:-}; shift 2 || true
[ "$SCHEME" = a ] || die "usage: $0 a <new-variant> [phase...]  (scheme B releases do not change the image: ci/sign-release.sh)"
[[ "$NEW" =~ ^[a-z0-9][a-z0-9-]*$ ]] && [ "$NEW" != prod ] && [[ "$NEW" != lab* ]] || die "bad new variant: $NEW"
PHASES=("$@"); [ ${#PHASES[@]} -gt 0 ] || PHASES=(build upload approve refresh drop oldcheck)
S=A; NV=$(tr a-z- A-Z_ <<<"$NEW"); ASG="$PREFIX-a-prod"; OLDASG="$PREFIX-a-old"
RS="$STATE/release-update-a.env"
RU_TS=${RU_TS:-$(date -u +%Y%m%dT%H%M%SZ)}
RAW="$EVD/release-update-a-$RU_TS.txt"; SUM="$EVD/release-update-a-summary.md"; mkdir -p "$EVD"
exec > >(tee -a "$RAW") 2>&1
echo "######## release-update a $NEW run $RU_TS phases ${PHASES[*]} $(date -u +%FT%TZ) git $(git -C "$ROOT" rev-parse --short HEAD)"
die() { log "FAIL: $*"; exit 1; }
for a in wallet web; do [ -f "$STATE/a-$a.txt" ] || die "no local plaintext $STATE/a-$a.txt"; done
SHA_wallet=$(sha_local "$STATE/a-wallet.txt"); SHA_web=$(sha_local "$STATE/a-web.txt")
tm() { echo "TIMING $1 $2s"; }
nv() { local v="A_${NV}_$1"; echo "${!v:-}"; }
rs_load() { [ -f "$RS" ] && . "$RS"; [ "${RU_NEW:-}" = "$NEW" ] || die "no release-update state for $NEW in $RS (run phase approve first)"; }
# demo_check <iid> <version> <status> [reason]: poll the console (max 5 min) until both apps have a demo line;
# prints the lines; ok when the FIRST demo line of each app has <status> (200: + version + sha256; 403: reason)
demo_check() {
  local iid=$1 ver=$2 st=$3 why=${4:-} con l a ok i want
  for i in $(seq 1 30); do
    con=$(console_out "$iid")
    [ "$(grep -a '"event": "demo"' <<<"$con" | grep -ac '"secret": "wallet"')" -ge 1 ] && \
      [ "$(grep -a '"event": "demo"' <<<"$con" | grep -ac '"secret": "web"')" -ge 1 ] && break
    sleep 10
  done
  ok=0
  for a in wallet web; do
    l=$(grep -a '"event": "demo"' <<<"$con" | grep -a "\"secret\": \"$a\"" | head -1 | sed 's/^.*\]: //'); echo "console demo $a (first): $l"
    want="SHA_$a"
    if [ "$st" = 200 ]; then
      [ "$(jq -r .status <<<"$l" 2>/dev/null)" = 200 ] && [ "$(jq -r .version <<<"$l")" = "$ver" ] && [ "$(jq -r .sha256 <<<"$l")" = "${!want}" ] || ok=1
    else
      [ "$(jq -r .status <<<"$l" 2>/dev/null)" = "$st" ] && [ "$(jq -r .reason <<<"$l")" = "$why" ] || ok=1
      [ "$(grep -a '"event": "demo"' <<<"$con" | grep -a "\"secret\": \"$a\"" | sed 's/^.*\]: //' | jq -r .status 2>/dev/null | grep -c '^200$')" = 0 ] || ok=1
    fi
  done
  CON=$con; return $ok
}
con_pcr4() {   # PCR4 of the last complete evidence block in $CON (poll the console until it is there, max 5 min)
  local i
  for i in $(seq 1 30); do grep -q "$EVID end" <<<"$CON" && break; sleep 10; CON=$(console_out "$1"); done
  grep -a "$EVID     4 : 0x" <<<"$CON" | tail -1 | sed 's/.*0x//' | tr A-F a-f
}

ph_build() {
  local t0=$(date +%s); [ -f "$ROOT/image/variants/a-$NEW.sh" ] || die "no image/variants/a-$NEW.sh"
  VARIANT_PATCH=image/variants/a-$NEW.sh bash "$ROOT/infra/20-build.sh" a prod "$NEW" || die build
  [ "${NO_WAIT:-}" = 1 ] && return 0
  # durations measured on the builder (this call may only have collected a build started earlier with NO_WAIT=1)
  sed -n 's/^== timing (s): stage=\([0-9]*\) kiwi=\([0-9]*\).*/TIMING build-on-builder(stage+kiwi, 20-build.sh a prod '"$NEW"') \1+\2/p' "$EVD/build-a-$NEW.txt"
}
ph_upload() {
  local t0=$(date +%s); bash "$ROOT/infra/30-upload.sh" a "$NEW" || die upload
  [ "${NO_WAIT:-}" = 1 ] && return 0
  # duration from the uploader log on the builder when available, else this call's wall time
  local u="$EVD/upload-a-$NEW.txt" a b
  echo "upload log: $(head -1 "$u") ... $(grep -E '^AMI=' "$u")"
  a=$(grep -oE '^\[[0-9:]{8}\]' "$u" | head -1 | tr -d '[]'); b=$(grep -oE '^\[[0-9:]{8}\]' "$u" | tail -1 | tr -d '[]')
  [ -n "$a" ] && [ -n "$b" ] && tm "upload-on-builder(first..last uploader log line)" \
    $(( ( $(awk -F: '{print $1*3600+$2*60+$3}' <<<"$b") - $(awk -F: '{print $1*3600+$2*60+$3}' <<<"$a") + 86400 ) % 86400 ))
  tm "upload-collect(30-upload.sh a $NEW, this call)" $(( $(date +%s) - t0 ))
}

ph_approve() {
  local t0 t1
  [[ "$(nv AMI)" == ami-* ]] && [[ "$(nv SNAP)" == snap-* ]] && [[ "$(nv PCR4)" =~ ^[0-9a-f]{96}$ ]] || die "A_${NV}_AMI/SNAP/PCR4 not in state"
  if [ -f "$RS" ] && . "$RS" && [ "${RU_NEW:-}" = "$NEW" ]; then
    echo "release-update state exists (old AMI $RU_OLD_AMI); not overwritten"
  else
    [ "$A_PROD_AMI" != "$(nv AMI)" ] || die "A_PROD_AMI is already the new AMI"
    { printf 'RU_NEW=%q\n' "$NEW"; for k in AMI SNAP PCR4 PCR7 PCR12 IID; do v="A_PROD_$k"; printf 'RU_OLD_%s=%q\n' "$k" "${!v}"; done; } > "$RS"
    . "$RS"
  fi
  echo "old (image of record): AMI $RU_OLD_AMI PCR4 $RU_OLD_PCR4 instance $RU_OLD_IID"
  echo "new ($NEW): AMI $(nv AMI) PCR4 $(nv PCR4)"
  t0=$(date +%s)
  EXTRA_PCR4=$RU_OLD_PCR4 bash "$ROOT/infra/70-release-key.sh" a "$NEW" || die "70-release-key (old + new)"
  tm "policy-old+new(70-release-key.sh a $NEW + EXTRA_PCR4)" $(( $(date +%s) - t0 ))
  t1=$(date +%s); sleep 60; tm "propagation-wait" $(( $(date +%s) - t1 ))
}

ph_refresh() {
  rs_load
  local t0 lt data ver gv old oami st i iid pcr4 ok=1 t1
  t0=$(date +%s)
  lt=$(aws ec2 describe-launch-templates --launch-template-names "$ASG" --query 'LaunchTemplates[0].LaunchTemplateId' --output text) || die "no LT $ASG"
  require_project_tag "$lt" lt; require_project_tag "$ASG" asg
  data=$(aws ec2 describe-launch-template-versions --launch-template-id "$lt" --versions '$Default' --query 'LaunchTemplateVersions[0].LaunchTemplateData' --output json) || die "LT data"
  data=$(jq -c --arg ami "$(nv AMI)" --arg snap "$(nv SNAP)" '.ImageId = $ami | .BlockDeviceMappings |= map(if .DeviceName == "/dev/xvda" then .Ebs.SnapshotId = $snap else . end)' <<<"$data")
  ver=$(aws ec2 create-launch-template-version --launch-template-id "$lt" --launch-template-data "$data" \
          --version-description "$(nv AMI) $(jq -r .InstanceType <<<"$data") (80-release-update $NEW)" --query LaunchTemplateVersion.VersionNumber --output text) || die "create LT version"
  [[ "$ver" =~ ^[0-9]+$ ]] || die "create LT version: no version number ($ver)"
  aws ec2 modify-launch-template --launch-template-id "$lt" --default-version "$ver" >/dev/null || die "set default LT version"
  # pin the ASG to the new version NUMBER (Auto Scaling checks our RunInstances / PassRole for exactly this version)
  aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --launch-template "LaunchTemplateId=$lt,Version=$ver" \
    || die "update-auto-scaling-group $ASG to launch template version $ver"
  gv=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" --query 'AutoScalingGroups[0].LaunchTemplate.Version' --output text)
  [ "$gv" = "$ver" ] || die "ASG $ASG uses launch template version '$gv', not $ver"
  echo "launch template $ASG ($lt): version $ver (ImageId $(nv AMI), root snapshot $(nv SNAP)) is now default; ASG version: $gv (pinned)"
  tm "launch-template-update+asg-pin" $(( $(date +%s) - t0 ))
  t1=$(date +%s)
  # replace: terminate every InService instance that is not on the new AMI through the ASG (desired capacity kept)
  for old in $(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
                 --query 'AutoScalingGroups[0].Instances[?LifecycleState==`InService`].InstanceId' --output text); do
    oami=$(aws ec2 describe-instances --instance-ids "$old" --query 'Reservations[0].Instances[0].ImageId' --output text)
    [ "$oami" = "$(nv AMI)" ] && continue
    aws autoscaling terminate-instance-in-auto-scaling-group --instance-id "$old" --no-should-decrement-desired-capacity \
      --query 'Activity.Description' --output text || die "terminate-instance-in-auto-scaling-group $old"
    echo "replacing $old ($oami): terminated in ASG $ASG"
  done
  st=
  for i in $(seq 1 56); do
    iid=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
            --query 'AutoScalingGroups[0].Instances[?LifecycleState==`InService`].InstanceId' --output text)
    if [[ "$iid" =~ ^i-[0-9a-f]+$ ]] && [ "$(aws ec2 describe-instances --instance-ids "$iid" --query 'Reservations[0].Instances[0].ImageId' --output text)" = "$(nv AMI)" ]; then
      st=Successful; break
    fi
    echo "[$(date +%H:%M:%S)] replace: InService ${iid:-none}"
    sleep 15
  done
  tm "asg-replace(terminate-in-asg + launch from version $ver)" $(( $(date +%s) - t1 ))
  [ "$st" = Successful ] || die "no single InService instance on $(nv AMI) in $ASG after 14 min"
  iid=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" --query 'AutoScalingGroups[0].Instances[?LifecycleState==`InService`].InstanceId' --output text)
  [[ "$iid" =~ ^i-[0-9a-f]+$ ]] || die "not exactly one InService instance: $iid"
  [ "$(aws ec2 describe-instances --instance-ids "$iid" --query 'Reservations[0].Instances[0].ImageId' --output text)" = "$(nv AMI)" ] || die "$iid is not on $(nv AMI)"
  echo "new instance $iid; old instance $RU_OLD_IID: $(aws ec2 describe-instances --instance-ids "$RU_OLD_IID" --query 'Reservations[0].Instances[0].State.Name' --output text)"
  printf 'RU_NEW_IID=%q\n' "$iid" >> "$RS"
  t1=$(date +%s)
  demo_check "$iid" 2 200 || ok=0
  tm "new-instance-demo-200(console)" $(( $(date +%s) - t1 ))
  pcr4=$(con_pcr4 "$iid"); echo "console PCR4 $pcr4"; [ "$pcr4" = "$(nv PCR4)" ] || ok=0
  grep -aE "$EVID (begin|git=|apps_tree)" <<<"$CON"
  echo "RESULT refresh $([ $ok = 1 ] && echo PASS || echo FAIL): new instance $iid on $(nv AMI), console PCR4 == A_${NV}_PCR4: $([ "$pcr4" = "$(nv PCR4)" ] && echo yes || echo no), demo wallet + web first attempt 200 version 2 sha256 as sealed: $([ $ok = 1 ] && echo yes || echo no)"
  [ $ok = 1 ]
}

ph_drop() {
  rs_load
  local t0=$(date +%s) k v
  bash "$ROOT/infra/70-release-key.sh" a "$NEW" || die "70-release-key (new only)"
  tm "policy-new-only(70-release-key.sh a $NEW)" $(( $(date +%s) - t0 ))
  for k in AMI SNAP PCR4 PCR7 PCR12; do v="A_${NV}_$k"; state_set "A_PROD_$k" "${!v}"; done
  [ -n "${RU_NEW_IID:-}" ] && state_set A_PROD_IID "$RU_NEW_IID"
  echo "image of record A prod is now $NEW: A_PROD_AMI=$A_PROD_AMI A_PROD_PCR4=$A_PROD_PCR4 A_PROD_IID=${RU_NEW_IID:-?}"
}

ph_oldcheck() {
  rs_load
  local t0=$(date +%s) t1 iid pcr4 ok=1
  state_set A_OLD_AMI "$RU_OLD_AMI"; state_set A_OLD_SNAP "$RU_OLD_SNAP"
  PROFILE=prod bash "$ROOT/infra/60-asg.sh" a old || { tmp_asg_delete "$OLDASG"; state_unset A_OLD_AMI A_OLD_SNAP A_OLD_IID A_OLD_LT; die "60-asg a old"; }
  load_config; iid=$A_OLD_IID
  tm "old-ami-instance-inservice+evidence(60-asg.sh a old)" $(( $(date +%s) - t0 ))
  t1=$(date +%s)
  demo_check "$iid" 1 403 kms-denied || ok=0
  pcr4=$(con_pcr4 "$iid"); echo "console PCR4 $pcr4 (old $RU_OLD_PCR4)"; [ "$pcr4" = "$RU_OLD_PCR4" ] || ok=0
  [ "$pcr4" != "$A_PROD_PCR4" ] || ok=0
  echo "first demo details: $(grep -a '"event": "demo"' <<<"$CON" | head -1 | sed 's/^.*\]: //' | jq -r .detail 2>/dev/null | cut -c1-160)"
  tm "old-instance-denied-check" $(( $(date +%s) - t1 ))
  echo "RESULT oldcheck $([ $ok = 1 ] && echo PASS || echo FAIL): instance $iid from the OLD AMI $RU_OLD_AMI (prod role), console PCR4 == old: $([ "$pcr4" = "$RU_OLD_PCR4" ] && echo yes || echo no), demo wallet + web 403 kms-denied, no 200: $([ $ok = 1 ] && echo yes || echo no)"
  t1=$(date +%s); tmp_asg_delete "$OLDASG"; state_unset A_OLD_AMI A_OLD_SNAP A_OLD_IID A_OLD_LT
  tm "old-asg-delete" $(( $(date +%s) - t1 ))
  [ $ok = 1 ]
}

summary() {
  {
    echo "# case 9A - scheme A release flow (infra/80-release-update.sh a $NEW) - run $RU_TS"
    echo
    echo "Raw: \`tests/out/$(basename "$RAW")\`; new image build \`tests/out/build-a-$NEW.txt\` (difference: \`tests/out/build-a-$NEW.variant.txt\`), upload \`tests/out/upload-a-$NEW.txt\`, old-AMI instance \`tests/out/asg-a-old.txt\`."
    echo
    echo "| step | duration |"; echo "|---|---|"
    grep '^TIMING ' "$RAW" | sed 's/^TIMING //' | awk '{d=$NF; $NF=""; sub(/ $/, ""); printf "| %s | %s |\n", $0, d}'
    echo; echo "| check | result |"; echo "|---|---|"
    grep '^RESULT ' "$RAW" | sed 's/^RESULT //' | awk '{r=$1 " " $2; $1=""; $2=""; sub(/^  /, ""); gsub(/\|/, "\\|"); printf "| %s | %s |\n", r, $0}'
  } > "$SUM"
}

rc=0
for ph in "${PHASES[@]}"; do
  case "$ph" in build|upload|approve|refresh|drop|oldcheck) log "phase $ph"; "ph_$ph" || rc=1; summary ;; *) die "unknown phase $ph" ;; esac
  [ $rc = 0 ] || break
done
exit $rc
