# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# keyd/keyd/attest.py
"""NitroTPM attestation, serialized node-wide (flock) and preceded by a scrub of leaked handles."""
import fcntl, os, subprocess, tempfile
from .errors import KeydError

def attest(pubkey_der: bytes, lock_path: str, scrub_script: str, run=subprocess.run, shm: str = "/dev/shm") -> bytes:
    env = dict(os.environ, TPM_DEVICE="/dev/tpmrm0", TPM2TOOLS_TCTI="device:/dev/tpmrm0")
    last = ""
    with open(lock_path, "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            for _ in range(2):
                run(["sh", scrub_script], env=env, capture_output=True, timeout=30)
                with tempfile.NamedTemporaryFile(dir=shm, suffix=".der") as kf:
                    kf.write(pubkey_der); kf.flush()
                    r = run(["nitro-tpm-attest", "--public-key", kf.name], env=env, capture_output=True, timeout=30)
                if r.returncode == 0 and r.stdout:
                    return r.stdout
                last = (r.stderr or b"").decode(errors="replace").strip()[:300]
        finally:
            fcntl.flock(lock, fcntl.LOCK_UN)
    raise KeydError("tpm-error", 500, f"nitro-tpm-attest failed twice: {last}")
