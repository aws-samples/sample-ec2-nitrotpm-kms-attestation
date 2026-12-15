# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
import hashlib, io, json, os, stat, tarfile
import pytest
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
import base64
from ec2poc_launcher import deploy, main
from ec2poc_launcher.manifest import LaunchError


def _tar(members) -> bytes:
    """members: list of (name, kind, data_or_target)  kind in file|dir|symlink|hardlink|chr|fifo."""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as t:
        for name, kind, val in members:
            ti = tarfile.TarInfo(name)
            if kind == "file":
                ti.size = len(val); ti.mode = 0o755
                t.addfile(ti, io.BytesIO(val))
                continue
            if kind == "dir": ti.type = tarfile.DIRTYPE; ti.mode = 0o755
            elif kind == "symlink": ti.type = tarfile.SYMTYPE; ti.linkname = val
            elif kind == "hardlink": ti.type = tarfile.LNKTYPE; ti.linkname = val
            elif kind == "chr": ti.type = tarfile.CHRTYPE; ti.devmajor = 1; ti.devminor = 3
            elif kind == "fifo": ti.type = tarfile.FIFOTYPE
            t.addfile(ti)
    return buf.getvalue()


def _sha(b): return hashlib.sha256(b).hexdigest()


GOOD_TAR = [("./", "dir", None), ("./bin", "dir", None), ("./bin/demo-app", "file", b"#!/bin/sh\necho hi\n")]


def _extract_code(members, tmp_path):
    data = _tar(members)
    dest = tmp_path / "out"
    with pytest.raises(LaunchError) as e:
        deploy.extract(data, _sha(data), str(dest))
    assert not dest.exists()
    return e.value.code


@pytest.mark.parametrize("members", [
    [("../evil", "file", b"x")],
    [("./a/../../evil", "file", b"x")],
    [("/etc/evil", "file", b"x")],
    [("x", "symlink", "/etc/passwd")],
    [("x", "symlink", "../../etc/passwd")],
    [("a", "symlink", "."), ("a/l", "symlink", "..")],      # write through an archive symlink
    [("d", "dir", None), ("d/x", "symlink", "../..")],
    [("f", "file", b"x"), ("h", "hardlink", "/etc/passwd")],
    [("f", "file", b"x"), ("h", "hardlink", "../f")],
    [("h", "hardlink", "missing")],
    [("null", "chr", None)],
    [("p", "fifo", None)],
    [("f", "file", b"x"), ("f", "file", b"y")],               # duplicate member
    # chained symlinks: each target is inside the release when read lexically, but a -> sub/up/.. -> (sub/..)/.. is
    # the parent of the release on disk
    [("sub", "dir", None), ("sub/up", "symlink", ".."), ("a", "symlink", "sub/up/..")],
], ids=["dotdot", "nested-dotdot", "absolute", "symlink-abs", "symlink-rel-out", "through-symlink",
        "symlink-dir-out", "hardlink-abs", "hardlink-dotdot", "hardlink-missing", "chardev", "fifo", "duplicate",
        "chained-symlink-out"])
def test_unsafe_tar_is_bad_artifact(members, tmp_path):
    assert _extract_code(members, tmp_path) == "bad-artifact"


def test_sha_mismatch_is_bad_artifact_and_dest_not_created(tmp_path):
    data = _tar(GOOD_TAR); dest = tmp_path / "out"
    with pytest.raises(LaunchError) as e:
        deploy.extract(data, "0" * 64, str(dest))
    assert e.value.code == "bad-artifact" and not dest.exists()


def test_not_a_tar_is_bad_artifact(tmp_path):
    data = b"garbage"; dest = tmp_path / "out"
    with pytest.raises(LaunchError) as e:
        deploy.extract(data, _sha(data), str(dest))
    assert e.value.code == "bad-artifact" and not dest.exists()


def test_good_tar_extracted_and_dest_recreated(tmp_path):
    dest = tmp_path / "out"; dest.mkdir(); (dest / "stale").write_text("old")
    data = _tar(GOOD_TAR + [("./bin/link", "symlink", "demo-app"), ("./lib", "dir", None),
                            ("./lib/up", "symlink", "../bin/demo-app")])
    deploy.extract(data, _sha(data), str(dest))
    assert (dest / "bin" / "demo-app").read_bytes().startswith(b"#!/bin/sh")
    assert os.readlink(dest / "bin" / "link") == "demo-app"
    assert (dest / "lib" / "up").read_bytes().startswith(b"#!/bin/sh")
    assert not (dest / "stale").exists()


def test_setuid_bits_stripped(tmp_path):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as t:
        ti = tarfile.TarInfo("s"); ti.size = 1; ti.mode = 0o4777
        t.addfile(ti, io.BytesIO(b"x"))
    data = buf.getvalue(); dest = tmp_path / "out"
    deploy.extract(data, _sha(data), str(dest))
    mode = stat.S_IMODE(os.stat(dest / "s").st_mode)
    assert mode & (stat.S_ISUID | stat.S_ISGID | 0o022) == 0


def test_registry_put_remove_roundtrip(tmp_path):
    path = tmp_path / "keyd" / "registry.json"
    r = deploy.Registry(str(path))
    r.remove("app-x.service")  # no file yet: no error
    r.put("app-wallet.service", {"app": "wallet", "version": "1.0.0", "sha256": "a" * 64})
    r.put("app-web.service", {"app": "web", "version": "2", "sha256": "b" * 64})
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600
    assert stat.S_IMODE(os.stat(path.parent).st_mode) == 0o755
    doc = json.loads(path.read_text())
    assert doc == {"units": {"app-wallet.service": {"app": "wallet", "version": "1.0.0", "sha256": "a" * 64},
                             "app-web.service": {"app": "web", "version": "2", "sha256": "b" * 64}}}
    r.remove("app-wallet.service")
    assert json.loads(path.read_text()) == {"units": {"app-web.service": {"app": "web", "version": "2", "sha256": "b" * 64}}}
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600
    assert [p.name for p in path.parent.iterdir()] == ["registry.json"]  # no tmp leftovers


def test_registry_keyd_resolver_accepts_mode(tmp_path):
    # the written file must satisfy keyd's no-group/other-write rule
    path = tmp_path / "registry.json"
    deploy.Registry(str(path)).put("app-a.service", {"app": "a", "version": "1", "sha256": "c" * 64})
    assert os.stat(path).st_mode & 0o022 == 0


def test_start_unit_argv():
    calls = []
    def run(argv, **kw):
        calls.append(argv)
        class R: returncode = 1 if argv[0] == "systemctl" else 0
        return R()
    deploy.start_unit("wallet", "/var/lib/ec2poc/apps/wallet/1.0.0", "bin/demo-app", run=run)
    assert calls[0] == ["systemctl", "stop", "app-wallet.service"]
    assert calls[1] == ["systemctl", "reset-failed", "app-wallet.service"]
    assert calls[2] == ["systemd-run", "--unit", "app-wallet",
                        "--property", "DynamicUser=yes", "--property", "NoNewPrivileges=yes",
                        "--property", "CapabilityBoundingSet=", "--property", "ProtectSystem=strict",
                        "--property", "PrivateTmp=yes", "--property", "BindReadOnlyPaths=/run/keyd/sock",
                        "--property", "StandardOutput=journal", "--property", "StandardError=journal",
                        "--setenv=APP=wallet",
                        "--working-directory", "/var/lib/ec2poc/apps/wallet/1.0.0",
                        "/var/lib/ec2poc/apps/wallet/1.0.0/bin/demo-app"]
    assert len(calls) == 3


def test_start_unit_console_only_when_asked():
    calls = []
    def run(argv, **kw):
        calls.append(argv)
        class R: returncode = 0
        return R()
    deploy.start_unit("wallet", "/r", "bin/x", run=run, console=True)
    assert "StandardOutput=journal+console" in calls[2] and "StandardError=journal+console" in calls[2]
    assert "StandardOutput=journal" not in calls[2]


def test_start_unit_failure_raises():
    def run(argv, **kw):
        class R: returncode = 1
        return R()
    with pytest.raises(LaunchError) as e:
        deploy.start_unit("wallet", "/r", "bin/x", run=run)
    assert e.value.code == "start-failed"


# ---- deploy_all ---------------------------------------------------------------------------------

class FakeFetch(dict):
    def get(self, key):
        if key not in self:
            raise LaunchError("fetch-failed", f"no such key {key}")
        return self[key]


class FakeRun:
    def __init__(self): self.calls = []
    def __call__(self, argv, **kw):
        self.calls.append(list(argv))
        class R: returncode = 0
        return R()
    def started(self):
        return [c[2] for c in self.calls if c[0] == "systemd-run"]
    def stopped(self):
        return [c[2] for c in self.calls if c[:2] == ["systemctl", "stop"]]


def _release(fetch, priv, app, version, tar_bytes, *, manifest_app=None, sha=None, sig_priv=None, exec_rel="bin/demo-app"):
    key = f"releases/{app}/{app}-{version}.manifest.json"
    m = {"app": manifest_app or app, "version": version, "sha256": sha or _sha(tar_bytes),
         "exec": exec_rel, "created": "2026-10-21T00:00:00Z"}
    data = json.dumps(m, sort_keys=True).encode()
    fetch[key] = data
    fetch[key + ".sig"] = base64.b64encode((sig_priv or priv).sign(data, ec.ECDSA(hashes.SHA256())))
    fetch[f"releases/{app}/current.json"] = json.dumps({"manifest": key}).encode()
    fetch[f"releases/{manifest_app or app}/{manifest_app or app}-{version}.tar.gz"] = tar_bytes


@pytest.fixture
def env(tmp_path):
    priv = ec.generate_private_key(ec.SECP256R1())
    cfg = {"apps": ["wallet", "web"], "root": str(tmp_path / "apps"), "registry": str(tmp_path / "run" / "registry.json")}
    return priv, cfg, FakeFetch(), FakeRun(), deploy.Registry(cfg["registry"])


def _units(cfg):
    try:
        with open(cfg["registry"]) as f: return json.load(f)["units"]
    except FileNotFoundError:
        return {}


def test_deploy_all_good_and_tampered(env, capsys):
    priv, cfg, fetch, run, reg = env
    good = _tar(GOOD_TAR)
    _release(fetch, priv, "wallet", "1.0.0", good)
    _release(fetch, priv, "web", "2.0.0", good)
    fetch["releases/web/web-2.0.0.tar.gz"] = good + b"tamper"  # tarball no longer matches the signed sha256
    res = main.deploy_all(cfg, fetch, priv.public_key(), reg, run)
    assert [(r["app"], r["result"]) for r in res] == [("wallet", "allow"), ("web", "deny")]
    assert res[1]["reason"] == "bad-artifact"
    assert run.started() == ["app-wallet"]
    units = _units(cfg)
    assert units == {"app-wallet.service": {"app": "wallet", "version": "1.0.0", "sha256": _sha(good)}}
    wroot = os.path.join(cfg["root"], "wallet", "1.0.0")
    assert run.calls[2][-1] == os.path.join(wroot, "bin/demo-app")
    assert os.path.isfile(os.path.join(wroot, "bin", "demo-app"))
    assert not os.path.exists(os.path.join(cfg["root"], "web", "2.0.0"))
    lines = [json.loads(l) for l in capsys.readouterr().out.splitlines() if l.startswith("{")]
    assert {"event": "deploy", "app": "web", "result": "deny", "reason": "bad-artifact"}.items() <= lines[-1].items()


def test_deploy_all_console_apps(env):
    """apps.json console_apps (the demo apps): journal+console; every other app: journal only."""
    priv, cfg, fetch, run, reg = env
    good = _tar(GOOD_TAR)
    cfg["apps"] = ["wallet", "trade-svc"]
    cfg["console_apps"] = ["wallet", "web"]
    _release(fetch, priv, "wallet", "1.0.0", good)
    _release(fetch, priv, "trade-svc", "1.0.0", good)
    main.deploy_all(cfg, fetch, priv.public_key(), reg, run)
    sr = {c[2]: c for c in run.calls if c[0] == "systemd-run"}
    assert "StandardOutput=journal+console" in sr["app-wallet"]
    assert "StandardOutput=journal" in sr["app-trade-svc"] and "StandardError=journal" in sr["app-trade-svc"]
    assert "StandardOutput=journal+console" not in sr["app-trade-svc"]
    del cfg["console_apps"]  # an older apps.json without the key: journal only for every app
    run.calls.clear()
    main.deploy_all(cfg, fetch, priv.public_key(), reg, run)
    assert all("StandardOutput=journal" in c for c in run.calls if c[0] == "systemd-run")


def test_deploy_all_app_mismatch_is_bad_manifest(env):
    priv, cfg, fetch, run, reg = env
    cfg["apps"] = ["wallet"]
    # current.json of wallet points at a validly signed manifest for app "web"
    _release(fetch, priv, "web", "1.0.0", _tar(GOOD_TAR))
    fetch["releases/wallet/current.json"] = json.dumps({"manifest": "releases/web/web-1.0.0.manifest.json"}).encode()
    res = main.deploy_all(cfg, fetch, priv.public_key(), reg, run)
    assert res == [{"event": "deploy", "app": "wallet", "result": "deny", "reason": "bad-manifest",
                    "detail": res[0]["detail"]}]
    assert run.started() == [] and _units(cfg) == {}


def test_deploy_all_missing_sig_is_bad_signature(env):
    priv, cfg, fetch, run, reg = env
    cfg["apps"] = ["wallet"]
    _release(fetch, priv, "wallet", "1.0.1", _tar(GOOD_TAR))
    del fetch["releases/wallet/wallet-1.0.1.manifest.json.sig"]
    res = main.deploy_all(cfg, fetch, priv.public_key(), reg, run)
    assert res[0]["reason"] == "bad-signature" and run.started() == []


def test_deploy_all_wrong_key_is_bad_signature(env):
    priv, cfg, fetch, run, reg = env
    cfg["apps"] = ["wallet"]
    _release(fetch, priv, "wallet", "1.0.0", _tar(GOOD_TAR), sig_priv=ec.generate_private_key(ec.SECP256R1()))
    res = main.deploy_all(cfg, fetch, priv.public_key(), reg, run)
    assert res[0]["reason"] == "bad-signature" and run.started() == []


def test_deploy_all_bad_app_name_skipped(env):
    priv, cfg, fetch, run, reg = env
    cfg["apps"] = ["../etc", "Wallet"]
    res = main.deploy_all(cfg, fetch, priv.public_key(), reg, run)
    assert [r["reason"] for r in res] == ["bad-manifest", "bad-manifest"]
    assert run.calls == [] and _units(cfg) == {}


def test_deploy_all_exec_missing_is_bad_artifact(env):
    priv, cfg, fetch, run, reg = env
    cfg["apps"] = ["wallet"]
    _release(fetch, priv, "wallet", "1.0.0", _tar(GOOD_TAR), exec_rel="bin/nothere")
    res = main.deploy_all(cfg, fetch, priv.public_key(), reg, run)
    assert res[0]["reason"] == "bad-artifact" and run.started() == []


def test_redeploy_failure_unregisters_and_stops_previous(env):
    priv, cfg, fetch, run, reg = env
    cfg["apps"] = ["wallet"]
    _release(fetch, priv, "wallet", "1.0.0", _tar(GOOD_TAR))
    assert main.deploy_all(cfg, fetch, priv.public_key(), reg, run)[0]["result"] == "allow"
    assert "app-wallet.service" in _units(cfg)
    # new release without a signature: the old unit must not stay registered or running
    _release(fetch, priv, "wallet", "1.0.1", _tar(GOOD_TAR))
    del fetch["releases/wallet/wallet-1.0.1.manifest.json.sig"]
    run.calls.clear()
    res = main.deploy_all(cfg, fetch, priv.public_key(), reg, run)
    assert res[0]["reason"] == "bad-signature"
    assert _units(cfg) == {} and run.started() == [] and run.stopped() == ["app-wallet.service"]


def test_registry_put_before_start(env):
    priv, cfg, fetch, run, reg = env
    cfg["apps"] = ["wallet"]
    good = _tar(GOOD_TAR)
    _release(fetch, priv, "wallet", "1.0.0", good)
    reg.put("app-wallet.service", {"app": "wallet", "version": "0.9", "sha256": "0" * 64})
    seen = []
    orig = run.__call__
    def spy(argv, **kw):
        if argv[0] == "systemd-run": seen.append(dict(_units(cfg)))
        return orig(argv, **kw)
    main.deploy_all(cfg, fetch, priv.public_key(), reg, spy)
    # at systemd-run time the NEW release is already registered (the old 0.9 entry is gone)
    assert seen == [{"app-wallet.service": {"app": "wallet", "version": "1.0.0", "sha256": _sha(good)}}]
    assert _units(cfg)["app-wallet.service"]["version"] == "1.0.0"


def test_start_failure_leaves_no_registry_entry(env, capsys):
    priv, cfg, fetch, run, reg = env
    _release(fetch, priv, "wallet", "1.0.0", _tar(GOOD_TAR))
    _release(fetch, priv, "web", "1.0.0", _tar(GOOD_TAR))
    reg.put("app-wallet.service", {"app": "wallet", "version": "0.9", "sha256": "0" * 64})
    calls = []
    def run_fail_wallet(argv, **kw):
        calls.append(list(argv))
        class R: returncode = 1 if argv[:3] == ["systemd-run", "--unit", "app-wallet"] else 0
        return R()
    res = main.deploy_all(cfg, fetch, priv.public_key(), reg, run_fail_wallet)
    assert [(r["app"], r["result"]) for r in res] == [("wallet", "deny"), ("web", "allow")]
    assert res[0]["reason"] == "start-failed" and res[0]["detail"] == "systemd-run app-wallet exited 1"
    assert "cleanup" not in res[0]
    units = _units(cfg)
    assert list(units) == ["app-web.service"] and units["app-web.service"]["version"] == "1.0.0"
    # the failed unit was stopped again after the failed start (fail closed)
    wallet_stops = [c for c in calls if c[:2] == ["systemctl", "stop"] and c[2] == "app-wallet.service"]
    assert len(wallet_stops) == 2
    lines = [json.loads(l) for l in capsys.readouterr().out.splitlines() if l.startswith("{")]
    assert lines[0]["app"] == "wallet" and lines[0]["result"] == "deny" and lines[0]["reason"] == "start-failed"


def test_main_exit_code(env, tmp_path, monkeypatch):
    priv, cfg, fetch, run, reg = env
    from cryptography.hazmat.primitives import serialization
    pub = tmp_path / "cosign.pub"
    pub.write_bytes(priv.public_key().public_bytes(serialization.Encoding.PEM,
                                                   serialization.PublicFormat.SubjectPublicKeyInfo))
    cfg.update(bucket="b", region="ap-northeast-1", pubkey=str(pub), console=None)
    cf = tmp_path / "apps.json"; cf.write_text(json.dumps(cfg))
    monkeypatch.setenv("EC2POC_LAUNCHER_CONFIG", str(cf))
    _release(fetch, priv, "wallet", "1.0.0", _tar(GOOD_TAR))
    _release(fetch, priv, "web", "1.0.0", _tar(GOOD_TAR))
    assert main.main(fetch=fetch, run=run) == 0
    del fetch["releases/web/current.json"]
    assert main.main(fetch=fetch, run=run) == 1


def test_main_requires_config_env(monkeypatch):
    monkeypatch.delenv("EC2POC_LAUNCHER_CONFIG", raising=False)
    with pytest.raises(SystemExit, match="EC2POC_LAUNCHER_CONFIG is not set"):
        main.main(fetch={}, run=lambda *a, **k: None)
