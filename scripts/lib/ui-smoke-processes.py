"""Track observed smoke descendants by kernel birth time, without argv logs."""

import argparse
import ctypes
import errno
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
import uuid

PARTIAL_TEARDOWN_EXIT = 2


_identity_spec = importlib.util.spec_from_file_location(
    "process_identity", Path(__file__).with_name("process_identity.py"))
_identity_owner = importlib.util.module_from_spec(_identity_spec)
_identity_spec.loader.exec_module(_identity_owner)
identity = _identity_owner.identity
same_process = _identity_owner.same_process


def executable_path(pid):
    if sys.platform == "linux":
        try:
            return Path(os.readlink(f"/proc/{pid}/exe")).resolve()
        except FileNotFoundError:
            return None
    lib = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
    lib.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    lib.proc_pidpath.restype = ctypes.c_int
    buffer = ctypes.create_string_buffer(4096)
    length = lib.proc_pidpath(pid, buffer, len(buffer))
    if length <= 0:
        if ctypes.get_errno() in (errno.ESRCH, errno.ENOENT):
            return None
        raise OSError(ctypes.get_errno(), f"cannot measure executable for process {pid}")
    return Path(os.fsdecode(buffer.value)).resolve()


def adopt(path, executable):
    """Bind a LaunchServices instance to a private bundle's kernel executable."""
    expected = executable.resolve(strict=True)
    listing = subprocess.check_output(["ps", "-axo", "pid=,uid="], text=True)
    pids = [int(pid) for pid, uid in (line.split() for line in listing.splitlines())
            if int(uid) == os.getuid()]
    if os.getpid() not in pids:
        raise ValueError("process census did not observe its known reader")
    matches = []
    for pid in pids:
        current = identity(pid)
        if current is None or current["uid"] != os.getuid() or current["status"] == 5:
            continue
        if executable_path(pid) == expected:
            matches.append(current)
    if len(matches) != 1:
        raise ValueError(f"private executable has {len(matches)} matching instances; expected 1")
    root = matches[0]
    if not same_process(root, identity(root["pid"])) or executable_path(root["pid"]) != expected:
        raise ValueError("launched instance changed during adoption")
    if not capture(path, root["pid"], initialize=True, expected_root=root):
        raise ValueError("launched instance exited before adoption")
    return root["pid"]


def signal_process(expected, signum):
    """Signal only the recorded kernel identity; never a recycled PID."""
    validate_recorded_identity(expected)
    if not same_process(expected, identity(expected["pid"])):
        return False
    try:
        os.kill(expected["pid"], signum)
        return True
    except ProcessLookupError:
        return False


def validate_recorded_identity(process):
    if (not isinstance(process, dict)
                or type(process.get("pid")) is not int or process["pid"] <= 1
                or process.get("uid") != os.getuid()
                or not isinstance(process.get("birth"), list)
                or len(process["birth"]) != 2
                or not all(isinstance(value, int) and value >= 0
                           for value in process["birth"])
                or process["birth"][0] == 0):
        raise ValueError("invalid process identity or owner")
    if "boot" in process:
        uuid.UUID(process["boot"])


def read_record(path):
    record = json.loads(path.read_text())
    if record.get("schema") != 1 or not record.get("processes"):
        raise ValueError("process census is missing its measured root")
    for process in record["processes"]:
        validate_recorded_identity(process)
    return record


def write_record(path, record):
    temporary = path.with_suffix(".writing")
    temporary.write_text(json.dumps(record))
    temporary.replace(path)


class LaunchObservationError(OSError):
    def __init__(self, reason, receipt):
        super().__init__(reason)
        self.receipt = receipt


class TreeChanged(ValueError):
    """An unsuspended descendant exited mid-census; the tree has not settled."""


class CensusRefusal(ValueError):
    """Retain the measured rejected identity without granting signal custody."""
    def __init__(self, reason, measured, expected=None):
        self.receipt = {"schema": "burin.process_observation_refusal.v1",
                        "reason": reason, "observed_identity": dict(measured)}
        if expected is not None:
            self.receipt["expected_identity"] = dict(expected)
        super().__init__(json.dumps(self.receipt, sort_keys=True))


def observe_launched_child(process, record_path, cleanup_path):
    """Record a new Popen child before transferring its exclusive custody."""
    if not isinstance(process, subprocess.Popen):
        raise TypeError("launch custody requires the actual Popen child")
    try:
        measured = identity(process.pid)
        if measured is None:
            raise ValueError("child exited before its kernel identity was measured")
        validate_recorded_identity(measured)
        if measured["pid"] != process.pid:
            raise ValueError("observer returned another child's identity")
        write_record(record_path, {"schema": 1, "processes": [measured]})
        return measured
    except (OSError, ValueError) as error:
        direct = {"scope": "popen-child", "pending": None, "returncode": None,
                  "platform": sys.platform}
        try:
            # Popen retains child custody: POSIX poll/wait serialize reaping;
            # Windows uses its held process handle. Never signal a saved PID
            # or infer authority over descendants from this startup failure.
            if process.poll() is None:
                process.kill()
            direct.update(pending=0, returncode=process.wait(timeout=2))
        except (OSError, subprocess.SubprocessError) as cleanup_error:
            direct["reason"] = ("direct child wait timed out"
                                if isinstance(cleanup_error, subprocess.TimeoutExpired)
                                else str(cleanup_error))
            try:
                returncode = process.poll()
                direct.update(pending=1 if returncode is None else 0, returncode=returncode)
            except OSError as observation_error:
                direct["observation_error"] = str(observation_error)
        receipt = {"state": "unmeasured", "launch_state": "launched-but-unobserved",
                   "launched_pid": process.pid, "reason": str(error), "observed": None,
                   "pending": None, "pending_reason": "kernel_identity_not_recorded",
                   "scope": "recorded-identities", "census_complete": False,
                   "unrecorded_descendants": "unknown", "direct_child": direct}
        try:
            write_record(cleanup_path, receipt)
        except OSError as receipt_error:
            receipt["receipt_write_error"] = str(receipt_error)
        raise LaunchObservationError(str(error), receipt) from error


def capture(path, root_pid, initialize=False, expected_root=None, require_stable=False):
    if initialize:
        root = identity(root_pid)
        if root is None or root["uid"] != os.getuid():
            raise ValueError("smoke root could not be measured")
        if expected_root is not None and not same_process(expected_root, root):
            raise ValueError("launched instance changed before census")
        record = {"schema": 1, "processes": [root]}
    else:
        record = read_record(path)
    root = record["processes"][0]
    if root["pid"] != root_pid:
        raise ValueError("smoke root differs from recorded root")
    if not same_process(root, identity(root_pid)):
        return False
    listing = subprocess.check_output(["ps", "-axo", "pid=,ppid=,stat=,comm="], text=True)
    rows = [line.split(None, 3) for line in listing.splitlines() if line.strip()]
    # A zombie has exited and cannot fork; its stopped parent can never reap it.
    rows = [row for row in rows if int(row[0]) == root_pid or not (len(row) > 2 and row[2].startswith("Z"))]
    parents = {int(row[0]): int(row[1]) for row in rows}
    names = {int(row[0]): row[3] if len(row) > 3 else "?" for row in rows}
    if parents.get(root_pid) is None:
        if identity(root_pid) is None:
            return False
        raise ValueError("process census did not observe its known root")
    seen = {(item["pid"], tuple(item["birth"])): item for item in record["processes"]}
    descendants = [root_pid]
    for parent in descendants:
        descendants.extend(pid for pid, ppid in parents.items() if ppid == parent)
    for pid in descendants[1:]:
        current = identity(pid)
        if current is None:
            if require_stable:
                raise TreeChanged(f"descendant {pid} ({names[pid]}) vanished during final census")
            continue
        recorded = seen.get((pid, tuple(current["birth"])))
        # Reparenting preserves custody over a recorded kernel identity.
        # A snapshot alone cannot grant custody over a newly observed orphan.
        if current["ppid"] != parents[pid] and (recorded is None or not same_process(recorded, current)):
            raise CensusRefusal(f"descendant {pid} changed ancestry during census", current)
        if (pid, tuple(current["birth"])) not in seen:
            if current["uid"] != os.getuid():
                raise CensusRefusal(f"descendant {pid} has a different owner", current)
            record["processes"].append(current)
    current_root = identity(root_pid)
    if current_root is None:
        return False
    if not same_process(root, current_root):
        raise ValueError("smoke root changed during census")
    write_record(path, record)
    return True


def pending(processes):
    remaining = []
    for item in processes:
        current = identity(item["pid"])
        state = _identity_owner.recorded_process_state(item, current)
        if state == "unmeasured":
            raise CensusRefusal(f"recorded process {item['pid']} changed kernel identity; cleanup unproven",
                                current, item)
        if state == "live":
            remaining.append(item)
    return remaining


def exiting(expected):
    current = identity(expected["pid"])
    return same_process(expected, current) and current.get("exiting") is True


def suspend(expected):
    if not signal_process(expected, signal.SIGSTOP):
        return False
    deadline = time.monotonic() + 2
    while True:
        current = identity(expected["pid"])
        # An exiting process ignores SIGSTOP and keeps its run state until it
        # becomes a zombie; it cannot fork again, so treat it like one.
        if current is None or current["status"] == 5 or current.get("exiting"):
            return False
        if not same_process(expected, current):
            raise CensusRefusal(f"recorded process {expected['pid']} changed kernel identity during suspension",
                                current, expected)
        if current["status"] == 4:
            return True
        if time.monotonic() >= deadline:
            raise RuntimeError(f"recorded process {expected['pid']} did not suspend "
                               f"(kernel state {current['status']})")
        time.sleep(0.01)


def freeze_tree(path):
    """Stabilize observed identities; snapshots cannot prove orphan lineage."""
    root = read_record(path)["processes"][0]
    if not pending([root]):
        return False
    frozen = set()
    deadline = time.monotonic() + 5
    while True:
        for item in pending(read_record(path)["processes"]):
            if time.monotonic() >= deadline:
                raise RuntimeError("descendant closure did not stabilize")
            key = (item["pid"], tuple(item["birth"]))
            if key not in frozen:
                if not suspend(item):
                    return False
                frozen.add(key)
        try:
            captured = capture(path, root["pid"], require_stable=True)
        except TreeChanged:
            if time.monotonic() >= deadline:
                raise RuntimeError("descendant closure did not stabilize")
            time.sleep(0.05)
            continue
        if not captured:
            return False
        live = pending(read_record(path)["processes"])
        if all((item["pid"], tuple(item["birth"])) in frozen for item in live):
            for item in live:
                current = identity(item["pid"])
                if not same_process(item, current) or current["status"] != 4:
                    return False
            return True
        if time.monotonic() >= deadline:
            raise RuntimeError("descendant closure did not stabilize")


def stop(path):
    # A vanished or exited root may have forked an unrecorded child. Stop
    # known identities, but never infer a complete tree from its absence.
    try:
        observed_tree_stable = freeze_tree(path)
    except (OSError, ValueError, RuntimeError):
        # A failed final census must not strand identities already suspended.
        # Kernel checks still exclude absent and recycled records from signals.
        for item in reversed(read_record(path)["processes"]):
            signal_process(item, signal.SIGKILL)
        raise
    processes = read_record(path)["processes"]
    # This is disposable fixture teardown, not graceful shutdown acceptance.
    # Resuming a frozen member before exit would reopen the fork window.
    for item in reversed(pending(processes)):
        signal_process(item, signal.SIGKILL)
    deadline = time.monotonic() + 2
    while pending(processes) and time.monotonic() < deadline:
        time.sleep(0.05)
    # A killed process can stay in exit teardown (a terminal app's exit drains
    # its tty); it cannot fork or run again, so it earns a longer bounded wait.
    exiting_deadline = time.monotonic() + 15
    while (pending(processes) and time.monotonic() < exiting_deadline
           and all(exiting(item) for item in pending(processes))):
        time.sleep(0.05)
    remaining = pending(processes)
    verdict = {"state": "failed" if remaining else "partial",
                      "observed": len(processes), "pending": len(remaining),
                      "pending_pids": [item["pid"] for item in remaining],
                      "pending_exiting": [item["pid"] for item in remaining if exiting(item)],
                      "scope": "recorded-identities",
                      "observed_tree_stable": bool(observed_tree_stable),
                      "census_complete": False,
                      "unrecorded_descendants": "unknown"}
    print(json.dumps(verdict))
    if remaining:
        raise RuntimeError("observed smoke processes did not exit")
    return verdict


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["init", "adopt", "alive", "record", "stop"])
    parser.add_argument("record", type=Path)
    parser.add_argument("--pid", type=int)
    parser.add_argument("--executable", type=Path)
    args = parser.parse_args()
    try:
        if args.action == "stop":
            stop(args.record)
            # Recorded identities exited, but no complete lineage was measured.
            # Never collapse this partial teardown into a successful stop exit.
            return PARTIAL_TEARDOWN_EXIT
        elif args.action == "adopt":
            if args.executable is None:
                raise ValueError("adoption requires the private executable")
            print(adopt(args.record, args.executable))
        elif args.action == "alive":
            root = read_record(args.record)["processes"][0]
            return 0 if pending([root]) else 1
        elif args.action == "init":
            if not capture(args.record, args.pid, initialize=True):
                raise RuntimeError("smoke root exited before initial measurement")
        else:
            while capture(args.record, args.pid):
                time.sleep(0.25)
        return 0
    except (OSError, ValueError, RuntimeError) as error:
        print(f"Process cleanup unproven: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
