# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# keyd/keyd/identify.py
"""Who is calling: UDS peer PID -> systemd unit (cgroup v2)."""
import os, re, socket, struct
from .errors import KeydError

_APP_UNIT = re.compile(r"app-[a-z0-9][a-z0-9-]{0,62}\.service")

def unit_of_cgroup(text: str):
    """Accept only a cgroup v2 line `0::/system.slice/<unit>` with no further path components,
    where <unit> is an app-*.service. User units (user@<uid>.service/...), delegated subcgroups
    (/system.slice/x.service/...), scopes and cgroup v1 lines all yield None."""
    for line in text.splitlines():
        if not line.startswith("0::"):
            continue
        parts = line[3:].strip().split("/")
        if len(parts) == 3 and parts[0] == "" and parts[1] == "system.slice" and _APP_UNIT.fullmatch(parts[2]):
            return parts[2]
    return None

def unit_of_pid(pid: int, proc_root: str = "/proc") -> str:
    try:
        with open(os.path.join(proc_root, str(pid), "cgroup")) as f:
            unit = unit_of_cgroup(f.read())
    except OSError as e:
        raise KeydError("unknown-caller", 403, f"cannot read cgroup of pid {pid}: {e}")
    if not unit:
        raise KeydError("unknown-caller", 403, f"pid {pid} is not in a systemd service")
    return unit

def process_start_time(pid: int, proc_root: str = "/proc") -> float:
    """Start time of pid as UNIX epoch seconds: /proc/<pid>/stat field 22 (ticks since boot) + btime."""
    try:
        with open(os.path.join(proc_root, str(pid), "stat")) as f:
            stat = f.read()
        # comm (field 2) may contain spaces and ')': parse only what follows the last ')'.
        fields = stat[stat.rindex(")") + 1:].split()
        ticks = int(fields[22 - 3])  # fields[0] is field 3 (state)
        with open(os.path.join(proc_root, "stat")) as f:
            btime = next(int(l.split()[1]) for l in f if l.startswith("btime "))
        return btime + ticks / os.sysconf("SC_CLK_TCK")
    except (OSError, ValueError, IndexError, StopIteration) as e:
        raise KeydError("unknown-caller", 403, f"cannot read start time of pid {pid}: {e!r}")

def peer_pid(conn: socket.socket) -> int:
    pid, _uid, _gid = struct.unpack("3i", conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i")))
    return pid
