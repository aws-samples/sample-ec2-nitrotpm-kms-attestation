# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
from keyd import identify
from keyd.errors import KeydError
import pytest

def test_unit_of_cgroup_v2():
    assert identify.unit_of_cgroup("0::/system.slice/app-wallet.service\n") == "app-wallet.service"

def test_unit_of_cgroup_transient_scope_is_not_a_service():
    assert identify.unit_of_cgroup("0::/user.slice/user-0.slice/session-3.scope\n") is None

@pytest.mark.parametrize("text", [
    "0::/system.slice/app-web.service/sub\n",                                            # subcgroup of an app unit
    "0::/user.slice/user-1000.slice/user@" "1000.service/app.slice/app-wallet.service\n",   # user unit
    "0::/system.slice/app-x.service/app-wallet.service\n",                               # delegated subcgroup
    "0::/system.slice/sshd.service\n",                                                   # not an app-* unit
    "0::/user.slice/user-0.slice/session-3.scope\n",                                     # scope
    "12:memory:/system.slice/app-wallet.service\n1:name=systemd:/system.slice/app-wallet.service\n",  # v1 only
    "0::/system.slice/app-Wallet.service\n",                                             # not [a-z0-9-]
    "0::/system.slice/app-.service\n",
])
def test_unit_of_cgroup_rejects(text):
    assert identify.unit_of_cgroup(text) is None

def test_unit_of_cgroup_ignores_v1_lines_uses_v2():
    text = "12:memory:/system.slice/app-evil.service\n0::/system.slice/app-wallet.service\n"
    assert identify.unit_of_cgroup(text) == "app-wallet.service"

def test_unit_of_pid_not_app_unit(tmp_path):
    (tmp_path / "8").mkdir(); (tmp_path / "8" / "cgroup").write_text("0::/system.slice/app-a.service/sub\n")
    with pytest.raises(KeydError) as e:
        identify.unit_of_pid(8, proc_root=str(tmp_path))
    assert (e.value.code, e.value.status) == ("unknown-caller", 403)

def test_unit_of_pid_missing(tmp_path):
    with pytest.raises(KeydError) as e:
        identify.unit_of_pid(99, proc_root=str(tmp_path))
    assert e.value.code == "unknown-caller"

def test_unit_of_pid_reads_proc(tmp_path):
    (tmp_path / "7").mkdir(); (tmp_path / "7" / "cgroup").write_text("0::/system.slice/app-a.service\n")
    assert identify.unit_of_pid(7, proc_root=str(tmp_path)) == "app-a.service"

def fake_proc(tmp_path, pid, starttime_ticks, btime=1700000000, comm="(a) b)"):
    (tmp_path / "stat").write_text(f"cpu  1 2 3 4\nbtime {btime}\nprocesses 10\n")
    d = tmp_path / str(pid); d.mkdir()
    # fields 3..21 after comm, then field 22 = starttime
    rest = ["S"] + [str(i) for i in range(4, 22)] + [str(starttime_ticks)] + ["0"] * 30
    (d / "stat").write_text(f"{pid} {comm} " + " ".join(rest) + "\n")

def test_process_start_time_parses_after_last_paren(tmp_path):
    import os
    hz = os.sysconf("SC_CLK_TCK")
    fake_proc(tmp_path, 4242, starttime_ticks=hz * 50)
    assert identify.process_start_time(4242, proc_root=str(tmp_path)) == pytest.approx(1700000050.0)

def test_process_start_time_missing_pid(tmp_path):
    (tmp_path / "stat").write_text("btime 1700000000\n")
    with pytest.raises(KeydError) as e:
        identify.process_start_time(999999, proc_root=str(tmp_path))
    assert (e.value.code, e.value.status) == ("unknown-caller", 403)
