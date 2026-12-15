# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
# Derived from amazonlinux/kiwi-image-descriptions-examples (al2023/attestable-image-example), licensed under the Apache License 2.0; see THIRD-PARTY-LICENSES.
# shellcheck shell=bash
# Enable the set-hostname-imds service. This will set the hostname
# based on IMDS in place of cloud-init

echo "enable set-hostname-imds.service" >> /usr/lib/systemd/system-preset/80-amzn-overrides.preset

systemctl preset set-hostname-imds

# __PREFIX__: units from root/ (image/common/root + image/<scheme>/root, staged by infra/20-build.sh).
set -e
for u in systemd-networkd.service systemd-resolved.service chronyd.service \
         __PREFIX__-imds-guard.service __PREFIX__-data-disk.service keyd.service __PREFIX__-evidence.service \
         __PREFIX__-evidence.timer; do
    systemctl enable "$u"
done
# scheme A: baked app units (generated from lp/apps/<app> by infra/20-build.sh); scheme B: the launcher (which starts
# transient app-<app> units)
for f in /etc/systemd/system/app-*.service /etc/systemd/system/__PREFIX__-launcher.service; do
    if [ -f "$f" ]; then systemctl enable "$(basename "$f")"; fi
done
# LAB profile only (the package is absent in prod)
if [ -f /usr/lib/systemd/system/amazon-ssm-agent.service ]; then
    systemctl enable amazon-ssm-agent.service
fi
chmod 0755 /usr/local/sbin/__PREFIX__-data-disk /usr/local/sbin/__PREFIX__-evidence /opt/keyd/tpm-scrub.sh
# code, config and public key root-owned, not group/other-writable (the root file system is erofs anyway)
for d in /opt/keyd /etc/keyd /etc/__PREFIX__ /opt/apps /opt/__PREFIX__-launcher; do
    if [ -e "$d" ]; then chown -R root:root "$d"; chmod -R go-w "$d"; fi
done
# scheme A: the EXEC of every baked app unit is executable
for f in /etc/systemd/system/app-*.service; do
    if [ -f "$f" ]; then chmod 0755 "$(sed -n 's/^ExecStart=//p' "$f")"; fi
done
mkdir -p /var/lib/__PREFIX__ /etc/__PREFIX__
# record what was built (next to /etc/__PREFIX__/build-info written by infra/20-build.sh)
{
    echo "__PREFIX__ image"
    rpm -q kernel6.12 amazon-ssm-agent python3 python3-boto3 python3-cryptography tpm2-tools aws-nitro-tpm-tools \
        cryptsetup nftables openssh-server cloud-init 2>&1 || true   # rpm -q exits 1 for absent packages
} > /etc/__PREFIX__/image-packages.txt
