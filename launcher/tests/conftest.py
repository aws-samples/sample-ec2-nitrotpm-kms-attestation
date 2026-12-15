# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
import os, shutil, sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

# cosign is normally at ~/.local/bin/cosign; make it findable even when that is not on PATH.
_LOCAL_BIN = os.path.expanduser("~/.local/bin")
if shutil.which("cosign") is None and os.access(os.path.join(_LOCAL_BIN, "cosign"), os.X_OK):
    os.environ["PATH"] = _LOCAL_BIN + os.pathsep + os.environ.get("PATH", "")
