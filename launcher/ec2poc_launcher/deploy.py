# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# launcher/ec2poc_launcher/deploy.py
"""Safe tarball extraction, the unit -> app registry read by keyd, and systemd-run of the app unit."""
import hashlib, io, json, os, posixpath, secrets, shutil, stat, subprocess, tarfile
from .manifest import LaunchError, valid_app


def _bad(detail):
    return LaunchError("bad-artifact", detail)


def _norm(name: str) -> str:
    """Archive member name -> normalised relative path ('' for the root '.'); refuses absolute paths and '..'."""
    if not name or name.startswith("/") or "\0" in name:
        raise _bad(f"absolute or empty member name {name!r}")
    parts = [p for p in name.split("/") if p not in ("", ".")]
    if ".." in parts:
        raise _bad(f"member name with '..': {name!r}")
    return "/".join(parts)


def _check_members(members):
    seen, symlinks, regular, implied_dirs = set(), set(), set(), set()
    for ti in members:
        rel = _norm(ti.name)
        if rel in seen:
            raise _bad(f"duplicate member {ti.name!r}")
        # never write through a symlink that the archive itself created
        parts = rel.split("/")
        for i in range(1, len(parts)):
            if "/".join(parts[:i]) in symlinks:
                raise _bad(f"member {ti.name!r} lies under an archive symlink")
        if ti.issym():
            tgt = ti.linkname
            if not tgt or tgt.startswith("/") or "\0" in tgt:
                raise _bad(f"symlink {ti.name!r} -> {tgt!r} is absolute")
            resolved = posixpath.normpath(posixpath.join(posixpath.dirname(rel), tgt))
            if resolved == ".." or resolved.startswith("../"):
                raise _bad(f"symlink {ti.name!r} -> {tgt!r} points outside")
            if rel in implied_dirs:
                raise _bad(f"symlink {ti.name!r} replaces a directory used by earlier members")
            symlinks.add(rel)
        elif ti.islnk():
            tgt = ti.linkname
            if not tgt or tgt.startswith("/"):
                raise _bad(f"hardlink {ti.name!r} -> {tgt!r} is absolute")
            t = _norm(tgt)
            if t not in regular:
                raise _bad(f"hardlink {ti.name!r} -> {tgt!r} is not an earlier regular file of the archive")
        elif ti.isreg():
            regular.add(rel)
        elif ti.isdir():
            pass
        else:
            raise _bad(f"member {ti.name!r} has unsupported type (device/fifo/other)")
        seen.add(rel)
        implied_dirs.update("/".join(parts[:i]) for i in range(1, len(parts)))
        # no setuid/setgid/sticky, no group/other write; extracted files are owned by root (tar uid/gid ignored)
        ti.mode &= 0o755
        ti.uid = ti.gid = 0
        ti.uname = ti.gname = "root"


def _within(path: str, root: str) -> bool:
    return path == root or path.startswith(root + os.sep)


def extract(tar_bytes: bytes, expected_sha256: str, dest: str) -> None:
    got = hashlib.sha256(tar_bytes).hexdigest()
    if got != expected_sha256:
        raise _bad(f"tarball sha256 {got} != signed {expected_sha256}")
    try:
        tf = tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:*")
        members = tf.getmembers()
    except (tarfile.TarError, OSError, EOFError) as e:
        raise _bad(f"not a readable tarball: {type(e).__name__}")
    with tf:
        _check_members(members)
        if os.path.lexists(dest):
            shutil.rmtree(dest) if os.path.isdir(dest) and not os.path.islink(dest) else os.unlink(dest)
        os.makedirs(os.path.dirname(os.path.abspath(dest)), mode=0o755, exist_ok=True)
        os.mkdir(dest, 0o755)
        try:
            # members are already validated (and modes sanitised) above; where the stdlib has extraction filters
            # (3.12+, backported to patched 3.8-3.11) also apply 'data' as a second, realpath-based check.
            kw = {"filter": "data"} if hasattr(tarfile, "data_filter") else {}
            tf.extractall(dest, members=members, **kw)
            real = os.path.realpath(dest)
            for top, dirs, files in os.walk(dest):
                for n in dirs + files:
                    p = os.path.join(top, n)
                    if os.path.islink(p) and not _within(os.path.realpath(p), real):
                        raise _bad(f"symlink {os.path.relpath(p, dest)} resolves outside the release")
        except BaseException as e:
            shutil.rmtree(dest, ignore_errors=True)
            if isinstance(e, LaunchError):
                raise
            if isinstance(e, (tarfile.TarError, OSError, EOFError)):
                raise _bad(f"extraction failed: {type(e).__name__}: {e}")
            raise


class Registry:
    """{"units": {"app-<app>.service": {"app","version","sha256"}}}, root-owned 0600, replaced atomically."""

    def __init__(self, path: str):
        self.path = path

    def _load(self) -> dict:
        try:
            with open(self.path) as f:
                doc = json.load(f)
        except FileNotFoundError:
            return {"units": {}}
        if not isinstance(doc, dict) or not isinstance(doc.get("units"), dict):
            raise LaunchError("internal", "registry file is malformed")
        return doc

    def _write(self, doc: dict) -> None:
        d = os.path.dirname(os.path.abspath(self.path))
        os.makedirs(d, mode=0o755, exist_ok=True)
        tmp = os.path.join(d, f".{os.path.basename(self.path)}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(fd, "w") as f:
                json.dump(doc, f, sort_keys=True)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, self.path)
        except BaseException:
            try: os.unlink(tmp)
            except FileNotFoundError: pass
            raise
        dfd = os.open(d, os.O_RDONLY)
        try: os.fsync(dfd)
        finally: os.close(dfd)

    def put(self, unit: str, rec: dict) -> None:
        doc = self._load()
        doc["units"][unit] = {k: rec[k] for k in ("app", "version", "sha256")}
        self._write(doc)

    def remove(self, unit: str) -> None:
        if not os.path.lexists(self.path):
            return
        doc = self._load()
        doc["units"].pop(unit, None)
        self._write(doc)


def stop_unit(app: str, run=subprocess.run) -> None:
    run(["systemctl", "stop", f"app-{app}.service"], check=False)
    run(["systemctl", "reset-failed", f"app-{app}.service"], check=False)  # fails if never loaded: ignored


def start_unit(app: str, root: str, exec_rel: str, run=subprocess.run, console: bool = False) -> None:
    """console=False (default): the app's stdout/stderr go to the journal only, so a noisy or crash-looping app cannot
    flush the boot evidence out of the serial console buffer; console=True (the demo apps, apps.json console_apps):
    journal + serial console (lp/10-deploy.sh smoke reads their lines there)."""
    if not valid_app(app):
        raise LaunchError("bad-manifest", f"invalid app name {app!r}")
    out = "journal+console" if console else "journal"
    stop_unit(app, run)
    argv = ["systemd-run", "--unit", f"app-{app}",
            "--property", "DynamicUser=yes",
            "--property", "NoNewPrivileges=yes",
            "--property", "CapabilityBoundingSet=",
            "--property", "ProtectSystem=strict",
            "--property", "PrivateTmp=yes",
            "--property", "BindReadOnlyPaths=/run/keyd/sock",
            "--property", f"StandardOutput={out}",
            "--property", f"StandardError={out}",
            f"--setenv=APP={app}",
            "--working-directory", root,
            f"{root}/{exec_rel}"]
    r = run(argv, check=False)
    if r.returncode != 0:
        raise LaunchError("start-failed", f"systemd-run app-{app} exited {r.returncode}")
