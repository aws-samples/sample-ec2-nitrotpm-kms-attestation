# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# keyd/keyd/server.py
"""keyd: release a KMS-sealed secret only to a process running in a configured systemd unit."""
import http.server, json, os, re, socketserver, sys, threading, time
from botocore.exceptions import CredentialRetrievalError, EndpointConnectionError, NoCredentialsError
from . import attest as attest_mod, identify as identify_mod, release
from .errors import KeydError
from .resolver import RegistryResolver, StaticResolver

# Transient AWS client failures (e.g. instance-role credentials not yet resolvable from IMDS right after boot: boto3
# caches the failed credential lookup for the life of the client). On these the clients are rebuilt and the call is
# retried once. KMS denials (ClientError) are never retried.
_TRANSIENT = (NoCredentialsError, CredentialRetrievalError, EndpointConnectionError)
# secret name rule for the secret_prefix mapping (fullmatch, so no trailing newline)
_NAME_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")

class Keyd:
    def __init__(self, secrets, resolver, kms=None, sm=None, attest_fn=None, identify=identify_mod, log=print,
                 clients=None, secret_prefix=None):
        self.secrets, self.resolver = secrets, resolver
        self.secret_prefix = secret_prefix or None
        self.attest_fn, self.identify, self.log = attest_fn, identify, log
        # clients: factory returning a fresh (kms, sm) pair; without it the given kms/sm are fixed.
        self._factory = clients or (lambda: (kms, sm))
        self._lock = threading.Lock()
        self._clients = self._factory()

    def _aws(self, call):
        """call(kms, sm); on a transient client error rebuild the clients (once per failed pair) and retry once."""
        used = self._clients
        try:
            return call(*used)
        except _TRANSIENT:
            with self._lock:
                if self._clients is used:  # another thread may already have rebuilt them
                    self._clients = self._factory()
                fresh = self._clients
        try:
            return call(*fresh)
        except _TRANSIENT as e:
            raise KeydError("internal", 500, "aws retry failed: " + repr(e))

    def secret_for(self, name: str):
        """(secret_id, app the secret is bound to or None), or raise 404. Runs before any caller/AWS work.
        Explicit secrets[name] first; else secret_prefix + name for a valid name (no app binding: the KMS
        encryption context, the caller unit's app, decides)."""
        if name in self.secrets:
            return self.secrets[name]["secret_id"], self.secrets[name].get("app")
        if self.secret_prefix and _NAME_RE.fullmatch(name) and ".." not in name:
            return self.secret_prefix + name, None
        raise KeydError("unknown-secret", 404, name)

    def get_secret(self, pid: int, name: str, accepted_at: float = None) -> bytes:
        t0, rec = time.time(), {"pid": pid, "secret": name}
        try:
            sid, want = self.secret_for(name)
            if accepted_at is not None:
                # A process that started after the connection was accepted cannot be the connecting
                # peer: the pid was reused (1s tolerance for clock-tick rounding of start time).
                start = self.identify.process_start_time(pid)
                if start > accepted_at + 1.0:
                    raise KeydError("unknown-caller", 403, "caller pid was reused after connect")
            unit = self.identify.unit_of_pid(pid); rec["unit"] = unit
            app = self.resolver.app_of_unit(unit); rec["app"] = app
            if self.identify.unit_of_pid(pid) != unit:
                raise KeydError("unknown-caller", 403, "caller pid changed unit during lookup")
            if accepted_at is not None and self.identify.process_start_time(pid) != start:
                raise KeydError("unknown-caller", 403, "caller pid was reused during lookup")
            if want and want != app:
                raise KeydError("not-allowed", 403, f"secret {name} belongs to app {want}")
            ct = self._aws(lambda kms, sm: sm.get_secret_value(SecretId=sid)["SecretBinary"])
            key, der = release.new_ephemeral_key()
            doc = self.attest_fn(der)  # attestation doc and ephemeral key are reused by a retry
            out = self._aws(lambda kms, sm: release.decrypt_for_recipient(kms, ct, app, doc, key))
            rec.update(result="allow"); return out
        except KeydError as e:
            rec.update(result="deny", reason=e.code, detail=e.detail); raise
        except Exception as e:  # never leak a stack trace to the caller
            rec.update(result="deny", reason="internal", detail=repr(e)); raise KeydError("internal", 500, repr(e))
        finally:
            rec.update(ts=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), ms=int((time.time() - t0) * 1000))
            self.log(json.dumps(rec, ensure_ascii=False))

class UnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

def make_server(sock_path: str, keyd: Keyd) -> UnixHTTPServer:
    class Handler(http.server.BaseHTTPRequestHandler):
        timeout = 5  # seconds; a client must not be able to hold the connection open and choose the moment
        def setup(self):
            super().setup()
            # Bind the caller identity at accept time, before reading the request.
            self.accepted_at = time.time()
            try:
                self.peer = identify_mod.peer_pid(self.request)
            except Exception:
                self.peer = None
        def address_string(self): return "uds"
        def log_message(self, *a): pass
        def _send(self, status, body: bytes, ctype):
            self.send_response(status); self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
        def do_GET(self):
            if self.path == "/healthz":
                return self._send(200, b"ok", "text/plain")
            if not self.path.startswith("/v1/secrets/"):
                return self._send(404, b'{"reason":"not-found"}', "application/json")
            try:
                if self.peer is None:
                    raise KeydError("unknown-caller", 403, "cannot read peer credentials")
                body = keyd.get_secret(self.peer, self.path[len("/v1/secrets/"):], accepted_at=self.accepted_at)
                self._send(200, body, "application/octet-stream")
            except KeydError as e:
                self._send(e.status, json.dumps({"reason": e.code, "detail": e.detail}).encode(), "application/json")
    if os.path.exists(sock_path):
        os.unlink(sock_path)
    srv = UnixHTTPServer(sock_path, Handler)
    os.chmod(sock_path, 0o666)
    return srv

def main():
    import boto3
    region = os.environ["AWS_REGION"]
    with open(os.environ.get("KEYD_CONFIG", "/etc/keyd/config.json")) as f:
        cfg = json.load(f)
    mode = cfg.get("mode")
    if mode == "static":
        resolver = StaticResolver(cfg["units"])
    elif mode == "registry":
        resolver = RegistryResolver(cfg["registry"])
    else:
        print(json.dumps({"event": "fatal", "detail": f"unknown mode {mode!r}"}), file=sys.stderr, flush=True)
        sys.exit(2)
    secrets = cfg["secrets"]
    prefix = cfg.get("secret_prefix")
    if prefix is not None and not (isinstance(prefix, str) and prefix):
        print(json.dumps({"event": "fatal", "detail": f"bad secret_prefix {prefix!r}"}), file=sys.stderr, flush=True)
        sys.exit(2)
    lock = os.environ.get("KEYD_LOCK", "/run/keyd/tpm.lock")
    scrub = os.environ.get("KEYD_SCRUB", "/opt/keyd/tpm-scrub.sh")
    def clients():  # a fresh session each time, so a failed credential lookup is not cached
        sess = boto3.session.Session(region_name=region)
        return sess.client("kms"), sess.client("secretsmanager")
    keyd = Keyd(secrets, resolver, clients=clients,
                attest_fn=lambda der: attest_mod.attest(der, lock, scrub),
                log=lambda line: print(line, flush=True), secret_prefix=prefix)
    sock = os.environ.get("KEYD_SOCKET", "/run/keyd/sock/keyd.sock")
    os.makedirs(os.path.dirname(sock), exist_ok=True)
    print(json.dumps({"event": "start", "mode": mode, "socket": sock, "secrets": sorted(secrets),
                      "secret_prefix": prefix}), flush=True)
    make_server(sock, keyd).serve_forever()

if __name__ == "__main__":
    sys.exit(main())
