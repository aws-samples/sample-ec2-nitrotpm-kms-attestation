# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Local smoke test of ci/sign-release.sh (--key <file> --no-upload <dir>, no AWS) against the launcher."""
import json, os, secrets, shutil, subprocess
import pytest
from cryptography.hazmat.primitives.asymmetric import ec
from ec2poc_launcher import deploy, main, manifest
from ec2poc_launcher.manifest import LaunchError

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
pytestmark = pytest.mark.skipif(shutil.which("cosign") is None or shutil.which("bash") is None,
                                reason="cosign/bash not installed")


class DirFetch:
    def __init__(self, root): self.root = root
    def get(self, key):
        try:
            with open(os.path.join(self.root, key), "rb") as f: return f.read()
        except FileNotFoundError:
            raise LaunchError("fetch-failed", key)


class FakeRun:
    def __init__(self): self.calls = []
    def __call__(self, argv, **kw):
        self.calls.append(list(argv))
        class R: returncode = 0
        return R()


@pytest.fixture
def signed(tmp_path):
    # isolated copy of the scripts so lib.sh's config.env/.state never touch the real tree
    root = tmp_path / "repo"
    shutil.copytree(os.path.join(REPO, "ci"), root / "ci")
    shutil.copytree(os.path.join(REPO, "infra"), root / "infra")
    with open(os.path.join(REPO, "config.env.example")) as f:  # placeholder <account> is not valid shell
        (root / "config.env").write_text(f.read().replace("<account>", "000000000000"))
    app = tmp_path / "app"; (app / "bin").mkdir(parents=True)
    (app / "bin" / "demo-app").write_text("#!/bin/sh\necho demo\n"); os.chmod(app / "bin" / "demo-app", 0o755)
    env = dict(os.environ, COSIGN_PASSWORD=secrets.token_hex(16))  # a fresh passphrase for the throwaway test key
    subprocess.run(["cosign", "generate-key-pair"], cwd=tmp_path, env=env, check=True, capture_output=True)
    out = tmp_path / "out"
    r = subprocess.run(["bash", str(root / "ci" / "sign-release.sh"), "wallet", "1.0.0", str(app), "bin/demo-app",
                        "--key", str(tmp_path / "cosign.key"), "--no-upload", str(out)],
                       env=env, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    pub = manifest.load_public_key((tmp_path / "cosign.pub").read_bytes())
    return out, pub, r.stdout.strip()


def test_sign_release_output_verifies(signed):
    out, pub, sha = signed
    d = out / "releases" / "wallet"
    assert json.loads((d / "current.json").read_text()) == {"manifest": "releases/wallet/wallet-1.0.0.manifest.json"}
    raw = (d / "wallet-1.0.0.manifest.json").read_bytes()
    m = manifest.verify(raw, (d / "wallet-1.0.0.manifest.json.sig").read_text(), pub)
    assert m["app"] == "wallet" and m["version"] == "1.0.0" and m["exec"] == "bin/demo-app" and m["sha256"] == sha
    assert list(json.loads(raw).keys()) == sorted(json.loads(raw).keys())
    with pytest.raises(LaunchError) as e:
        manifest.verify(raw, (d / "wallet-1.0.0.manifest.json.sig").read_text(),
                        ec.generate_private_key(ec.SECP256R1()).public_key())
    assert e.value.code == "bad-signature"


def test_sign_release_output_deploys(signed, tmp_path):
    out, pub, sha = signed
    cfg = {"apps": ["wallet"], "root": str(tmp_path / "apps"), "registry": str(tmp_path / "run" / "registry.json")}
    run = FakeRun()
    res = main.deploy_all(cfg, DirFetch(str(out)), pub, deploy.Registry(cfg["registry"]), run)
    assert res[0]["result"] == "allow", res
    dest = os.path.join(cfg["root"], "wallet", "1.0.0")
    assert run.calls[-1][-1] == os.path.join(dest, "bin/demo-app")
    assert os.access(os.path.join(dest, "bin", "demo-app"), os.X_OK)
    assert json.load(open(cfg["registry"]))["units"]["app-wallet.service"]["sha256"] == sha
