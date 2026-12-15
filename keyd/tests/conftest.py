# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
import os, sys, tempfile

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def pytest_configure(config):
    # macOS limits AF_UNIX socket paths to 104 bytes and its default temp dir
    # (/var/folders/...) is too long for test_http_over_uds; use a short base.
    if sys.platform == "darwin" and not config.option.basetemp:
        config.option.basetemp = tempfile.mkdtemp(prefix="kbt-", dir="/tmp")
