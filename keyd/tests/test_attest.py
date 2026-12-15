# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# keyd/tests/test_attest.py
import os, pytest
from types import SimpleNamespace
from keyd.attest import attest
from keyd.errors import KeydError


def done(argv, rc, out, err):
    """The part of a finished process that the code under test reads (no process is started)."""
    return SimpleNamespace(args=argv, returncode=rc, stdout=out, stderr=err)

def run_factory(results):
    calls = []
    def run(argv, **kw):
        calls.append(argv)
        if argv[0] == "sh":
            return done(argv, 0, b"", b"")
        assert os.path.exists(argv[-1]) and kw["env"]["TPM_DEVICE"] == "/dev/tpmrm0"
        rc, out = results.pop(0)
        return done(argv, rc, out, b"0x14c")
    return run, calls

def test_attest_success(tmp_path):
    run, calls = run_factory([(0, b"DOC")])
    assert attest(b"DER", str(tmp_path / "l"), "/s.sh", run=run, shm=str(tmp_path)) == b"DOC"
    assert calls[0][0] == "sh" and calls[1][0] == "nitro-tpm-attest"

def test_attest_retries_once_after_scrub(tmp_path):
    run, calls = run_factory([(1, b""), (0, b"DOC")])
    assert attest(b"DER", str(tmp_path / "l"), "/s.sh", run=run, shm=str(tmp_path)) == b"DOC"
    assert [c[0] for c in calls] == ["sh", "nitro-tpm-attest", "sh", "nitro-tpm-attest"]

def test_attest_gives_up(tmp_path):
    run, _ = run_factory([(1, b""), (1, b"")])
    with pytest.raises(KeydError) as e:
        attest(b"DER", str(tmp_path / "l"), "/s.sh", run=run, shm=str(tmp_path))
    assert e.value.code == "tpm-error" and e.value.status == 500
