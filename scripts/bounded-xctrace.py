#!/usr/bin/env python3
"""Run xctrace in a private process group with wall-time and bundle-size limits."""

from __future__ import annotations

import argparse
import errno
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path


POLL_SECONDS = 0.2
TERM_GRACE_SECONDS = 2.0
_STOP_SIGNAL: int | None = None


def _on_stop(signum: int, _frame: object) -> None:
    global _STOP_SIGNAL
    _STOP_SIGNAL = signum


def _tree_size(path: Path) -> int:
    """Count regular-file bytes without following symlinks."""
    if path.is_symlink():
        return 0
    if path.is_file():
        return path.stat().st_size
    total = 0
    if path.is_dir():
        for root, dirs, files in os.walk(path, followlinks=False):
            dirs[:] = [name for name in dirs if not (Path(root) / name).is_symlink()]
            for name in files:
                file = Path(root) / name
                try:
                    if not file.is_symlink():
                        total += file.stat().st_size
                except FileNotFoundError:
                    continue
    return total


def _stop_group(proc: subprocess.Popen[bytes]) -> None:
    """Stop only the process group created for this invocation."""
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    # Do not reap the session leader before escalation. Its unreaped PID keeps
    # this private process-group ID from being recycled as an unrelated job.
    time.sleep(TERM_GRACE_SECONDS)
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    try:
        kill_end = time.monotonic() + TERM_GRACE_SECONDS
        while time.monotonic() < kill_end and _group_has_live_members(proc.pid):
            time.sleep(POLL_SECONDS)
        if _group_has_live_members(proc.pid):
            raise OSError(f"recorder process group {proc.pid} did not stop")
    finally:
        try:
            proc.wait(timeout=TERM_GRACE_SECONDS)
        except subprocess.TimeoutExpired:
            raise OSError(f"recorder process {proc.pid} could not be reaped") from None


def _group_has_live_members(pgid: int) -> bool:
    """Inspect the private group, excluding exited processes awaiting reaping."""
    listing = subprocess.run(
        ["ps", "-A", "-o", "pid=,pgid=,stat="], capture_output=True, text=True
    )
    if listing.returncode != 0:
        raise OSError(f"could not inspect recorder process group: {listing.stderr.strip()}")
    leader_seen = False
    live_member_seen = False
    for line in listing.stdout.splitlines():
        fields = line.split(None, 2)
        if len(fields) == 3 and fields[0].isdigit() and fields[1].isdigit() and int(fields[1]) == pgid:
            leader_seen |= int(fields[0]) == pgid
            live_member_seen |= not fields[2].startswith(("Z", "X"))
    if not leader_seen:
        raise OSError(f"could not verify recorder process group {pgid} leader")
    return live_member_seen


def _run_bounded(argv: list[str], *, deadline: float, output: Path, max_bytes: int) -> tuple[int | None, str | None]:
    """Return process status, or an instrumentation failure reason."""
    try:
        proc = subprocess.Popen(argv, start_new_session=True)
    except OSError as error:
        return None, f"could not start recorder: {error}"
    reason: str | None = None
    # Popen.poll() reaps the leader. waitid(WNOWAIT) observes its exit while
    # reserving its PID, which also reserves this private process-group ID.
    try:
        while os.waitid(os.P_PID, proc.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT) is None:
            if _STOP_SIGNAL is not None:
                reason = f"interrupted by signal {_STOP_SIGNAL}"
                break
            if time.monotonic() >= deadline:
                reason = "wall-clock deadline exceeded"
                break
            if _tree_size(output) > max_bytes:
                reason = f"trace output exceeded {max_bytes} bytes"
                break
            time.sleep(min(POLL_SECONDS, max(0.0, deadline - time.monotonic())))
    except OSError:
        _stop_group(proc)
        raise
    if reason is not None:
        _stop_group(proc)
        return None, reason
    # A successful leader is not enough: helpers in its session may still be
    # writing the trace. Keep the leader unreaped while inspecting and stopping
    # the group, so the process-group ID cannot be assigned to another job.
    try:
        has_helpers = _group_has_live_members(proc.pid)
    except OSError:
        _stop_group(proc)
        raise
    if has_helpers:
        _stop_group(proc)
        return None, "recorder left background processes running"
    status = proc.wait()
    return status, None


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pid", type=int, required=True, help="PID of the app being profiled")
    parser.add_argument("--output", type=Path, required=True, help="destination for a validated .trace bundle")
    parser.add_argument("--template", default="Animation Hitches")
    parser.add_argument("--time-limit", default="45s", help="xctrace recording time limit")
    parser.add_argument("--max-seconds", type=float, default=120.0, help="external wall-clock limit, including read-back")
    parser.add_argument("--max-bytes", type=int, default=1_073_741_824, help="maximum trace bundle size")
    parser.add_argument("--xcrun", default="xcrun", help=argparse.SUPPRESS)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    if args.pid <= 0 or args.max_seconds <= 0 or args.max_bytes <= 0:
        print("instrumentation failure: pid and limits must be positive", file=sys.stderr)
        return 2
    destination = args.output.expanduser().absolute()
    if destination.exists() or destination.is_symlink():
        print(f"instrumentation failure: output already exists: {destination}", file=sys.stderr)
        return 2
    work: Path | None = None
    try:
        destination.parent.mkdir(parents=True, exist_ok=True)
        signal.signal(signal.SIGINT, _on_stop)
        signal.signal(signal.SIGTERM, _on_stop)
        deadline = time.monotonic() + args.max_seconds
        work = Path(tempfile.mkdtemp(prefix="burin-xctrace-", dir=os.environ.get("TMPDIR")))
        trace = work / "capture.trace"
        commands = [
            [args.xcrun, "xctrace", "record", "--template", args.template, "--attach", str(args.pid), "--time-limit", args.time_limit, "--output", str(trace)],
            [args.xcrun, "xctrace", "export", "--input", str(trace), "--toc"],
        ]
        for argv_part in commands:
            status, failure = _run_bounded(argv_part, deadline=deadline, output=trace, max_bytes=args.max_bytes)
            if failure:
                print(f"instrumentation failure: {failure}", file=sys.stderr)
                return 1
            if _STOP_SIGNAL is not None:
                print(f"instrumentation failure: interrupted by signal {_STOP_SIGNAL}", file=sys.stderr)
                return 1
            if _tree_size(trace) > args.max_bytes:
                print(f"instrumentation failure: trace output exceeded {args.max_bytes} bytes", file=sys.stderr)
                return 1
            if status != 0:
                print(f"instrumentation failure: {' '.join(argv_part[:3])} exited {status}", file=sys.stderr)
                return 1
        if not trace.is_dir() or _tree_size(trace) == 0:
            print("instrumentation failure: recorder produced no readable trace bundle", file=sys.stderr)
            return 1
        if time.monotonic() > deadline:
            print("instrumentation failure: wall-clock deadline exceeded", file=sys.stderr)
            return 1
        if destination.exists() or destination.is_symlink():
            print(f"instrumentation failure: output appeared during capture: {destination}", file=sys.stderr)
            return 1
        # xctrace export --toc above is the read-back control. Only now is the
        # completed bundle promoted out of the private disposable directory.
        try:
            os.rename(trace, destination)
        except OSError as error:
            if error.errno != errno.EXDEV:
                raise
            shutil.copytree(trace, destination)
        print(f"trace ready: {destination} ({_tree_size(destination)} bytes)")
        return 0
    except OSError as error:
        print(f"instrumentation failure: {error}", file=sys.stderr)
        return 1
    finally:
        # `work` was created by mkdtemp in the system temp directory and its
        # exact resolved path is the only disposable tree removed here.
        if work is not None and work.parent == Path(os.environ.get("TMPDIR", tempfile.gettempdir())).absolute() and work.name.startswith("burin-xctrace-"):
            shutil.rmtree(work)


if __name__ == "__main__":
    raise SystemExit(main())
