#!/usr/bin/env python3
"""Hermetic process and artifact tests for bounded-xctrace.py."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
WRAPPER = ROOT / "scripts" / "bounded-xctrace.py"


FAKE_RECORDER = r'''#!/usr/bin/env python3
import os, signal, subprocess, sys, time
from pathlib import Path
args = sys.argv[1:]
mode = os.environ["FAKE_MODE"]
def value(flag): return args[args.index(flag) + 1]
if args[:2] == ["xctrace", "record"]:
    output = Path(value("--output"))
    output.mkdir()
    data = output / "data"
    if mode == "success":
        data.write_bytes(b"trace-data")
        sys.exit(0)
    if mode == "helper":
        data.write_bytes(b"trace-data")
        helper = """import os, signal, time
from pathlib import Path
signal.signal(signal.SIGTERM, signal.SIG_IGN)
Path(os.environ["FAKE_PID_FILE"]).write_text(str(os.getpid()))
while True:
    with Path(os.environ["FAKE_TRACE_DATA"]).open("ab") as stream: stream.write(b"more-data")
    time.sleep(0.02)
"""
        subprocess.Popen([sys.executable, "-c", helper], env={**os.environ, "FAKE_TRACE_DATA": str(data)})
        while not Path(os.environ["FAKE_PID_FILE"]).exists(): time.sleep(0.01)
        sys.exit(0)
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    Path(os.environ["FAKE_PID_FILE"]).write_text(str(os.getpid()))
    while True:
        with data.open("ab") as stream: stream.write(b"x" * 131072)
        time.sleep(0.03)
elif args[:2] == ["xctrace", "export"]:
    Path(os.environ["FAKE_EXPORT_FILE"]).write_text("called")
    trace = Path(value("--input"))
    if not (trace / "data").is_file(): sys.exit(21)
    print("readable trace")
'''


def command(mode: str, max_bytes: int, output: Path, scratch: Path, pid_file: Path, max_seconds: float = 5) -> tuple[list[str], dict[str, str]]:
    scratch.mkdir()
    recorder = scratch / "fake-xcrun"
    recorder.write_text(FAKE_RECORDER)
    recorder.chmod(0o755)
    env = {**os.environ, "FAKE_MODE": mode, "FAKE_PID_FILE": str(pid_file),
           "FAKE_EXPORT_FILE": str(scratch / "export-called"), "TMPDIR": str(scratch)}
    return (
        [sys.executable, str(WRAPPER), "--pid", str(os.getpid()), "--output", str(output),
         "--max-seconds", str(max_seconds), "--max-bytes", str(max_bytes), "--xcrun", str(recorder)],
        env,
    )


def run(mode: str, max_bytes: int, output: Path, root: Path) -> subprocess.CompletedProcess[str]:
    cmd, env = command(mode, max_bytes, output, root / f"scratch-{output.stem}", root / f"{output.stem}.pid")
    return subprocess.run(cmd, text=True, capture_output=True, env=env, timeout=10)


def test_setup_failure(root: Path) -> None:
    spec = importlib.util.spec_from_file_location("bounded_xctrace", WRAPPER)
    assert spec and spec.loader
    wrapper = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(wrapper)
    args = ["--pid", str(os.getpid()), "--output", str(root / "missing" / "capture.trace")]

    for owner, method, message in (
        (wrapper.Path, "mkdir", "parent unavailable"),
        (wrapper.tempfile, "mkdtemp", "scratch unavailable"),
    ):
        stderr = io.StringIO()
        previous = {signum: signal.getsignal(signum) for signum in (signal.SIGINT, signal.SIGTERM)}
        try:
            with mock.patch.object(owner, method, side_effect=OSError(message)):
                with contextlib.redirect_stderr(stderr):
                    status = wrapper.main(args)
        finally:
            for signum, handler in previous.items():
                signal.signal(signum, handler)
        assert status == 1
        assert f"instrumentation failure: {message}" in stderr.getvalue()
        assert not (root / "missing" / "capture.trace").exists()


def process_is_live(pid: int) -> bool:
    status = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], text=True, capture_output=True)
    return status.returncode == 0 and bool(status.stdout.strip()) and not status.stdout.lstrip().startswith(("Z", "X"))


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="bounded-xctrace-output-") as temp:
        root = Path(temp)
        successful = run("success", 1024, root / "small.trace", root)
        assert successful.returncode == 0, successful.stderr
        assert "trace ready:" in successful.stdout
        assert (root / "small.trace" / "data").read_bytes() == b"trace-data"
        assert not list((root / "scratch-small").glob("burin-xctrace-*"))

        helper_pid_path = root / "helper.pid"
        try:
            helper = run("helper", 1024, root / "helper.trace", root)
            assert helper.returncode != 0, helper
            assert "instrumentation failure: recorder left background processes running" in helper.stderr
            assert not (root / "helper.trace").exists(), "live helper trace must not be promoted"
            assert not (root / "scratch-helper" / "export-called").exists(), "read-back must not start while helper is live"
            helper_pid = int(helper_pid_path.read_text())
            assert not process_is_live(helper_pid), f"recorder helper {helper_pid} survived wrapper cleanup"
            assert not list((root / "scratch-helper").glob("burin-xctrace-*"))
        finally:
            if helper_pid_path.exists():
                helper_pid = int(helper_pid_path.read_text())
                if process_is_live(helper_pid):
                    os.kill(helper_pid, signal.SIGKILL)

        limited = run("grow", 262144, root / "oversized.trace", root)
        assert limited.returncode != 0, limited
        assert "instrumentation failure: trace output exceeded" in limited.stderr, limited.stderr
        assert not (root / "oversized.trace").exists(), "failed trace must not be retained"
        assert not list((root / "scratch-oversized").glob("burin-xctrace-*"))

        expired = run("grow", 1 << 30, root / "expired.trace", root)
        assert expired.returncode != 0, expired
        assert "instrumentation failure: wall-clock deadline exceeded" in expired.stderr
        assert not list((root / "scratch-expired").glob("burin-xctrace-*"))

        cmd, env = command("grow", 1 << 30, root / "interrupted.trace", root / "scratch-interrupted", root / "interrupted.pid")
        unrelated = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"], start_new_session=True)
        wrapper = subprocess.Popen(cmd, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        try:
            pid_path = root / "interrupted.pid"
            limit = time.monotonic() + 3
            while not pid_path.exists() and time.monotonic() < limit:
                time.sleep(0.02)
            assert pid_path.exists(), "fake recorder was never started"
            recorder_pid = int(pid_path.read_text())
            wrapper.send_signal(signal.SIGINT)
            _stdout, stderr = wrapper.communicate(timeout=6)
            assert wrapper.returncode != 0
            assert "instrumentation failure: interrupted by signal" in stderr
            try:
                os.kill(recorder_pid, 0)
            except ProcessLookupError:
                pass
            else:
                raise AssertionError(f"recorder process {recorder_pid} survived wrapper cleanup")
            assert unrelated.poll() is None, "cleanup signaled a process outside the recorder session"
            assert not (root / "interrupted.trace").exists()
            assert not list((root / "scratch-interrupted").glob("burin-xctrace-*"))
        finally:
            if wrapper.poll() is None:
                wrapper.kill()
                wrapper.wait()
            unrelated.terminate()
            unrelated.wait(timeout=3)

        test_setup_failure(root)


if __name__ == "__main__":
    main()
