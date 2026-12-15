# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0
# Derived from amazonlinux/kiwi-image-descriptions-examples (al2023/attestable-image-example), licensed under the Apache License 2.0; see THIRD-PARTY-LICENSES.
# shellcheck shell=bash
# Add the AL2023 public key to the kiwi build repository
repo_file=$1
echo "gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-amazon-linux-2023" >> ${repo_file}
