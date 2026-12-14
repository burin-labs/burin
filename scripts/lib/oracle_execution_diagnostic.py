"""The external oracle's process verdict and bounded captured diagnostics."""

import json
import os
from pathlib import Path
import subprocess
import sys
import threading
import time
from typing import Literal, TypedDict

Decision = Literal["accepted", "rejected", "execution_failed"]
CommandStep = Literal["cargo_test", "cargo_build", "rustc_probe", "product_probe"]
VERDICT_SCHEMA = "burin.precise-refactor.verdict.v1"
EXIT_CODES: dict[Decision, int] = {"accepted": 0, "rejected": 1, "execution_failed": 2}
PROGRESS_SCHEMA = "burin.precise-refactor.command-progress.v1"
PROGRESS_FD_ENV = "BURIN_PRECISE_ORACLE_PROGRESS_FD"
COMMAND_STEPS = {"cargo_test", "cargo_build", "rustc_probe", "product_probe"}
STATE_FIRST_SECONDS = 5
STATE_INTERVAL_SECONDS = 30
STATE_MAX_RECORDS = 6
_command_observers: dict[str, threading.Event] = {}


class CargoLockState(TypedDict):
    path: str
    owners: list[int]
    ownership_measured: bool


class ProcessState(TypedDict):
    pid: int
    ppid: int
    start_ticks: int
    state: str
    cpu_ticks: int
    name: str
    wait: str
    compiler_environment: dict[str, str]
    compiler_phase: Literal["compile", "version", "other"] | None
    compiler_phase_measured: bool
    lock_count: int
    locks: list[CargoLockState]


class CommandStateSnapshot(TypedDict):
    root_pid: int
    process_rows_read: int | None
    process_rows_unmeasured: int | None
    root_measured: bool
    lock_rows_read: int | None
    lock_rows_unparsed: int | None
    lock_table_measured: bool
    subtree_count: int | None
    subtree_complete: bool
    processes: list[ProcessState]
    processes_omitted: int | None
    processes_unmeasured: int | None
    unavailable_reason: str | None


def _linux_command_state(root_pid: int) -> CommandStateSnapshot:
    """Read only the verifier's process subtree, fixed compiler keys and lock names."""
    rows = {}
    unread_rows = 0
    try:
        entries = list(Path("/proc").iterdir())
    except OSError as error:
        reason = "permission_denied" if isinstance(error, PermissionError) else "procfs_unavailable"
        return {"root_pid": root_pid, "process_rows_read": None, "process_rows_unmeasured": None,
                "root_measured": False, "subtree_complete": False,
                "lock_rows_read": None, "lock_rows_unparsed": None, "lock_table_measured": False,
                "subtree_count": None, "processes": [], "processes_omitted": None,
                "processes_unmeasured": None, "unavailable_reason": reason}
    for entry in entries:
        if not entry.name.isdigit():
            continue
        try:
            fields = (entry / "stat").read_text().split(") ", 1)[1].split()
            rows[int(entry.name)] = (int(fields[1]), fields)
        except (OSError, ValueError, IndexError):
            unread_rows += 1
            continue
    selected = {root_pid}
    while True:
        expanded = selected | {pid for pid, (parent, _) in rows.items() if parent in selected}
        if expanded == selected:
            break
        selected = expanded
    lock_names = {".cargo-lock", ".cargo-build-lock", ".cargo-artifact-lock", ".package-cache", ".package-cache-mutate"}
    lock_owners = {}
    lock_rows_read = 0
    lock_rows_unparsed = 0
    try:
        lock_lines = Path("/proc/locks").read_text().splitlines()
        for line in lock_lines:
            lock_rows_read += 1
            tokens = line.split()
            if len(tokens) > 1 and tokens[1] == "->":
                continue  # A waiting request is not its blocking lock's owner.
            try:
                major, minor, inode = tokens[5].split(":")
                key = (int(major, 16), int(minor, 16), int(inode))
                lock_owners.setdefault(key, []).append(int(tokens[4]))
            except (ValueError, IndexError):
                lock_rows_unparsed += 1
        locks_measured = True
    except OSError:
        locks_measured = False
    processes: list[ProcessState] = []
    for pid in sorted(selected):
        if pid not in rows:
            continue
        entry = Path("/proc") / str(pid)
        parent, fields = rows[pid]
        try:
            process: ProcessState = {"pid": pid, "ppid": parent, "start_ticks": int(fields[19]),
                       "state": fields[0], "cpu_ticks": int(fields[11]) + int(fields[12]),
                       "name": (entry / "comm").read_text().strip()[:64],
                       "wait": (entry / "wchan").read_text().strip()[:64],
                       "compiler_environment": {}, "compiler_phase": None,
                       "compiler_phase_measured": False, "lock_count": 0, "locks": []}
            if process["name"] in {"rustc", "sccache"}:
                try:
                    with (entry / "cmdline").open("rb") as command:
                        bounded = command.read(4097)
                    arguments = bounded[:4096].split(b"\0")
                    # A truncated final argument cannot establish a phase.
                    if len(bounded) > 4096:
                        arguments.pop()
                    if b"--crate-name" in arguments:
                        process["compiler_phase"] = "compile"
                    elif b"-vV" in arguments or b"--version" in arguments:
                        process["compiler_phase"] = "version"
                    elif len(bounded) <= 4096:
                        process["compiler_phase"] = "other"
                    process["compiler_phase_measured"] = process["compiler_phase"] is not None
                except OSError:
                    pass
            environment = {}
            permitted = {"CARGO_HOME", "CARGO_TARGET_DIR", "CARGO_BUILD_BUILD_DIR", "CARGO_BUILD_JOBS",
                         "CARGO_PROFILE_DEV_DEBUG", "CARGO_PROFILE_TEST_DEBUG", "CARGO_INCREMENTAL",
                         "CI", "CARGO_BUILD_INCREMENTAL"}
            for field in (entry / "environ").read_bytes().split(b"\0"):
                key, separator, value = field.partition(b"=")
                if separator and key.decode(errors="replace") in permitted:
                    environment[key.decode()] = value.decode(errors="replace")[:256]
            process["compiler_environment"] = environment
            locks = []
            for fd in (entry / "fd").iterdir():
                try:
                    path = os.readlink(fd)
                    if Path(path).name not in lock_names:
                        continue
                    stat = fd.stat()
                    key = (os.major(stat.st_dev), os.minor(stat.st_dev), stat.st_ino)
                    owners = lock_owners.get(key, [])
                    locks.append({"path": path[:256], "owners": owners[:4],
                                  "ownership_measured": locks_measured and lock_rows_unparsed == 0})
                except (OSError, ValueError):
                    continue
            process["lock_count"] = len(locks)
            process["locks"] = locks[:4]
            processes.append(process)
        except (OSError, ValueError, IndexError):
            continue
    # An unread ancestor can hide descendants whose stat rows were readable.
    # Global unread rows cannot be assigned to this subtree, so its missing
    # population is unknown rather than a measured zero.
    subtree_complete = unread_rows == 0 and root_pid in rows
    return {"root_pid": root_pid, "process_rows_read": len(rows),
            "process_rows_unmeasured": unread_rows, "subtree_complete": subtree_complete,
            "root_measured": root_pid in rows, "lock_rows_read": lock_rows_read,
            "lock_rows_unparsed": lock_rows_unparsed, "lock_table_measured": locks_measured,
            "subtree_count": len(processes), "processes": processes[:12],
            "processes_omitted": max(0, len(processes) - 12),
            "processes_unmeasured": len(selected) - len(processes) if subtree_complete else None,
            "unavailable_reason": None if subtree_complete else "partial_procfs"}


def _observe_command(step: str, descriptor: int, stopped: threading.Event) -> None:
    started = time.monotonic()
    delay = STATE_FIRST_SECONDS
    for _ in range(STATE_MAX_RECORDS):
        if stopped.wait(delay):
            return
        try:
            record = {"schema": PROGRESS_SCHEMA, "phase": "execution_state", "step": step,
                      "elapsed_ms": round((time.monotonic() - started) * 1000),
                      **_linux_command_state(os.getpid())}
            # One atomic pipe write; report any omitted processes explicitly.
            while len((json.dumps(record) + "\n").encode()) > 3500 and record["processes"]:
                record["processes"].pop()
                record["processes_omitted"] += 1
            if not stopped.is_set():
                os.write(descriptor, (json.dumps(record) + "\n").encode())
        except (OSError, ValueError) as error:
            try:
                failure = {"schema": PROGRESS_SCHEMA, "phase": "execution_state_error",
                           "step": step, "error_type": type(error).__name__}
                os.write(descriptor, (json.dumps(failure) + "\n").encode())
            except OSError:
                pass
            return
        delay = STATE_INTERVAL_SECONDS


def emit_command_progress(record: dict) -> None:
    descriptor = os.environ.get(PROGRESS_FD_ENV)
    if descriptor is None:
        return
    try:
        writer = int(descriptor)
        os.write(writer, (json.dumps({"schema": PROGRESS_SCHEMA, **record}) + "\n").encode())
        step = record.get("step")
        if sys.platform == "linux" and isinstance(step, str) and step in COMMAND_STEPS:
            if record.get("phase") == "command_start":
                stopped = threading.Event()
                previous = _command_observers.get(step)
                if previous is not None:
                    previous.set()
                _command_observers[step] = stopped
                threading.Thread(target=_observe_command, args=(step, writer, stopped),
                                 name="oracle-execution-state", daemon=True).start()
            elif record.get("phase") == "command_end":
                stopped = _command_observers.pop(step, None)
                if stopped is not None:
                    stopped.set()
    except (ValueError, OSError, RuntimeError):
        # Diagnostics cannot turn a semantic verdict into another outcome.
        return


def run_with_command_progress(argv, *, on_progress, **options) -> subprocess.CompletedProcess[str]:
    if os.name == "nt":
        # Keep the existing portable verdict path; Windows cannot pass POSIX FDs.
        return subprocess.run(argv, **options)
    supplied_environment = options.pop("env", None)
    environment = dict(os.environ if supplied_environment is None else supplied_environment)
    reader, writer = os.pipe()

    def drain() -> None:
        with os.fdopen(reader, encoding="utf-8") as stream:
            for line in stream:
                try:
                    record = json.loads(line)
                    if not isinstance(record, dict) or record.get("schema") != PROGRESS_SCHEMA:
                        raise ValueError("invalid progress record")
                    on_progress(record)
                except Exception as error:
                    # Missing diagnostics must stay visible without changing the verdict.
                    print(json.dumps({"schema": PROGRESS_SCHEMA, "phase": "transport_error",
                                      "error_type": type(error).__name__}), file=sys.stderr, flush=True)

    thread = threading.Thread(target=drain, name="oracle-command-progress")
    try:
        thread.start()
    except BaseException:
        os.close(reader)
        os.close(writer)
        raise
    environment[PROGRESS_FD_ENV] = str(writer)
    try:
        return subprocess.run(argv, env=environment, pass_fds=(writer,), **options)
    finally:
        os.close(writer)
        thread.join()


def encode_verdict(decision: Decision) -> str:
    return json.dumps({"schema": VERDICT_SCHEMA, "decision": decision})


def read_verdict(stderr: str, returncode: int) -> Decision | None:
    lines = stderr.splitlines()
    if not lines:
        return None
    try:
        value = json.loads(lines[-1])
    except json.JSONDecodeError:
        return None
    if not isinstance(value, dict) or set(value) != {"schema", "decision"}:
        return None
    if value["schema"] != VERDICT_SCHEMA:
        return None
    decision = value["decision"]
    if not isinstance(decision, str) or decision not in EXIT_CODES or EXIT_CODES[decision] != returncode:
        return None
    return decision


def execution_diagnostic(detail: str, *captured: str | bytes | None) -> str:
    detail = detail[:1000]
    output = "".join(
        value.decode("utf-8", errors="replace") if isinstance(value, bytes) else value or ""
        for value in captured
    )
    remaining = 4000 - len(detail) - bool(detail)
    return detail + ("\n" if detail and output else "") + output[-remaining:]
