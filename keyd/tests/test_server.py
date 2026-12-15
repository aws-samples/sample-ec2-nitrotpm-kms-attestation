# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
import http.client, json, socket, threading, pytest
from types import SimpleNamespace
from keyd import server
from keyd.errors import KeydError
from keyd.resolver import StaticResolver

class Sm:
    def get_secret_value(self, SecretId): return {"SecretBinary": b"CT:" + SecretId.encode()}

def make(monkeypatch, units=("app-wallet.service", "app-wallet.service"), bound_app="wallet", starts=None, decrypt=None):
    it = iter(units); st = iter(starts) if starts else None
    ident = SimpleNamespace(unit_of_pid=lambda pid: next(it),
                            process_start_time=lambda pid: next(st) if st else 1000.0)
    monkeypatch.setattr(server.release, "decrypt_for_recipient",
                        decrypt or (lambda kms, ct, app, doc, key: b"PLAIN(" + ct + b"," + app.encode() + b")"))
    logs = []
    k = server.Keyd({"wallet": {"secret_id": "ec2poc/a-wallet", "app": bound_app}},
                    StaticResolver({"app-wallet.service": "wallet", "app-web.service": "web"}),
                    kms=None, sm=Sm(), attest_fn=lambda der: b"DOC", identify=ident, log=logs.append)
    return k, logs

def test_happy_path(monkeypatch):
    k, logs = make(monkeypatch)
    assert k.get_secret(42, "wallet") == b"PLAIN(CT:ec2poc/a-wallet,wallet)"
    rec = json.loads(logs[-1]); assert rec["result"] == "allow" and rec["unit"] == "app-wallet.service"
    assert "PLAIN" not in logs[-1]

def test_unknown_secret(monkeypatch):
    k, _ = make(monkeypatch)
    with pytest.raises(KeydError) as e: k.get_secret(42, "nope")
    assert (e.value.code, e.value.status) == ("unknown-secret", 404)

def test_other_app_not_allowed(monkeypatch):
    k, logs = make(monkeypatch, units=("app-web.service", "app-web.service"))
    with pytest.raises(KeydError) as e: k.get_secret(42, "wallet")
    assert e.value.code == "not-allowed"; assert json.loads(logs[-1])["result"] == "deny"

def test_unit_changed_during_lookup(monkeypatch):
    k, _ = make(monkeypatch, units=("app-wallet.service", "app-web.service"))
    with pytest.raises(KeydError) as e: k.get_secret(42, "wallet")
    assert e.value.code == "unknown-caller"

def test_pid_reused_after_accept(monkeypatch):
    k, _ = make(monkeypatch, starts=[2000.0, 2000.0])
    with pytest.raises(KeydError) as e: k.get_secret(42, "wallet", accepted_at=1000.0)
    assert e.value.code == "unknown-caller"

def test_registry_mode_secret_without_app_uses_caller_app(monkeypatch):
    k, _ = make(monkeypatch, bound_app=None)
    assert k.get_secret(42, "wallet").endswith(b",wallet)")

def test_unexpected_exception_is_internal(monkeypatch):
    def boom(*a): raise RuntimeError("x")
    k, logs = make(monkeypatch, decrypt=boom)
    with pytest.raises(KeydError) as e: k.get_secret(42, "wallet")
    assert (e.value.code, e.value.status) == ("internal", 500)
    assert json.loads(logs[-1])["reason"] == "internal"

def test_accepted_at_ok(monkeypatch):
    k, _ = make(monkeypatch, starts=(1000.0, 1000.0))
    assert k.get_secret(42, "wallet", accepted_at=1000.5) == b"PLAIN(CT:ec2poc/a-wallet,wallet)"

def test_start_time_changed_between_reads_rejected(monkeypatch):
    k, _ = make(monkeypatch, starts=(900.0, 950.0))
    with pytest.raises(KeydError) as e: k.get_secret(42, "wallet", accepted_at=1000.0)
    assert (e.value.code, e.value.status) == ("unknown-caller", 403)

class UdsConn(http.client.HTTPConnection):
    def __init__(self, path): super().__init__("localhost"); self.path = path
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX); self.sock.connect(self.path)

def test_http_over_uds(monkeypatch, tmp_path):
    k, _ = make(monkeypatch)
    peer_calls, calls = [], []
    monkeypatch.setattr(server.identify_mod, "peer_pid", lambda conn: peer_calls.append(conn) or 42)
    real = k.get_secret
    k.get_secret = lambda pid, name, accepted_at=None: calls.append((pid, accepted_at)) or real(pid, name, accepted_at)
    sock = str(tmp_path / "k.sock")
    srv = server.make_server(sock, k); threading.Thread(target=srv.serve_forever, daemon=True).start()
    assert srv.RequestHandlerClass.timeout == 5
    try:
        for path, status, body in [("/healthz", 200, b"ok"),
                                   ("/v1/secrets/wallet", 200, b"PLAIN(CT:ec2poc/a-wallet,wallet)")]:
            c = UdsConn(sock); c.request("GET", path); r = c.getresponse()
            assert (r.status, r.read()) == (status, body)
        c = UdsConn(sock); c.request("GET", "/v1/secrets/nope"); r = c.getresponse()
        assert r.status == 404 and json.loads(r.read())["reason"] == "unknown-secret"
        assert len(peer_calls) == 3  # once per connection, at accept time (setup)
        assert [p for p, _ in calls] == [42, 42] and all(isinstance(a, float) for _, a in calls)
    finally:
        srv.shutdown(); srv.server_close()

# --- transient AWS client errors: rebuild clients via the factory and retry once (boot-time credential race)
from botocore.exceptions import ClientError, NoCredentialsError
from keyd import release as release_mod

class FlakySm:
    def __init__(self, fails): self.fails = fails
    def get_secret_value(self, SecretId):
        if self.fails:
            self.fails -= 1; raise NoCredentialsError()
        return {"SecretBinary": b"CT:" + SecretId.encode()}

def make_factory(monkeypatch, sms, kmss=None, decrypt=None):
    monkeypatch.setattr(server.release, "decrypt_for_recipient",
                        decrypt or (lambda kms, ct, app, doc, key: b"PLAIN(" + ct + b"," + app.encode() + b")"))
    calls, kmss = [], list(kmss or [None] * len(sms))
    def factory():
        i = len(calls); calls.append(i); return kmss[i], sms[i]
    ident = SimpleNamespace(unit_of_pid=lambda pid: "app-wallet.service", process_start_time=lambda pid: 1000.0)
    attests, logs = [], []
    k = server.Keyd({"wallet": {"secret_id": "ec2poc/a-wallet", "app": "wallet"}},
                    StaticResolver({"app-wallet.service": "wallet"}), clients=factory,
                    attest_fn=lambda der: attests.append(der) or b"DOC", identify=ident, log=logs.append)
    return k, calls, attests, logs

def test_nocredentials_then_ok_rebuilds_clients(monkeypatch):
    k, calls, _, logs = make_factory(monkeypatch, [FlakySm(1), FlakySm(0)])
    assert k.get_secret(42, "wallet") == b"PLAIN(CT:ec2poc/a-wallet,wallet)"
    assert len(calls) == 2 and json.loads(logs[-1])["result"] == "allow"

def test_nocredentials_twice_is_internal(monkeypatch):
    k, calls, _, logs = make_factory(monkeypatch, [FlakySm(1), FlakySm(1), FlakySm(0)])
    with pytest.raises(KeydError) as e: k.get_secret(42, "wallet")
    assert (e.value.code, e.value.status) == ("internal", 500) and "NoCredentialsError" in e.value.detail
    assert len(calls) == 2 and json.loads(logs[-1])["reason"] == "internal"

def test_kms_decrypt_retry_reuses_attestation_and_key(monkeypatch):
    seen = []
    def decrypt(kms, ct, app, doc, key):
        seen.append((kms, doc, key))
        if kms == "kms0": raise NoCredentialsError()
        return b"OK"
    k, calls, attests, _ = make_factory(monkeypatch, [FlakySm(0), FlakySm(0)], kmss=["kms0", "kms1"], decrypt=decrypt)
    assert k.get_secret(42, "wallet") == b"OK"
    assert len(calls) == 2 and len(attests) == 1
    assert [s[0] for s in seen] == ["kms0", "kms1"] and seen[0][1:] == seen[1][1:]

def test_kms_access_denied_not_retried(monkeypatch):
    class Kms:
        n = 0
        def decrypt(self, **kw):
            Kms.n += 1
            raise ClientError({"Error": {"Code": "AccessDeniedException", "Message": "x"}}, "Decrypt")
    k, calls, _, logs = make_factory(monkeypatch, [FlakySm(0), FlakySm(0)], kmss=[Kms(), Kms()],
                                     decrypt=release_mod.decrypt_for_recipient)
    with pytest.raises(KeydError) as e: k.get_secret(42, "wallet")
    assert (e.value.code, e.value.status, e.value.detail) == ("kms-denied", 403, "AccessDeniedException")
    assert Kms.n == 1 and len(calls) == 1 and json.loads(logs[-1])["reason"] == "kms-denied"

def test_nocredentials_then_ok_over_http(monkeypatch, tmp_path):
    k, calls, _, _ = make_factory(monkeypatch, [FlakySm(1), FlakySm(0)])
    monkeypatch.setattr(server.identify_mod, "peer_pid", lambda conn: 42)
    sock = str(tmp_path / "k.sock")
    srv = server.make_server(sock, k); threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        c = UdsConn(sock); c.request("GET", "/v1/secrets/wallet"); r = c.getresponse()
        assert (r.status, r.read()) == (200, b"PLAIN(CT:ec2poc/a-wallet,wallet)") and len(calls) == 2
    finally:
        srv.shutdown(); srv.server_close()
