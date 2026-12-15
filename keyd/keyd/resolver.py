# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# keyd/keyd/resolver.py
"""Caller unit -> app. Static (scheme A, baked into the measured image) or registry (scheme B, written by the launcher)."""
import json, os
from .errors import KeydError
_TRUSTED_UID = 0

class StaticResolver:
    def __init__(self, units: dict): self.units = dict(units)
    def app_of_unit(self, unit: str) -> str:
        app = self.units.get(unit)
        if not app: raise KeydError("unknown-caller", 403, f"unit {unit} is not configured")
        return app

class RegistryResolver:
    def __init__(self, path: str): self.path = path
    def app_of_unit(self, unit: str) -> str:
        try:
            # O_NOFOLLOW: a symlinked registry is refused (ELOOP -> internal), never followed.
            fd = os.open(self.path, os.O_RDONLY | os.O_NOFOLLOW)
        except FileNotFoundError:
            raise KeydError("unknown-caller", 403, "no registry (launcher has not deployed anything)")
        except OSError as e:
            raise KeydError("internal", 500, f"registry not trusted (cannot open safely: {e})")
        with os.fdopen(fd) as f:
            st = os.fstat(f.fileno())  # check the opened file itself: no stat-then-open race
            if st.st_uid != _TRUSTED_UID or st.st_mode & 0o022:
                raise KeydError("internal", 500, "registry not trusted (owner/mode)")
            try:
                pst = os.stat(os.path.dirname(os.path.abspath(self.path)))
            except OSError as e:
                raise KeydError("internal", 500, f"registry not trusted (parent dir: {e})")
            if pst.st_uid != _TRUSTED_UID or pst.st_mode & 0o022:
                raise KeydError("internal", 500, "registry not trusted (parent dir owner/mode)")
            rec = (json.load(f).get("units") or {}).get(unit)
        if not rec or not rec.get("app"):
            raise KeydError("unknown-caller", 403, f"unit {unit} is not a deployed release")
        return rec["app"]
