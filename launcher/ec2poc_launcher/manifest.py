# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# launcher/ec2poc_launcher/manifest.py
"""Verify a release manifest signed with `cosign sign-blob` (raw ECDSA P-256/SHA-256 over the file bytes)."""
import base64, binascii, json, re
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

APP_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,62}")
_VERSION = re.compile(r"[0-9A-Za-z.+-]{1,64}")
_SHA256 = re.compile(r"[0-9a-f]{64}")


class LaunchError(Exception):
    def __init__(self, code: str, detail: str):
        super().__init__(f"{code}: {detail}")
        self.code, self.detail = code, detail


def load_public_key(pem: bytes):
    key = serialization.load_pem_public_key(pem)
    if not isinstance(key, ec.EllipticCurvePublicKey):
        raise ValueError("cosign public key must be ECDSA")
    return key


def valid_app(app) -> bool:
    return isinstance(app, str) and APP_RE.fullmatch(app) is not None


def _valid_exec(ex) -> bool:
    if not isinstance(ex, str) or not ex or ex.startswith("/") or "\0" in ex:
        return False
    parts = ex.split("/")
    return all(p not in ("", ".", "..") for p in parts)


def verify(manifest_bytes, sig_b64, pubkey) -> dict:
    if isinstance(manifest_bytes, str):
        manifest_bytes = manifest_bytes.encode()
    if isinstance(sig_b64, bytes):
        sig_b64 = sig_b64.decode("ascii", "replace")
    try:
        sig = base64.b64decode(sig_b64.strip(), validate=True)
        pubkey.verify(sig, manifest_bytes, ec.ECDSA(hashes.SHA256()))
    except (InvalidSignature, ValueError, binascii.Error) as e:
        raise LaunchError("bad-signature", f"manifest signature does not verify: {type(e).__name__}")
    try:
        m = json.loads(manifest_bytes)
    except ValueError as e:
        raise LaunchError("bad-manifest", f"manifest is not JSON: {type(e).__name__}")
    if not isinstance(m, dict):
        raise LaunchError("bad-manifest", "manifest is not a JSON object")
    if not valid_app(m.get("app")):
        raise LaunchError("bad-manifest", "missing or invalid app")
    v = m.get("version")
    if not isinstance(v, str) or not _VERSION.fullmatch(v) or v in (".", ".."):
        raise LaunchError("bad-manifest", "missing or invalid version")
    if not isinstance(m.get("sha256"), str) or not _SHA256.fullmatch(m["sha256"]):
        raise LaunchError("bad-manifest", "missing or invalid sha256")
    if not _valid_exec(m.get("exec")):
        raise LaunchError("bad-manifest", "missing or invalid exec (must be a relative path without ..)")
    return m
