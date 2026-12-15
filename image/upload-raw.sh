#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# shellcheck disable=SC2034,SC2155  # shell variables are used by sourced files, remote scripts and heredocs
# Upload a KIWI raw image as an AMI WITHOUT coldsnap. Runs ON the builder with its instance role (shipped and started by
# infra/30-upload.sh).
#   PREFIX=<prefix> bash upload-raw.sh <raw-image> [ami-name-prefix]     (default name prefix $PREFIX-image)
# Steps: create a Project=$PREFIX gp3 volume (size = raw rounded up to GiB) in this AZ -> attach -> find the device by
# lsblk SERIAL == volume id (without '-') -> check size / not root disk -> dd (bs=4M, conv=fsync) -> read-back sha256
# must equal the raw sha256 -> detach -> create-snapshot (tagged on create) -> wait -> register-image (UEFI, TPM v2.0,
# ENA, IMDSv2, tagged on create) -> delete the temp volume. Prints SNAP=/AMI= lines.
# Any failure after the volume is created: EXIT trap detaches and deletes the temp volume (id is logged).
set -euo pipefail
PREFIX="${PREFIX:?PREFIX not set (infra/30-upload.sh passes it)}"
RAW="${1:?usage: upload-raw.sh <raw-image> [name-prefix]}"; PFX="${2:-$PREFIX-image}"
[ -f "$RAW" ] || { echo "no such file $RAW" >&2; exit 1; }
log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
TOK=$(curl -s -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 300' http://169.254.169.254/latest/api/token)
md() { curl -s -H "X-aws-ec2-metadata-token: $TOK" "http://169.254.169.254/latest/meta-data/$1"; }
IID=$(md instance-id); AZ=$(md placement/availability-zone); export AWS_DEFAULT_REGION=$(md placement/region)
TS=$(date -u +%Y%m%d%H%M%S); NAME="$PFX-$TS"
BYTES=$(stat -c %s "$RAW"); GIB=$(( (BYTES + 1073741823) / 1073741824 ))
log "raw=$RAW bytes=$BYTES -> volume ${GIB}GiB in $AZ, instance $IID, name $NAME"
RSHA=$(sha256sum "$RAW" | cut -d' ' -f1); log "raw sha256=$RSHA"
TAGS="{Key=Project,Value=$PREFIX},{Key=Name,Value=$NAME}"
VOL=; VOL_DONE=0; SNAP=
cleanup() {
  rc=$?
  [ "$rc" -ne 0 ] || return 0
  log "FAILED (rc=$rc)${SNAP:+; snapshot $SNAP was created and is left in place}"
  if [ -n "$VOL" ] && [ "$VOL_DONE" -eq 0 ]; then
    log "trap: cleaning up temp volume $VOL"
    aws ec2 detach-volume --volume-id "$VOL" --force >/dev/null 2>&1 || true
    aws ec2 wait volume-available --volume-ids "$VOL" 2>/dev/null || true
    if aws ec2 delete-volume --volume-id "$VOL"; then log "trap: deleted temp volume $VOL"
    else log "trap: could NOT delete temp volume $VOL - delete it manually"; fi
  fi
  exit "$rc"
}
trap cleanup EXIT
VOL=$(aws ec2 create-volume --availability-zone "$AZ" --size "$GIB" --volume-type gp3 \
        --tag-specifications "ResourceType=volume,Tags=[$TAGS]" --query VolumeId --output text)
log "created volume $VOL"
aws ec2 wait volume-available --volume-ids "$VOL"
# pick a free device name (NVMe on Nitro ignores it, but the API requires one)
DEVNAME=
for d in f g h i j k l m n o p; do [ -e /dev/sd$d ] || [ -e /dev/xvd$d ] || { DEVNAME=/dev/sd$d; break; }; done
[ -n "$DEVNAME" ] || { log "no free device name /dev/sd[f-p]"; exit 1; }
aws ec2 attach-volume --volume-id "$VOL" --instance-id "$IID" --device "$DEVNAME" >/dev/null
aws ec2 wait volume-in-use --volume-ids "$VOL" --filters Name=attachment.status,Values=attached
SERIAL=${VOL/-/}; DEV=
for i in $(seq 1 60); do
  DEV=$(lsblk -dn -o NAME,SERIAL | awk -v s="$SERIAL" '$2==s{print "/dev/"$1}')
  [ -n "$DEV" ] && break; sleep 2
done
[ -n "$DEV" ] || { log "device for $VOL not found"; exit 1; }
log "attached $VOL as $DEV (serial $SERIAL)"; lsblk -o NAME,SIZE,SERIAL,MOUNTPOINT "$DEV"
# safety: target must not be mounted / must not be the root disk / must be exactly the volume size
if lsblk -n -o MOUNTPOINT "$DEV" | grep -q .; then log "$DEV has mountpoints, refusing"; exit 1; fi
ROOTSRC=$(findmnt -no SOURCE /); ROOTDISK=/dev/$(lsblk -no PKNAME "$ROOTSRC" | head -1)
[ "$ROOTDISK" = /dev/ ] && ROOTDISK=$ROOTSRC
[ "$DEV" != "$ROOTDISK" ] && [ "$DEV" != "$ROOTSRC" ] || { log "$DEV is the root disk ($ROOTSRC on $ROOTDISK), refusing"; exit 1; }
DEVBYTES=$(blockdev --getsize64 "$DEV")
[ "$DEVBYTES" -eq $(( GIB * 1073741824 )) ] || { log "$DEV size $DEVBYTES != volume ${GIB}GiB, refusing"; exit 1; }
log "checks ok: root=$ROOTSRC (disk $ROOTDISK), $DEV size $DEVBYTES bytes == ${GIB}GiB"
T0=$(date +%s)
dd if="$RAW" of="$DEV" bs=4M conv=fsync status=none
sync
log "dd done in $(( $(date +%s) - T0 ))s; verify sha256 of first $BYTES bytes"
DSHA=$(head -c "$BYTES" "$DEV" | sha256sum | cut -d' ' -f1); log "device sha256=$DSHA"
[ "$DSHA" = "$RSHA" ] || { log "read-back sha256 MISMATCH (raw $RSHA, device $DSHA), refusing to snapshot"; exit 1; }
log "read-back sha256 matches raw"
aws ec2 detach-volume --volume-id "$VOL" >/dev/null
aws ec2 wait volume-available --volume-ids "$VOL"
log "detached $VOL"
SNAP=$(aws ec2 create-snapshot --volume-id "$VOL" --description "$NAME raw image (dd upload)" \
         --tag-specifications "ResourceType=snapshot,Tags=[$TAGS]" --query SnapshotId --output text)
log "snapshot $SNAP started"
for i in $(seq 1 12); do aws ec2 wait snapshot-completed --snapshot-ids "$SNAP" 2>/dev/null && break; log "still waiting for $SNAP"; done
[ "$(aws ec2 describe-snapshots --snapshot-ids "$SNAP" --query 'Snapshots[0].State' --output text)" = completed ] || { log "snapshot $SNAP not completed"; exit 1; }
log "snapshot $SNAP completed"
AMI=$(aws ec2 register-image --name "$NAME" --description "$PREFIX KIWI attested image (dd upload)" \
        --virtualization-type hvm --boot-mode uefi --architecture x86_64 --root-device-name /dev/xvda \
        --block-device-mappings "DeviceName=/dev/xvda,Ebs={SnapshotId=$SNAP}" \
        --tpm-support v2.0 --ena-support --imds-support v2.0 \
        --tag-specifications "ResourceType=image,Tags=[$TAGS]" --query ImageId --output text)
log "registered $AMI (tagged on create)"
aws ec2 delete-volume --volume-id "$VOL"; VOL_DONE=1
log "deleted temp volume $VOL"
aws ec2 describe-images --image-ids "$AMI" \
  --query 'Images[0].{Id:ImageId,Name:Name,State:State,BootMode:BootMode,TpmSupport:TpmSupport,Imds:ImdsSupport,Ena:EnaSupport,Snap:BlockDeviceMappings[0].Ebs.SnapshotId,Tags:Tags}' --output json
echo "SNAP=$SNAP"
echo "AMI=$AMI"
