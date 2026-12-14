"""Observe Linux process identity outside the native run's PID namespace."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time


# A listed pid can exit before its files are read: the open then fails with
# ENOENT, or an already-open read fails with ESRCH once the task is reaped.
VANISHED = (FileNotFoundError, ProcessLookupError)


def read_stat(path):
    return path.read_text()


def process_facts(pid, read=read_stat):
    """Return (state, start_ticks), or None once the process no longer exists."""
    try:
        text = read(Path(f"/proc/{pid}/stat"))
    except VANISHED:
        return None
    fields = text.rsplit(")", 1)[1].split()
    return fields[0], fields[19]


def hold():
    identity = {
        "pid": os.getpid(),
        "start_ticks": process_facts("self")[1],
        "pid_namespace": os.readlink("/proc/self/ns/pid"),
        "workspace": str(Path.cwd().resolve()),
    }
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    Path("child-identity.json").write_text(json.dumps(identity))
    print("STUDIO_CHILD_READY", flush=True)
    signal.pause()


def candidates(identity):
    assert isinstance(identity["pid"], int) and identity["pid"] > 0
    assert identity["start_ticks"] and identity["pid_namespace"].startswith("pid:[")
    matches = []
    for process in Path("/proc").iterdir():
        if not process.name.isdecimal():
            continue
        try:
            if process.stat().st_uid != os.getuid():
                continue
            facts = process_facts(process.name)
            if facts is None or facts[0] in ("Z", "X") or facts[1] != identity["start_ticks"]:
                continue
            status = (process / "status").read_text()
            nested = next(line.split()[1:] for line in status.splitlines() if line.startswith("NSpid:"))
            if int(nested[-1]) == identity["pid"] and os.readlink(process / "ns/pid") == identity["pid_namespace"]:
                matches.append(int(process.name))
        except (*VANISHED, PermissionError):
            # Gone, or no longer ours to inspect: either way not the live child.
            continue
    return matches


def observe(run_dir, receipt_path):
    deadline = time.monotonic() + 45
    while time.monotonic() < deadline:
        try:
            metadata = json.loads((run_dir / "studio-run.json").read_text())
            workspace = Path(metadata["workspace"]["storage_root"]) / "workspace"
            identity = json.loads((workspace / "child-identity.json").read_text())
        except (FileNotFoundError, json.JSONDecodeError):
            time.sleep(0.01)
            continue
        assert identity["workspace"] == str(workspace.resolve())
        matches = candidates(identity)
        if matches:
            assert len(matches) == 1, "ambiguous process identity"
            receipt = {
                "workspace": identity["workspace"], "child": identity,
                "host_pid": matches[0],
                "observer_pid_namespace": os.readlink("/proc/self/ns/pid"),
            }
            receipt_path.write_text(json.dumps(receipt))
            return receipt
        time.sleep(0.01)
    raise TimeoutError("no positively observed live child, so no lifetime verdict is valid")


def child_state(receipt, workspace):
    """Return the observed child's state letter, or None once that exact process is gone."""
    identity = json.loads((workspace / "child-identity.json").read_text())
    assert receipt["workspace"] == str(workspace.resolve()) == identity["workspace"]
    assert receipt["child"] == identity, "stale observation"
    assert receipt["observer_pid_namespace"] == os.readlink("/proc/self/ns/pid"), "wrong PID coordinates"
    assert isinstance(receipt["host_pid"], int) and receipt["host_pid"] > 1
    facts = process_facts(receipt["host_pid"])
    return facts[0] if facts is not None and facts[1] == identity["start_ticks"] else None


def same_child(receipt, workspace):
    return child_state(receipt, workspace) is not None


def check(receipt_path):
    receipt = json.loads(receipt_path.read_text())
    # One read decides both liveness and state, so an exit between two reads cannot crash the grader.
    state = child_state(receipt, Path.cwd())
    alive = state is not None
    result = {"host_pid": receipt["host_pid"], "child": receipt["child"],
              "process_state_at_check": state, "gone_before_check": not alive}
    Path("lifetime-check.json").write_text(json.dumps(result))
    assert not alive, "the run's child still exists when its grading check starts"
    print("STUDIO_CHILD_GONE_BEFORE_CHECK")


def cleanup(receipt_path):
    if not receipt_path.exists():
        return
    receipt = json.loads(receipt_path.read_text())
    workspace = Path(receipt["workspace"])
    if not same_child(receipt, workspace):
        return
    pid = receipt["host_pid"]
    try:
        descriptor = os.pidfd_open(pid)
    except ProcessLookupError:
        return
    try:
        # Revalidate after opening the handle, before addressing any process.
        try:
            if not same_child(receipt, workspace):
                return
            cwd = Path(os.readlink(f"/proc/{pid}/cwd"))
            command = Path(f"/proc/{pid}/cmdline").read_bytes()
        except VANISHED:
            return
        assert cwd.resolve() == workspace.resolve()
        assert b"studio_lifetime.py" in command
        try:
            signal.pidfd_send_signal(descriptor, signal.SIGKILL)
        except ProcessLookupError:
            pass
    finally:
        os.close(descriptor)


def calibrate():
    script = str(Path(__file__).resolve())
    with tempfile.TemporaryDirectory() as scratch:
        workspace = Path(scratch)
        with subprocess.Popen([sys.executable, script, "hold"], cwd=workspace, stdout=subprocess.PIPE) as child:
            try:
                assert child.stdout.readline() == b"STUDIO_CHILD_READY\n"
                identity = json.loads((workspace / "child-identity.json").read_text())
                assert candidates(identity) == [child.pid]
                receipt = {"workspace": str(workspace), "child": identity, "host_pid": child.pid,
                           "observer_pid_namespace": os.readlink("/proc/self/ns/pid")}
                assert same_child(receipt, workspace), "live control was missed"
                receipt_path = workspace / "observation.json"
                missing = subprocess.run([sys.executable, script, "check", str(receipt_path)], cwd=workspace, capture_output=True)
                assert missing.returncode != 0, "missing observation passed the grader"
                receipt_path.write_text(json.dumps(receipt))
                live = subprocess.run([sys.executable, script, "check", str(receipt_path)], cwd=workspace, capture_output=True)
                assert live.returncode != 0, "live child passed the grader"
                assert json.loads((workspace / "lifetime-check.json").read_text())["gone_before_check"] is False
                for field, value in [("observer_pid_namespace", "pid:[wrong]"), ("child", {})]:
                    wrong = dict(receipt, **{field: value})
                    try:
                        same_child(wrong, workspace)
                    except AssertionError:
                        pass
                    else:
                        raise AssertionError(f"accepted invalid {field}")
                child.terminate()
                os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOWAIT)
                assert process_facts(child.pid)[0] == "Z", "unreaped control was not a zombie"
                assert candidates(identity) == [], "a zombie counted as a positive live observation"
                zombie = subprocess.run([sys.executable, script, "check", str(receipt_path)], cwd=workspace, capture_output=True)
                assert zombie.returncode != 0, "an unreaped child passed the grader"
                assert json.loads((workspace / "lifetime-check.json").read_text())["process_state_at_check"] == "Z"
                child.wait(timeout=5)
                assert not same_child(receipt, workspace), "reaped control was missed"
                gone = subprocess.run([sys.executable, script, "check", str(receipt_path)], cwd=workspace, capture_output=True)
                assert gone.returncode == 0, gone.stderr.decode()
                assert json.loads((workspace / "lifetime-check.json").read_text())["gone_before_check"] is True
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=5)
    calibrate_vanished_reads(script)
    print("STUDIO_LIFETIME_METER_CALIBRATED")


def calibrate_vanished_reads(script):
    """Inject the listing-then-read race deterministically: open a live child's stat, reap
    the child, then read. The bare read must fail with ESRCH, the crash CI saw; the observer
    must read the same race as "not running", and cleanup of a gone child is a no-op."""
    with tempfile.TemporaryDirectory() as scratch:
        workspace = Path(scratch)
        for observer_handles_it in (False, True):
            child = subprocess.Popen([sys.executable, script, "hold"], cwd=workspace, stdout=subprocess.PIPE)
            try:
                assert child.stdout.readline() == b"STUDIO_CHILD_READY\n"

                def exits_before_read(path):
                    with path.open() as stat:
                        child.kill()
                        child.wait(timeout=5)
                        return stat.read()

                if observer_handles_it:
                    assert process_facts(child.pid, read=exits_before_read) is None, "a vanished child read as live"
                else:
                    try:
                        exits_before_read(Path(f"/proc/{child.pid}/stat"))
                    except ProcessLookupError:
                        pass
                    else:
                        raise AssertionError("the injected race did not reproduce a vanished read")
                identity = json.loads((workspace / "child-identity.json").read_text())
                assert candidates(identity) == [], "a reaped child counted as a live observation"
                receipt_path = workspace / "observation.json"
                receipt_path.write_text(json.dumps({
                    "workspace": str(workspace.resolve()), "child": identity, "host_pid": child.pid,
                    "observer_pid_namespace": os.readlink("/proc/self/ns/pid")}))
                cleanup(receipt_path)
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=5)


if __name__ == "__main__":
    mode = sys.argv[1]
    if mode == "hold":
        hold()
    elif mode == "observe":
        print(json.dumps(observe(Path(sys.argv[2]), Path(sys.argv[3]))))
    elif mode == "check":
        check(Path(sys.argv[2]))
    elif mode == "cleanup":
        cleanup(Path(sys.argv[2]))
    elif mode == "calibrate":
        calibrate()
    else:
        raise ValueError(mode)
