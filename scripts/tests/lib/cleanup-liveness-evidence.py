#!/usr/bin/env python3
"""Case-9 command delegates: forward behavior, retain only closed probe metadata."""
import errno
import fcntl
import json
import os
from pathlib import Path
import shlex
import shutil
import stat
import subprocess
import sys
import time

LIMIT = 64
MAX_BYTES = 16384
RESULTS = {
    "process_list": {"nonempty", "empty", "failed"},
    "argv_match": {"match", "no_match", "unknown", "failed"},
    "handle_reader": {"busy", "idle", "unknown", "invalid", "failed"},
    "privileged_reader": {"busy", "idle", "unknown", "invalid", "failed"},
}
EXITS = {"0", "1", "2", "other", "signal", "spawn_failed"}


def install(directory):
    root = Path(directory)
    (root / "bin").mkdir(parents=True, mode=0o700)
    commands = {name: shutil.which(name) for name in ("ps", "awk", "python3", "sudo")}
    config = root / "commands.json"
    config.write_text(json.dumps(commands))
    config.chmod(0o600)
    for name, command in commands.items():
        # An absent sudo must remain absent: installing a delegate must not
        # enable a fallback the production path would not otherwise attempt.
        if command is None:
            continue
        argv = [sys.executable, str(Path(__file__).resolve()), "run", str(root), name]
        shim = root / "bin" / name
        shim.write_text("#!/bin/sh\nexec " + shlex.join(argv) + ' "$@"\n')
        shim.chmod(0o700)


def record(directory, row):
    try:
        fd = os.open(Path(directory) / "events.jsonl",
                     os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        with os.fdopen(fd, "r+b") as stream:
            fcntl.flock(stream, fcntl.LOCK_EX)
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                return
            data = stream.read(MAX_BYTES + 1)
            if len(data) > MAX_BYTES or (data and not data.endswith(b"\n")):
                return
            count = data.count(b"\n")
            if count > LIMIT:
                return
            event = {"overflow": True} if count == LIMIT else row
            stream.write(json.dumps(event, separators=(",", ":")).encode() + b"\n")
    except OSError:
        # A diagnostic fault must not turn the delegate's failure into idle,
        # or change its status. The report identifies missing/invalid evidence.
        pass


def stage_for(command, args):
    if command == "ps" and args == ["-axo", "pid=,ppid=,command="]:
        return "process_list"
    if command == "awk" and "FLEET_LIVENESS_TREE" in os.environ:
        return "argv_match"
    if command == "python3" and args and Path(args[0]).name == "cargo-target-liveness.py":
        return "handle_reader"
    if command == "sudo" and any(Path(arg).name == "cargo-target-liveness.py" for arg in args):
        return "privileged_reader"
    return None


def delegate(directory, command, args):
    real = json.loads((Path(directory) / "commands.json").read_text())[command]
    stage = stage_for(command, args)
    if stage is None:
        os.execv(real, [real, *args])
    started = time.monotonic()
    sample = bytearray()
    nonempty = False
    output_bytes = 0
    try:
        child = subprocess.Popen([real, *args], stdout=subprocess.PIPE)
        with child.stdout:
            while chunk := child.stdout.read(8192):
                # Forward stdout unchanged. Keep at most 65 bytes transiently
                # to recognize the handle reader's closed one-word protocol.
                nonempty |= any(byte != 10 for byte in chunk)
                output_bytes += len(chunk)
                if stage in ("handle_reader", "privileged_reader"):
                    sample.extend(chunk[:max(0, 65 - len(sample))])
                sys.stdout.buffer.write(chunk)
                sys.stdout.buffer.flush()
        code = child.wait()
        exit_kind = str(code) if code in (0, 1, 2) else "signal" if code < 0 else "other"
    except OSError as error:
        code = 127 if error.errno == errno.ENOENT else 126
        exit_kind = "spawn_failed"
    result = "failed"
    if stage == "argv_match":
        result = {0: "match", 1: "no_match", 2: "unknown"}.get(code, "failed")
    elif code == 0:
        if stage == "process_list":
            result = "nonempty" if nonempty else "empty"
        else:
            result = next((value for value in ("busy", "idle", "unknown")
                           if output_bytes <= 64 and bytes(sample).rstrip(b"\n") == value.encode()),
                          "invalid")
    record(directory, {"stage": stage, "exit": exit_kind, "result": result,
                       "elapsed_ms": min(86400000, max(0, int((time.monotonic() - started) * 1000)))})
    return code if code >= 0 else 128 - code


def report(directory):
    state, events = "unavailable", []
    try:
        fd = os.open(Path(directory) / "events.jsonl", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise ValueError()
            data = stream.read(MAX_BYTES + 1)
        if len(data) > MAX_BYTES or not data.endswith(b"\n"):
            raise ValueError()
        rows = [json.loads(line) for line in data.splitlines()]
        overflow = bool(rows and rows[-1] == {"overflow": True})
        if overflow:
            rows.pop()
        if not rows or len(rows) > LIMIT or (overflow and len(rows) != LIMIT):
            raise ValueError()
        for row in rows:
            if (not isinstance(row, dict) or set(row) != {"stage", "exit", "result", "elapsed_ms"}
                    or row["stage"] not in RESULTS or row["exit"] not in EXITS
                    or row["result"] not in RESULTS[row["stage"]]
                    or type(row["elapsed_ms"]) is not int or not 0 <= row["elapsed_ms"] <= 86400000):
                raise ValueError()
        state, events = ("overflow" if overflow else "recorded"), rows
    except FileNotFoundError:
        pass
    except (OSError, ValueError, TypeError, KeyError):
        state = "invalid"
    return {"scope": "observed_fixture_substages_only", "state": state, "events": events}


if __name__ == "__main__":
    try:
        operation, directory, *rest = sys.argv[1:]
        if operation == "install":
            install(directory)
        elif operation == "run":
            sys.exit(delegate(directory, rest[0], rest[1:]))
        elif operation == "report":
            print("FLEET_CLEANUP_FIXTURE_PROBES " + json.dumps(report(directory), separators=(",", ":")))
        else:
            raise ValueError()
    except (OSError, ValueError, TypeError, KeyError, IndexError):
        print("cleanup fixture evidence unavailable", file=sys.stderr)
        sys.exit(2)
