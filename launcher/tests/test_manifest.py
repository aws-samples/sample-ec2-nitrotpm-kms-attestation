# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
import base64, json, os, secrets, shutil, subprocess
import pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from ec2poc_launcher import manifest
from ec2poc_launcher.manifest import LaunchError

GOOD = {"app": "wallet", "version": "1.0.0", "sha256": "a" * 64, "exec": "bin/demo-app",
        "created": "2026-10-21T00:00:00Z"}


def _key():
    return ec.generate_private_key(ec.SECP256R1())


def _sign(priv, data: bytes) -> str:
    return base64.b64encode(priv.sign(data, ec.ECDSA(hashes.SHA256()))).decode()


def _pem(priv) -> bytes:
    return priv.public_key().public_bytes(serialization.Encoding.PEM,
                                          serialization.PublicFormat.SubjectPublicKeyInfo)


def _code(fn):
    with pytest.raises(LaunchError) as e:
        fn()
    return e.value.code


def _signed(doc, priv=None):
    priv = priv or _key()
    data = json.dumps(doc, sort_keys=True).encode()
    return priv, data, _sign(priv, data)


def test_valid_manifest():
    priv, data, sig = _signed(GOOD)
    pub = manifest.load_public_key(_pem(priv))
    m = manifest.verify(data, sig, pub)
    assert m["app"] == "wallet" and m["version"] == "1.0.0" and m["exec"] == "bin/demo-app"


def test_flipped_byte_is_bad_signature():
    priv, data, sig = _signed(GOOD)
    bad = bytearray(data); bad[5] ^= 1
    assert _code(lambda: manifest.verify(bytes(bad), sig, priv.public_key())) == "bad-signature"


def test_other_key_is_bad_signature():
    priv, data, _ = _signed(GOOD)
    sig = _sign(_key(), data)
    assert _code(lambda: manifest.verify(data, sig, priv.public_key())) == "bad-signature"


def test_garbage_signature_is_bad_signature():
    priv, data, _ = _signed(GOOD)
    assert _code(lambda: manifest.verify(data, "not base64!!", priv.public_key())) == "bad-signature"
    assert _code(lambda: manifest.verify(data, "", priv.public_key())) == "bad-signature"


def test_missing_sha256_is_bad_manifest():
    doc = dict(GOOD); del doc["sha256"]
    priv, data, sig = _signed(doc)
    assert _code(lambda: manifest.verify(data, sig, priv.public_key())) == "bad-manifest"


@pytest.mark.parametrize("ex", ["../x", "/bin/sh", "bin/../../x", "", "bin/"])
def test_bad_exec_is_bad_manifest(ex):
    priv, data, sig = _signed(dict(GOOD, exec=ex))
    assert _code(lambda: manifest.verify(data, sig, priv.public_key())) == "bad-manifest"


@pytest.mark.parametrize("field,value", [("app", "Wallet"), ("app", "-x"), ("app", 1),
                                         ("version", ".."), ("version", "1/2"), ("version", ""),
                                         ("sha256", "A" * 64), ("sha256", "a" * 63)])
def test_bad_fields_are_bad_manifest(field, value):
    priv, data, sig = _signed(dict(GOOD, **{field: value}))
    assert _code(lambda: manifest.verify(data, sig, priv.public_key())) == "bad-manifest"


def test_signed_non_json_is_bad_manifest():
    priv = _key(); data = b"not json"
    assert _code(lambda: manifest.verify(data, _sign(priv, data), priv.public_key())) == "bad-manifest"
    data = b"[1,2]"
    assert _code(lambda: manifest.verify(data, _sign(priv, data), priv.public_key())) == "bad-manifest"


def test_load_public_key_rejects_non_ec():
    from cryptography.hazmat.primitives.asymmetric import rsa
    pem = rsa.generate_private_key(public_exponent=65537, key_size=2048).public_key().public_bytes(
        serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo)
    with pytest.raises(ValueError):
        manifest.load_public_key(pem)


@pytest.mark.skipif(shutil.which("cosign") is None, reason="cosign not installed")
def test_cosign_sign_blob_interop(tmp_path):
    env = dict(os.environ, COSIGN_PASSWORD=secrets.token_hex(16))  # a fresh passphrase for the throwaway test key
    subprocess.run(["cosign", "generate-key-pair"], cwd=tmp_path, env=env, check=True, capture_output=True)
    (tmp_path / "m.json").write_bytes(json.dumps(GOOD, sort_keys=True).encode())
    subprocess.run(["cosign", "sign-blob", "--key", "cosign.key", "--tlog-upload=false",
                    "--output-signature", "s.sig", "m.json", "--yes"],
                   cwd=tmp_path, env=env, check=True, capture_output=True)
    m = manifest.verify(open(tmp_path / "m.json").read(), open(tmp_path / "s.sig").read(),
                        manifest.load_public_key((tmp_path / "cosign.pub").read_bytes()))
    assert m["app"] == "wallet"
