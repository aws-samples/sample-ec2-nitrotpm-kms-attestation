# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# keyd/tests/test_release.py
import pytest
from botocore.exceptions import ClientError
from types import SimpleNamespace
from keyd import release
from keyd.errors import KeydError


def done(argv, rc, out, err):
    """The part of a finished process that the code under test reads (no process is started)."""
    return SimpleNamespace(args=argv, returncode=rc, stdout=out, stderr=err)

class FakeKms:
    def __init__(self, error=None): self.error, self.kw = error, None
    def decrypt(self, **kw):
        self.kw = kw
        if self.error:
            raise ClientError({"Error": {"Code": self.error, "Message": "x"}}, "Decrypt")
        return {"CiphertextForRecipient": b"CMS", "Plaintext": None}

def test_new_ephemeral_key_is_rsa2048_der():
    key, der = release.new_ephemeral_key()
    assert key.key_size == 2048 and der[:2] == b"\x30\x82"

def test_decrypt_sends_recipient_and_context(tmp_path):
    kms = FakeKms(); key, _ = release.new_ephemeral_key()
    def run(argv, **kw):
        assert argv[:3] == ["openssl", "cms", "-decrypt"]
        return done(argv, 0, b"secret", b"")
    assert release.decrypt_for_recipient(kms, b"CT", "wallet", b"DOC", key, run=run, shm=str(tmp_path)) == b"secret"
    assert kms.kw["EncryptionContext"] == {"app": "wallet"}
    assert kms.kw["Recipient"] == {"KeyEncryptionAlgorithm": "RSAES_OAEP_SHA_256", "AttestationDocument": b"DOC"}
    assert list(tmp_path.iterdir()) == []          # temp key + cms files removed

@pytest.mark.parametrize("code", ["AccessDeniedException", "InvalidCiphertextException", "IncorrectKeyException"])
def test_kms_denials_map_to_kms_denied(code, tmp_path):
    key, _ = release.new_ephemeral_key()
    with pytest.raises(KeydError) as e:
        release.decrypt_for_recipient(FakeKms(code), b"CT", "wallet", b"DOC", key, shm=str(tmp_path))
    assert (e.value.code, e.value.status, e.value.detail) == ("kms-denied", 403, code)

def test_other_kms_error_is_internal(tmp_path):
    key, _ = release.new_ephemeral_key()
    with pytest.raises(KeydError) as e:
        release.decrypt_for_recipient(FakeKms("ThrottlingException"), b"CT", "wallet", b"DOC", key, shm=str(tmp_path))
    assert e.value.code == "internal"
