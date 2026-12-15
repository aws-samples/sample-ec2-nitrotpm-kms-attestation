# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""secret_prefix: request name -> Secrets Manager id <prefix><name> (explicit secrets entries win)."""
import json, pytest
from types import SimpleNamespace
from keyd import server
from keyd.errors import KeydError
from keyd.resolver import StaticResolver

# name prefixes of Secrets Manager ids (names, not secrets)
PFX_A = "nitrotpmec2/a-"
PFX_B = "nitrotpmec2/b-"
PFX_P = "p/b-"


class Sm:
    """Fake Secrets Manager client: records every SecretId asked for."""
    def __init__(self): self.calls = []
    def get_secret_value(self, SecretId):
        self.calls.append(SecretId); return {"SecretBinary": b"CT:" + SecretId.encode()}


class NoCall:
    def __getattr__(self, n): raise AssertionError(f"must not be called: {n}")


def make(monkeypatch, secrets=None, secret_prefix=None, unit="app-wallet.service", identify=None):
    kms_calls, attest_calls, logs, sm = [], [], [], Sm()
    def decrypt(kms, ct, app, doc, key):
        kms_calls.append((ct, app)); return b"PLAIN(" + ct + b"," + app.encode() + b")"
    monkeypatch.setattr(server.release, "decrypt_for_recipient", decrypt)
    ident = identify or SimpleNamespace(unit_of_pid=lambda pid: unit, process_start_time=lambda pid: 1000.0)
    k = server.Keyd({} if secrets is None else secrets,
                    StaticResolver({"app-wallet.service": "wallet", "app-web.service": "web"}),
                    kms=None, sm=sm, attest_fn=lambda der: attest_calls.append(der) or b"DOC", identify=ident,
                    log=logs.append, secret_prefix=secret_prefix)
    return k, SimpleNamespace(sm=sm, kms=kms_calls, attest=attest_calls, logs=logs)


def test_prefix_maps_name(monkeypatch):
    k, r = make(monkeypatch, secret_prefix=PFX_B)
    assert k.get_secret(42, "datasource.credential") == b"PLAIN(CT:nitrotpmec2/b-datasource.credential,wallet)"
    assert r.sm.calls == ["nitrotpmec2/b-datasource.credential"]
    rec = json.loads(r.logs[-1]); assert rec["result"] == "allow" and rec["app"] == "wallet"


def test_prefix_app_comes_from_caller_unit(monkeypatch):
    # static mode (scheme A): the app (KMS encryption context) is the caller unit's app, not derived from the name
    k, r = make(monkeypatch, secret_prefix=PFX_A, unit="app-web.service")
    assert k.get_secret(42, "wallet") == b"PLAIN(CT:nitrotpmec2/a-wallet,web)"
    assert r.kms == [(b"CT:nitrotpmec2/a-wallet", "web")]


def test_explicit_entry_wins_over_prefix(monkeypatch):
    k, r = make(monkeypatch, secrets={"wallet": {"secret_id": "other/explicit-wallet", "app": "wallet"}},
                secret_prefix=PFX_A)
    assert k.get_secret(42, "wallet") == b"PLAIN(CT:other/explicit-wallet,wallet)"
    assert r.sm.calls == ["other/explicit-wallet"]


def test_explicit_entry_app_binding_still_enforced(monkeypatch):
    k, r = make(monkeypatch, secrets={"wallet": {"secret_id": "nitrotpmec2/a-wallet", "app": "wallet"}},
                secret_prefix=PFX_A, unit="app-web.service")
    with pytest.raises(KeydError) as e: k.get_secret(42, "wallet")
    assert e.value.code == "not-allowed" and r.sm.calls == [] and r.kms == []


def test_128_char_name_ok(monkeypatch):
    k, r = make(monkeypatch, secret_prefix=PFX_P)
    assert k.get_secret(42, "a" * 128).startswith(b"PLAIN(CT:p/b-" + b"a" * 128)


@pytest.mark.parametrize("name", ["../x", "a/b", "", "a" * 129, ".x", "-x", "_x", "a..b", "..", "a b", "a%2Fb",
                                  "a\n", "a?x=1", "wallet\x00"])
def test_invalid_names_404_without_any_call(monkeypatch, name):
    k, r = make(monkeypatch, secret_prefix=PFX_B, identify=NoCall())
    with pytest.raises(KeydError) as e: k.get_secret(42, name, accepted_at=1000.0)
    assert (e.value.code, e.value.status) == ("unknown-secret", 404)
    assert r.sm.calls == [] and r.kms == [] and r.attest == []
    assert json.loads(r.logs[-1])["reason"] == "unknown-secret"


def test_no_prefix_unknown_name_404_without_any_call(monkeypatch):
    k, r = make(monkeypatch, secrets={"wallet": {"secret_id": "x/a-wallet"}}, identify=NoCall())
    with pytest.raises(KeydError) as e: k.get_secret(42, "web")
    assert (e.value.code, e.value.status) == ("unknown-secret", 404)
    assert r.sm.calls == [] and r.kms == []


def test_no_prefix_explicit_entry_unchanged(monkeypatch):
    k, r = make(monkeypatch, secrets={"wallet": {"secret_id": "x/a-wallet"}})
    assert k.get_secret(42, "wallet") == b"PLAIN(CT:x/a-wallet,wallet)"


def _cfg(tmp_path, monkeypatch, cfg):
    p = tmp_path / "config.json"; p.write_text(json.dumps(cfg))
    monkeypatch.setenv("KEYD_CONFIG", str(p)); monkeypatch.setenv("AWS_REGION", "ap-northeast-1")


@pytest.mark.parametrize("bad", [123, "", ["a/"]])
def test_main_rejects_bad_secret_prefix(tmp_path, monkeypatch, bad):
    _cfg(tmp_path, monkeypatch, {"mode": "static", "units": {}, "secrets": {}, "secret_prefix": bad})
    with pytest.raises(SystemExit) as e: server.main()
    assert e.value.code == 2


def test_main_passes_secret_prefix(tmp_path, monkeypatch):
    _cfg(tmp_path, monkeypatch, {"mode": "static", "units": {"app-wallet.service": "wallet"},
                                 "secret_prefix": PFX_A, "secrets": {}})
    seen = {}
    class Srv:
        def serve_forever(self): pass
    monkeypatch.setattr(server, "make_server", lambda sock, k: seen.setdefault("k", k) and Srv())
    monkeypatch.setenv("KEYD_SOCKET", str(tmp_path / "s" / "k.sock"))
    server.main()
    assert seen["k"].secret_prefix == PFX_A and seen["k"].secrets == {}
