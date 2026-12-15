# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# keyd/keyd/release.py
"""KMS Decrypt with a NitroTPM Recipient, then local CMS decryption with an ephemeral RSA key."""
import os, subprocess, tempfile
from botocore.exceptions import ClientError
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from .errors import KeydError

_DENIED = {"AccessDeniedException", "InvalidCiphertextException", "IncorrectKeyException"}

def new_ephemeral_key():
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    der = key.public_key().public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
    return key, der

def decrypt_for_recipient(kms, ciphertext: bytes, app: str, attestation_doc: bytes, private_key,
                          run=subprocess.run, shm: str = "/dev/shm") -> bytes:
    try:
        resp = kms.decrypt(CiphertextBlob=ciphertext, EncryptionContext={"app": app},
                           Recipient={"KeyEncryptionAlgorithm": "RSAES_OAEP_SHA_256",
                                      "AttestationDocument": attestation_doc})
    except ClientError as e:
        code = e.response["Error"]["Code"]
        if code in _DENIED:
            raise KeydError("kms-denied", 403, code)
        raise KeydError("internal", 500, f"kms {code}")
    paths = []
    try:
        for data in (private_key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                               serialization.NoEncryption()),
                     resp["CiphertextForRecipient"]):
            fd, p = tempfile.mkstemp(dir=shm); paths.append(p)
            os.fchmod(fd, 0o600); os.write(fd, data); os.close(fd)
        r = run(["openssl", "cms", "-decrypt", "-inform", "DER", "-in", paths[1], "-inkey", paths[0]],
                capture_output=True, timeout=10)
        if r.returncode != 0:
            raise KeydError("internal", 500, "cms decrypt failed: " + r.stderr.decode(errors="replace")[:200])
        return r.stdout
    finally:
        for p in paths:
            os.unlink(p)
