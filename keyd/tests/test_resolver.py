# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
import json, os, pytest
from keyd import resolver
from keyd.errors import KeydError

def test_static():
    r = resolver.StaticResolver({"app-wallet.service": "wallet"})
    assert r.app_of_unit("app-wallet.service") == "wallet"
    with pytest.raises(KeydError) as e: r.app_of_unit("sshd.service")
    assert e.value.code == "unknown-caller"

def _reg(tmp_path, data, mode=0o600):
    p = tmp_path / "registry.json"; p.write_text(json.dumps(data)); os.chmod(p, mode); return str(p)

def test_registry_lookup(tmp_path, monkeypatch):
    monkeypatch.setattr(resolver, "_TRUSTED_UID", os.getuid())
    p = _reg(tmp_path, {"units": {"app-web.service": {"app": "web", "version": "1", "sha256": "x"}}})
    assert resolver.RegistryResolver(p).app_of_unit("app-web.service") == "web"

def test_registry_rereads_file(tmp_path, monkeypatch):
    monkeypatch.setattr(resolver, "_TRUSTED_UID", os.getuid())
    p = _reg(tmp_path, {"units": {}}); r = resolver.RegistryResolver(p)
    with pytest.raises(KeydError): r.app_of_unit("app-web.service")
    _reg(tmp_path, {"units": {"app-web.service": {"app": "web"}}})
    assert r.app_of_unit("app-web.service") == "web"

def test_registry_group_writable_refused(tmp_path, monkeypatch):
    monkeypatch.setattr(resolver, "_TRUSTED_UID", os.getuid())
    p = _reg(tmp_path, {"units": {}}, mode=0o620)
    with pytest.raises(KeydError) as e: resolver.RegistryResolver(p).app_of_unit("app-web.service")
    assert e.value.code == "internal"

def test_registry_missing_file_is_unknown_caller(tmp_path):
    with pytest.raises(KeydError) as e: resolver.RegistryResolver(str(tmp_path / "none")).app_of_unit("app-x.service")
    assert e.value.code == "unknown-caller"

def test_registry_other_writable_refused(tmp_path, monkeypatch):
    monkeypatch.setattr(resolver, "_TRUSTED_UID", os.getuid())
    p = _reg(tmp_path, {"units": {"app-web.service": {"app": "web"}}}, mode=0o602)
    with pytest.raises(KeydError) as e: resolver.RegistryResolver(p).app_of_unit("app-web.service")
    assert (e.value.code, e.value.status) == ("internal", 500)

@pytest.mark.skipif(os.getuid() == 0, reason="needs a non-root owner to differ from _TRUSTED_UID=0")
def test_registry_wrong_owner_refused(tmp_path):
    p = _reg(tmp_path, {"units": {"app-web.service": {"app": "web"}}})  # owned by us, _TRUSTED_UID stays 0
    with pytest.raises(KeydError) as e: resolver.RegistryResolver(p).app_of_unit("app-web.service")
    assert (e.value.code, e.value.status) == ("internal", 500)

def test_registry_symlink_not_followed(tmp_path, monkeypatch):
    monkeypatch.setattr(resolver, "_TRUSTED_UID", os.getuid())
    target = _reg(tmp_path, {"units": {"app-web.service": {"app": "web"}}})
    link = tmp_path / "link.json"; os.symlink(target, link)
    with pytest.raises(KeydError) as e: resolver.RegistryResolver(str(link)).app_of_unit("app-web.service")
    assert (e.value.code, e.value.status) == ("internal", 500)  # O_NOFOLLOW -> ELOOP -> internal

def test_registry_parent_dir_writable_refused(tmp_path, monkeypatch):
    monkeypatch.setattr(resolver, "_TRUSTED_UID", os.getuid())
    d = tmp_path / "reg"; d.mkdir()
    p = _reg(d, {"units": {"app-web.service": {"app": "web"}}})
    os.chmod(d, 0o777)
    try:
        with pytest.raises(KeydError) as e: resolver.RegistryResolver(p).app_of_unit("app-web.service")
        assert (e.value.code, e.value.status) == ("internal", 500)
    finally:
        os.chmod(d, 0o700)
