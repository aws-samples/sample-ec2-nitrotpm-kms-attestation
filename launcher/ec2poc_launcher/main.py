# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# launcher/ec2poc_launcher/main.py
"""For each configured app: current.json -> signed manifest -> verify -> tarball (sha256) -> extract -> register -> start.
A failure for one app denies only that app (not started, not registered, previous instance stopped) and the
launcher continues with the next one. Exit 0 only if every app was deployed."""
import json, os, subprocess, sys
from . import deploy
from .manifest import LaunchError, load_public_key, valid_app, verify

# config path: env EC2POC_LAUNCHER_CONFIG, set by <PREFIX>-launcher.service to /etc/<PREFIX>/apps.json (rendered at
# build time by infra/20-build.sh); no built-in default, so a unit without it fails instead of reading another path
CONFIG_ENV = "EC2POC_LAUNCHER_CONFIG"


def _log(rec: dict, console) -> None:
    line = json.dumps(rec)
    print(line, flush=True)
    if console:
        try:
            with open(console, "a") as f:
                f.write(line + "\n")
        except OSError:
            pass


def _deploy_one(app, cfg, fetch, pubkey, registry, run) -> dict:
    unit = f"app-{app}.service"
    try:
        cur = json.loads(fetch.get(f"releases/{app}/current.json"))
    except ValueError:
        raise LaunchError("bad-manifest", "current.json is not JSON")
    key = cur.get("manifest") if isinstance(cur, dict) else None
    if not isinstance(key, str) or not key:
        raise LaunchError("bad-manifest", "current.json has no manifest key")
    mbytes = fetch.get(key)
    try:
        sig = fetch.get(key + ".sig")
    except LaunchError as e:
        raise LaunchError("bad-signature", f"no signature for {key}: {e.detail}")
    m = verify(mbytes, sig, pubkey)
    if m["app"] != app:
        raise LaunchError("bad-manifest", f"manifest is for app {m['app']!r}, expected {app!r}")
    tar = fetch.get(f"releases/{app}/{app}-{m['version']}.tar.gz")
    dest = os.path.join(cfg["root"], app, m["version"])
    registry.remove(unit)  # nothing is registered for this unit from here until the verified release is registered
    deploy.extract(tar, m["sha256"], dest)
    ex = os.path.join(dest, m["exec"])
    real = os.path.realpath(dest)
    rex = os.path.realpath(ex)
    if not (rex.startswith(real + os.sep) and os.path.isfile(rex)):
        raise LaunchError("bad-artifact", f"exec {m['exec']!r} is not a regular file inside the release")
    # register BEFORE starting, so the app's first request already finds its entry (no unknown-caller race);
    # if the start fails, deploy_all removes the entry again (fail closed)
    registry.put(unit, {"app": app, "version": m["version"], "sha256": m["sha256"]})
    # console_apps (apps.json, infra/20-build.sh: the demo apps): their output also goes to the serial console
    deploy.start_unit(app, dest, m["exec"], run=run, console=app in (cfg.get("console_apps") or []))
    return {"event": "deploy", "app": app, "result": "allow", "unit": unit,
            "version": m["version"], "sha256": m["sha256"]}


def deploy_all(cfg, fetch, pubkey, registry, run) -> list:
    console = cfg.get("console")
    results = []
    for app in cfg["apps"]:
        if not valid_app(app):  # never let an unvalidated name reach a path or unit name
            rec = {"event": "deploy", "app": app, "result": "deny", "reason": "bad-manifest",
                   "detail": "invalid app name in launcher config"}
            _log(rec, console); results.append(rec)
            continue
        try:
            rec = _deploy_one(app, cfg, fetch, pubkey, registry, run)
        except Exception as e:
            err = e if isinstance(e, LaunchError) else LaunchError("internal", f"{type(e).__name__}: {e}")
            rec = {"event": "deploy", "app": app, "result": "deny", "reason": err.code, "detail": err.detail}
            unit = f"app-{app}.service"
            try:  # fail closed: a release we could not verify leaves no registered or running instance
                registry.remove(unit)
            except Exception as e2:
                rec["cleanup"] = f"registry remove failed: {type(e2).__name__}"
            try:
                deploy.stop_unit(app, run)
            except Exception as e2:
                rec["cleanup"] = f"stop failed: {type(e2).__name__}"
        _log(rec, console); results.append(rec)
    return results


def main(fetch=None, run=subprocess.run) -> int:
    path = os.environ.get(CONFIG_ENV)
    if not path:
        raise SystemExit(f"{CONFIG_ENV} is not set (the launcher unit sets it to /etc/<PREFIX>/apps.json)")
    with open(path) as f:
        cfg = json.load(f)
    cfg.setdefault("console", "/dev/console")
    with open(cfg["pubkey"], "rb") as f:
        pubkey = load_public_key(f.read())
    if fetch is None:
        import boto3
        from .fetch import S3Fetch
        fetch = S3Fetch(boto3.client("s3", region_name=cfg["region"]), cfg["bucket"])
    results = deploy_all(cfg, fetch, pubkey, deploy.Registry(cfg["registry"]), run)
    return 0 if all(r["result"] == "allow" for r in results) else 1


if __name__ == "__main__":
    sys.exit(main())
