#!/bin/sh
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Reclaim NitroTPM owner-hierarchy objects leaked by SIGKILLed nitro-tpm-attest runs.
# MUST run under the same node-wide lock as nitro-tpm-attest (otherwise it may delete a live run's buffer).
# Only touches owner persistent 0x81000000-0x8100FFFF and owner NV 0x01000000-0x013FFFFF.
# Never touches EKs (0x8101xxxx) and never runs tpm2_clear (would break EK / KMS policies).
export TPM2TOOLS_TCTI="device:${TPM_DEVICE:-/dev/tpmrm0}"
for h in $(tpm2_getcap handles-persistent | awk '{print $2}'); do
  n=$(printf '%d' $h); if [ $n -ge 2164260864 ] && [ $n -le 2164326399 ]; then tpm2_evictcontrol -C o -c $h >/dev/null 2>&1 && echo "evicted $h"; fi; done
for h in $(tpm2_getcap handles-nv-index | awk '{print $2}'); do
  n=$(printf '%d' $h); if [ $n -ge 16777216 ] && [ $n -le 20971519 ]; then tpm2_nvundefine -C o $h >/dev/null 2>&1 && echo "undefined $h"; fi; done
