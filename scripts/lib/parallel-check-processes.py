"""Birth-bound observation and cleanup for the parallel check runner."""

import json
import hashlib
import importlib.util
import os
from pathlib import Path
import signal
import sys
import time

_spec = importlib.util.spec_from_file_location(
    "process_identity", Path(__file__).with_name("process_identity.py"))
_owner = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_owner)
identity = _owner.identity
same_process = _owner.same_process


def validate_native_launch():
    """Bind the waiting payload to public native launch and live owner birth."""
    context = json.loads(os.environ["BURIN_PROCESS_CUSTODY_CONTEXT"])
    directory = Path(context["directory"])
    started = json.loads((directory / "started.json").read_text())
    admitted = json.loads((directory / "admitted.json").read_text())
    if admitted != context or any(started.get(key) != value for key, value in context.items()):
        raise ValueError("native launch context differs")
    source = Path(__file__).with_name("process-custody.harn")
    if hashlib.sha256(source.read_bytes()).hexdigest() != context["source_sha256"]:
        raise ValueError("native launch source differs")
    owner = context["owner_identity"]
    if not same_process(owner, identity(owner["pid"])):
        raise ValueError("native adapter birth changed")
    root = identity(os.getppid())
    if root is None or (root["pid"] != started["pid"] and root["ppid"] != started["pid"]):
        raise ValueError("payload does not belong to the native guardian")
    group = os.getpgid(root["pid"])
    if group != started["process_group_id"]:
        raise ValueError("native payload group differs")
    marker = Path(os.environ["BURIN_OWNED_SCRATCH_ROOT"]) / ".burin-scratch-owner"
    expected = (f"schema=2\npid={owner['pid']}\npgid={group}\n"
                "settled=0\nkind=host-job-scratch\n")
    if marker.read_text() != expected:
        raise ValueError("native scratch ownership differs")
    row = dict(context=context, root_identity=root, process_group_id=group)
    fd = os.open(directory / "launch-root.json", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as target:
        json.dump(row, target)
        target.flush()
        os.fsync(target.fileno())


def live(record):
    current = identity(record["pid"])
    state = _owner.recorded_process_state(record, current)
    if state == "unmeasured":
        raise ValueError(json.dumps({"reason": "changed kernel identity; cleanup unproven",
                                    "expected_identity": record, "observed_identity": current}))
    return state == "live"


def capture(request):
    root = request.get("root") or identity(request["leader"])
    if root is None:
        return {"processes": []}
    if not live(root):
        return {"root": root, "processes": []}
    rows = {row[0]: row for row in request["rows"]}
    measured = {root["pid"]: root}

    def visit(pid, visiting):
        if pid in measured:
            return measured[pid]
        if pid in visiting or pid not in rows:
            return None
        parent = visit(rows[pid][1], visiting | {pid})
        if parent is None:
            return None
        current = identity(pid)
        if (current is None or current["status"] == 5
                or current["ppid"] != parent["pid"]
                or current["uid"] != os.getuid()
                or not same_process(parent, identity(parent["pid"]))):
            return None
        measured[pid] = current
        return current

    for pid in rows:
        visit(pid, set())
    # A vanished or replaced root cannot authorize newly observed children.
    if not live(root):
        return {"root": root, "processes": []}
    return {"root": root, "processes": [record for pid, record in measured.items()
                                        if pid != root["pid"]]}


def pending(records):
    return [record for record in records if live(record)]


def send(record, signum):
    # Re-read at the mutation boundary, including after each grace period.
    if not live(record):
        return False
    try:
        os.kill(record["pid"], signum)
        return True
    except ProcessLookupError:
        return False


def settle(records, grace):
    signalled = set()
    for signum in (signal.SIGTERM, signal.SIGKILL):
        for index, record in enumerate(records):
            if send(record, signum):
                signalled.add(index)
        deadline = time.monotonic() + grace
        while pending(records) and time.monotonic() < deadline:
            time.sleep(0.02)
    return [{"pid": record["pid"], "identity": record,
             "outcome": "survived" if live(record) else
             "signalled" if index in signalled else "already-gone"}
            for index, record in enumerate(records)]


def main():
    request = json.load(sys.stdin)
    action = request["action"]
    if action == "identity":
        result = identity(request["pid"])
    elif action == "capture":
        result = capture(request)
    elif action == "pending":
        result = [record["pid"] for record in pending(request["processes"])]
    elif action == "settle":
        result = settle(request["processes"], request["grace_ms"] / 1000)
    else:
        raise ValueError(f"unknown process operation: {action}")
    json.dump(result, sys.stdout)


if __name__ == "__main__":
    if sys.argv[1:] == ["--validate-native-launch"]:
        validate_native_launch()
    else:
        main()
