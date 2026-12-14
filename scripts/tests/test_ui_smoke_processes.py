"""Exercise native descendant cleanup and refuse recycled or unmeasured identities."""

import importlib.util
import errno
import json
import os
import shutil
import signal
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


HELPER = Path(__file__).resolve().parents[1] / "lib/ui-smoke-processes.py"
SPEC = importlib.util.spec_from_file_location("ui_smoke_processes", HELPER)
processes = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(processes)

PARALLEL_HELPER = HELPER.with_name("parallel-check-processes.py")
PARALLEL_SPEC = importlib.util.spec_from_file_location("parallel_check_processes", PARALLEL_HELPER)
parallel = importlib.util.module_from_spec(PARALLEL_SPEC)
PARALLEL_SPEC.loader.exec_module(parallel)


class ParallelCleanupIdentityTests(unittest.TestCase):
    def test_capture_requires_real_parent_and_original_root_identity(self):
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
        try:
            root = parallel.identity(os.getpid())
            request = {"leader": os.getpid(), "root": root,
                       "rows": [[child.pid, os.getpid(), 0]]}
            captured = parallel.capture(request)["processes"]
            self.assertEqual([record["pid"] for record in captured], [child.pid])
            self.assertTrue(parallel.same_process(captured[0], parallel.identity(child.pid)))
            # A stale table cannot attach an unrelated process to the root.
            stranger = parallel.identity(os.getppid())
            self.assertIsNotNone(stranger)
            request["rows"] = [[stranger["pid"], os.getpid(), 0]]
            self.assertEqual(parallel.capture(request)["processes"], [])
            request["rows"] = [[child.pid, os.getpid(), 0]]
            request["root"] = {**root, "birth": [root["birth"][0] - 1, root["birth"][1]]}
            self.assertEqual(parallel.capture(request)["processes"], [])
        finally:
            child.kill()
            child.wait(timeout=2)

    def test_node_cleanup_never_signals_replacement_and_still_reaps_owned_child(self):
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
        try:
            record = parallel.identity(child.pid)
            self.assertIsNotNone(record, "known held child must be measured")
            stale = {**record, "birth": [record["birth"][0] - 1, record["birth"][1]]}
            runner = HELPER.parents[1] / "run-parallel-checks.ts"
            code = (f"import {{ settleDescendants }} from {json.dumps(runner.as_uri())};"
                    "let input = ''; for await (const part of process.stdin) input += part;"
                    "console.log(JSON.stringify(await settleDescendants(JSON.parse(input), 50)));")
            def cleanup(records):
                result = subprocess.run(["node", "--experimental-strip-types", "--no-warnings",
                                         "--input-type=module", "-e", code],
                                        input=json.dumps(records), text=True,
                                        capture_output=True, timeout=5, check=True)
                return json.loads(result.stdout)

            receipt = cleanup([stale])
            self.assertEqual(receipt[0]["outcome"], "already-gone")
            self.assertIsNone(child.poll(), "stale PID record signalled the replacement")
            # Spy at the actual mutation seam as well: survival alone would
            # miss a caught or ignored SIGTERM.
            with patch.object(parallel.os, "kill", wraps=os.kill) as send:
                self.assertEqual(parallel.settle([stale], 0.05)[0]["outcome"], "already-gone")
                send.assert_not_called()
            self.assertEqual(cleanup([record])[0]["outcome"], "signalled")
            self.assertEqual(child.wait(timeout=2), -signal.SIGTERM)
        finally:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=2)

    def test_identity_changes_during_grace_are_never_signalled_or_survivors(self):
        record = {"pid": 12345, "uid": os.getuid(), "birth": [10, 0], "status": 2}
        replacement = {**record, "birth": [11, 0]}
        current = [record]
        calls = []
        def signal_then_reuse(pid, signum):
            calls.append((pid, signum))
            current[0] = replacement
        with patch.object(parallel, "identity", side_effect=lambda pid: current[0]), \
                patch.object(parallel.os, "kill", side_effect=signal_then_reuse):
            receipt = parallel.settle([record], 0.01)
        self.assertEqual(calls, [(record["pid"], signal.SIGTERM)])
        self.assertEqual(receipt[0]["outcome"], "signalled")

    def test_real_survivor_and_unreadable_identity_fail_closed(self):
        record = {"pid": 12345, "uid": os.getuid(), "birth": [10, 0], "status": 2}
        with patch.object(parallel, "identity", return_value=record), \
                patch.object(parallel.os, "kill") as send:
            self.assertEqual(parallel.settle([record], 0)[0]["outcome"], "survived")
            self.assertEqual([call.args[1] for call in send.call_args_list],
                             [signal.SIGTERM, signal.SIGKILL])
        with patch.object(parallel, "identity", side_effect=PermissionError("unreadable")), \
                patch.object(parallel.os, "kill") as send:
            with self.assertRaises(PermissionError):
                parallel.settle([record], 0)
            send.assert_not_called()
        with patch.object(parallel, "identity", return_value={**record, "uid": record["uid"] + 1}):
            with self.assertRaisesRegex(ValueError, "cleanup unproven"):
                parallel.settle([record], 0)


class SmokeProcessesTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "linux", "actual Linux procfs disappearance")
    def test_linux_process_exit_between_proc_open_and_read_is_absent(self):
        self.assertIsNotNone(processes.identity(os.getpid()), "known reader must be measured")
        child = subprocess.Popen(["sleep", "30"])
        original = processes._identity_owner.read_proc_file
        reached = []

        def exit_before_read(directory, name):
            if name != "stat":
                return original(directory, name)
            with os.fdopen(os.open(name, os.O_RDONLY, dir_fd=directory)) as opened:
                child.terminate()
                child.wait(timeout=2)
                reached.append(True)
                return opened.read()

        try:
            with patch.object(processes._identity_owner, "read_proc_file", exit_before_read):
                self.assertIsNone(processes.identity(child.pid))
            self.assertEqual(reached, [True], "actual opened proc descriptor must be read after exit")
        finally:
            if child.poll() is None:
                child.terminate()
            child.wait(timeout=2)

    @unittest.skipUnless(sys.platform == "linux", "Linux process and boot identity boundaries")
    def test_linux_process_absence_does_not_swallow_unreadable_identity(self):
        pid = os.getpid()
        self.assertIsNotNone(processes.identity(pid))
        original = processes._identity_owner.read_proc_file
        for target, error in [
            ("stat", PermissionError(errno.EACCES, "unreadable process")),
            ("status", OSError(errno.EIO, "process I/O failure")),
        ]:
            with self.subTest(target=target, error=type(error).__name__):
                def refuse_read(directory, name):
                    if name == target:
                        raise error
                    return original(directory, name)

                with patch.object(processes._identity_owner, "read_proc_file", refuse_read):
                    with self.assertRaises(type(error)):
                        processes.identity(pid)
        with patch.object(Path, "read_text", side_effect=ProcessLookupError(errno.ESRCH, "unreadable boot identity")):
            with self.assertRaises(ProcessLookupError):
                processes.identity(pid)
        with patch.object(processes._identity_owner, "read_proc_file", side_effect=ProcessLookupError(errno.ESRCH, "exited during uid read")):
            self.assertIsNone(processes.identity(pid))

    @unittest.skipUnless(sys.platform == "darwin" and os.getuid() != 0, "Darwin non-root identity")
    def test_darwin_recycled_pid_owned_by_root_is_measured_not_refused(self):
        # A cleanup record whose PID the kernel reused for a root process must read as gone.
        launchd = processes.identity(1)
        self.assertEqual((launchd["pid"], launchd["uid"]), (1, 0))
        child = subprocess.Popen(["sleep", "30"])
        try:
            record = processes.identity(child.pid)
            self.assertEqual((record["ppid"], record["uid"]), (os.getpid(), os.geteuid()))
        finally:
            child.kill()
            child.wait()
        self.assertIsNone(processes.identity(child.pid))
        recycled = {**record, "pid": 1, "birth": [launchd["birth"][0] - 1, 0]}
        self.assertEqual(processes._identity_owner.recorded_process_state(recycled, launchd), "gone")

    @unittest.skipUnless(sys.platform == "linux" and os.getuid() != 0, "Linux non-root proc ownership")
    def test_linux_dumpability_does_not_change_the_process_owner(self):
        import ctypes
        lib = ctypes.CDLL(None, use_errno=True)
        dumpable = lib.prctl(3, 0, 0, 0, 0)  # PR_GET_DUMPABLE
        measured = processes.identity(os.getpid())
        try:
            self.assertEqual(lib.prctl(4, 0, 0, 0, 0), 0)  # PR_SET_DUMPABLE
            self.assertEqual(Path(f"/proc/{os.getpid()}/status").stat().st_uid, 0,
                             "control must reach root-owned proc metadata")
            self.assertTrue(processes.same_process(measured, processes.identity(os.getpid())))
            self.assertEqual(processes.identity(os.getpid())["uid"], os.geteuid())
        finally:
            lib.prctl(4, dumpable, 0, 0, 0)

    @unittest.skipUnless(sys.platform == "linux" and os.getuid() != 0, "Linux non-root process identity")
    def test_linux_proc_inode_owner_is_not_process_identity(self):
        from types import SimpleNamespace
        pid = os.getpid()
        self.assertEqual(processes.identity(pid)["uid"], os.geteuid())
        original = Path.stat

        def root_owned_inode(path, *args, **kwargs):
            if path == Path(f"/proc/{pid}"):
                return SimpleNamespace(st_uid=0)
            return original(path, *args, **kwargs)

        with patch.object(Path, "stat", root_owned_inode):
            self.assertEqual(processes.identity(pid)["uid"], os.geteuid())

    @unittest.skipUnless(sys.platform == "linux", "actual Linux procfs exit between identity fields")
    def test_linux_exit_after_birth_read_does_not_publish_a_mixed_identity(self):
        child = subprocess.Popen(["sleep", "30"])
        original = processes._identity_owner.read_proc_file
        reached = []

        def exit_after_birth(directory, name):
            result = original(directory, name)
            if name == "stat":
                child.terminate()
                child.wait(timeout=2)
                reached.append(True)
            return result

        try:
            with patch.object(processes._identity_owner, "read_proc_file", exit_after_birth):
                self.assertIsNone(processes.identity(child.pid))
            self.assertEqual(reached, [True])
        finally:
            if child.poll() is None:
                child.terminate()
            child.wait(timeout=2)

    def test_vanished_descendant_still_refuses_strict_final_census(self):
        root = {"pid": 42, "ppid": 1, "uid": os.getuid(), "birth": [100, 1], "status": 2}
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            processes.write_record(record, {"schema": 1, "processes": [root]})
            with patch.object(processes, "identity", side_effect=[root, None]), \
                    patch.object(processes.subprocess, "check_output", return_value="42 1\n43 42\n"):
                with self.assertRaisesRegex(ValueError, "vanished during final census"):
                    processes.capture(record, 42, require_stable=True)
            self.assertEqual(processes.read_record(record)["processes"], [root])

    def test_zombie_child_of_a_stopped_root_does_not_block_the_final_census(self):
        # The stopped app cannot reap an exited child, so its zombie would read as vanished forever.
        root = {"pid": 42, "ppid": 1, "uid": os.getuid(), "birth": [100, 1], "status": 4}
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            processes.write_record(record, {"schema": 1, "processes": [root]})
            with patch.object(processes, "identity", side_effect=[root, root]), \
                    patch.object(processes.subprocess, "check_output",
                                 return_value="42 1 T burin\n43 42 Z <defunct>\n"):
                self.assertTrue(processes.capture(record, 42, require_stable=True))
            self.assertEqual(processes.read_record(record)["processes"], [root])

    def test_zombie_root_still_reads_as_exited_not_unobserved(self):
        root = {"pid": 42, "ppid": 1, "uid": os.getuid(), "birth": [100, 1], "status": 2}
        exited = dict(root, status=5)
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            processes.write_record(record, {"schema": 1, "processes": [root]})
            with patch.object(processes, "identity", return_value=exited), \
                    patch.object(processes, "same_process", return_value=True), \
                    patch.object(processes.subprocess, "check_output", return_value="42 1 Z burin\n"):
                processes.capture(record, 42, require_stable=True)

    def test_an_exiting_process_reads_as_gone_rather_than_failing_to_suspend(self):
        # An IDE child tearing down at quit ignores SIGSTOP and stays runnable.
        child = {"pid": 43, "ppid": 42, "uid": os.getuid(), "birth": [101, 1], "status": 2}
        with patch.object(processes, "signal_process", return_value=True), \
                patch.object(processes, "identity", return_value=dict(child, exiting=True)):
            self.assertFalse(processes.suspend(child))

    def test_freeze_measures_again_when_an_unsuspended_child_exits_mid_census(self):
        root = {"pid": 42, "ppid": 1, "uid": os.getuid(), "birth": [100, 1], "status": 4}
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            processes.write_record(record, {"schema": 1, "processes": [root]})
            outcomes = [processes.TreeChanged("descendant 43 vanished during final census"), True]

            def capture(*_args, **_kwargs):
                outcome = outcomes.pop(0)
                if isinstance(outcome, Exception):
                    raise outcome
                return outcome

            with patch.object(processes, "capture", side_effect=capture), \
                    patch.object(processes, "suspend", return_value=True), \
                    patch.object(processes, "identity", return_value=root), \
                    patch.object(processes._identity_owner, "recorded_process_state", return_value="live"):
                self.assertTrue(processes.freeze_tree(record))
            self.assertEqual(outcomes, [])

    def test_root_exit_during_census_preserves_recorded_identity(self):
        root = {"pid": 42, "ppid": 1, "uid": os.getuid(), "birth": [100, 1], "status": 2}
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            processes.write_record(record, {"schema": 1, "processes": [root]})
            with patch.object(processes, "identity", side_effect=[root, None]), \
                    patch.object(processes.subprocess, "check_output", return_value=""), \
                    patch.object(processes.os, "kill") as kill:
                self.assertFalse(processes.capture(record, 42))
            self.assertEqual(processes.read_record(record)["processes"], [root])
            kill.assert_not_called()

    def test_missing_live_root_still_refuses_census(self):
        root = {"pid": 42, "ppid": 1, "uid": os.getuid(), "birth": [100, 1], "status": 2}
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            processes.write_record(record, {"schema": 1, "processes": [root]})
            with patch.object(processes, "identity", return_value=root), \
                    patch.object(processes.subprocess, "check_output", return_value=""), \
                    patch.object(processes.os, "kill") as kill:
                with self.assertRaisesRegex(ValueError, "did not observe its known root"):
                    processes.capture(record, 42)
            self.assertEqual(processes.read_record(record)["processes"], [root])
            kill.assert_not_called()

    def test_root_exit_after_census_does_not_publish_a_partial_tree(self):
        root = {"pid": 42, "ppid": 1, "uid": os.getuid(), "birth": [100, 1], "status": 2}
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            processes.write_record(record, {"schema": 1, "processes": [root]})
            with patch.object(processes, "identity", side_effect=[root, None]), \
                    patch.object(processes.subprocess, "check_output", return_value="42 1\n"):
                self.assertFalse(processes.capture(record, 42))
            self.assertEqual(processes.read_record(record)["processes"], [root])

    def test_replaced_root_after_census_still_refuses_observation(self):
        root = {"pid": 42, "ppid": 1, "uid": os.getuid(), "birth": [100, 1], "status": 2}
        replacement = {**root, "birth": [101, 1]}
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            processes.write_record(record, {"schema": 1, "processes": [root]})
            with patch.object(processes, "identity", side_effect=[root, replacement]), \
                    patch.object(processes.subprocess, "check_output", return_value="42 1\n"):
                with self.assertRaisesRegex(ValueError, "root changed during census"):
                    processes.capture(record, 42)
            self.assertEqual(processes.read_record(record)["processes"], [root])

    def test_refused_descendant_retains_kernel_identity_without_signal_custody(self):
        root = {"pid": 42, "ppid": 1, "uid": os.getuid(), "birth": [100, 1], "status": 2}
        child = {"pid": 43, "ppid": 42, "uid": os.getuid() + 1,
                 "birth": [101, 1], "status": 2, "boot": "00000000-0000-0000-0000-000000000001"}
        for measured, reason in [(child, "different owner"),
                                 ({**child, "ppid": 99}, "changed ancestry"),
                                 ({**child, "uid": os.getuid(), "ppid": 1}, "changed ancestry")]:
            with self.subTest(reason=reason), tempfile.TemporaryDirectory() as directory:
                record = Path(directory) / "record.json"
                processes.write_record(record, {"schema": 1, "processes": [root]})
                with patch.object(processes, "identity", side_effect=[root, measured]), \
                        patch.object(processes.subprocess, "check_output", return_value="42 1\n43 42\n"), \
                        patch.object(processes.os, "kill") as kill:
                    with self.assertRaisesRegex(ValueError, reason) as refusal:
                        processes.capture(record, 42)
                receipt = json.loads(str(refusal.exception))
                self.assertEqual(receipt, refusal.exception.receipt)
                self.assertEqual(receipt["schema"], "burin.process_observation_refusal.v1")
                self.assertEqual(receipt["observed_identity"], measured)
                self.assertEqual(processes.read_record(record)["processes"], [root])
                kill.assert_not_called()

    def test_recorded_descendant_keeps_custody_when_reparented_during_census(self):
        root = {"pid": 42, "ppid": 1, "uid": os.getuid(), "birth": [100, 1], "status": 2}
        child = {"pid": 43, "ppid": 42, "uid": os.getuid(), "birth": [101, 1], "status": 2}
        for stable in (False, True):
            with self.subTest(require_stable=stable), tempfile.TemporaryDirectory() as directory:
                record = Path(directory) / "record.json"
                processes.write_record(record, {"schema": 1, "processes": [root, child]})
                reparented = {**child, "ppid": 1}
                with patch.object(processes, "identity", side_effect=[root, reparented, root]), \
                        patch.object(processes.subprocess, "check_output", return_value="42 1\n43 42\n"), \
                        patch.object(processes.os, "kill") as kill:
                    self.assertTrue(processes.capture(record, 42, require_stable=stable))
                self.assertEqual(processes.read_record(record)["processes"], [root, child])
                kill.assert_not_called()

    def test_reparented_recorded_pid_requires_the_same_kernel_identity(self):
        boot = "00000000-0000-0000-0000-000000000001"
        root = {"pid": 42, "ppid": 1, "uid": os.getuid(), "birth": [100, 1], "status": 2, "boot": boot}
        child = {"pid": 43, "ppid": 42, "uid": os.getuid(), "birth": [101, 1], "status": 2, "boot": boot}
        for changed in [
            {"birth": [102, 1]},
            {"uid": os.getuid() + 1},
            {"boot": "00000000-0000-0000-0000-000000000002"},
        ]:
            with self.subTest(changed=changed), tempfile.TemporaryDirectory() as directory:
                record = Path(directory) / "record.json"
                processes.write_record(record, {"schema": 1, "processes": [root, child]})
                replacement = {**child, "ppid": 1, **changed}
                with patch.object(processes, "identity", side_effect=[root, replacement]), \
                        patch.object(processes.subprocess, "check_output", return_value="42 1\n43 42\n"), \
                        patch.object(processes.os, "kill") as kill:
                    with self.assertRaisesRegex(processes.CensusRefusal, "changed ancestry"):
                        processes.capture(record, 42)
                self.assertEqual(processes.read_record(record)["processes"], [root, child])
                kill.assert_not_called()

    def test_unobserved_launch_unwinds_only_held_child(self):
        with tempfile.TemporaryDirectory(prefix="launch-custody-") as directory:
            root = Path(directory)
            child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(5)"])
            foreign = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(5)"])
            try:
                with patch.object(processes, "identity", return_value=None), \
                        patch.object(processes, "signal_process", side_effect=AssertionError("no saved PID authority")):
                    with self.assertRaises(processes.LaunchObservationError) as failure:
                        processes.observe_launched_child(child, root / "record.json", root / "cleanup.json")
                receipt = failure.exception.receipt
                self.assertEqual(receipt, json.loads((root / "cleanup.json").read_text()))
                self.assertEqual(receipt["launch_state"], "launched-but-unobserved")
                self.assertIsNone(receipt["pending"])
                self.assertEqual(receipt["direct_child"]["pending"], 0)
                self.assertEqual(receipt["direct_child"]["returncode"], child.returncode)
                self.assertFalse((root / "record.json").exists())
                self.assertFalse(receipt["census_complete"])
                self.assertEqual(receipt["unrecorded_descendants"], "unknown")
                self.assertIsNotNone(child.poll())
                self.assertIsNone(foreign.poll())
            finally:
                for process in (child, foreign):
                    if process.poll() is None:
                        process.kill()
                    process.wait(timeout=5)

    def test_unobserved_direct_child_cleanup_failure_is_not_zero(self):
        with tempfile.TemporaryDirectory(prefix="launch-custody-failure-") as directory:
            root = Path(directory)
            child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(5)"])
            try:
                with patch.object(processes, "identity", side_effect=OSError("identity unreadable")), \
                        patch.object(child, "kill", side_effect=OSError("held child could not terminate")):
                    with self.assertRaises(processes.LaunchObservationError) as failure:
                        processes.observe_launched_child(child, root / "record.json", root / "cleanup.json")
                receipt = failure.exception.receipt
                self.assertIsNone(receipt["pending"])
                self.assertEqual(receipt["direct_child"]["pending"], 1)
                self.assertIn("could not terminate", receipt["direct_child"]["reason"])
                self.assertEqual(receipt, json.loads((root / "cleanup.json").read_text()))
                self.assertIsNone(child.poll(), "the failed unwind must remain pending")
            finally:
                if child.poll() is None:
                    child.kill()
                child.wait(timeout=5)

    def test_unobserved_wait_timeout_does_not_log_child_arguments(self):
        with tempfile.TemporaryDirectory(prefix="launch-custody-timeout-") as directory:
            root = Path(directory)
            child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(5)"])
            try:
                timeout = subprocess.TimeoutExpired(["tool", "fixture-credential-must-not-be-printed"], 2)
                with patch.object(processes, "identity", return_value=None), \
                        patch.object(child, "wait", side_effect=timeout):
                    with self.assertRaises(processes.LaunchObservationError) as failure:
                        processes.observe_launched_child(child, root / "record.json", root / "cleanup.json")
                receipt = failure.exception.receipt
                self.assertNotIn("fixture-credential-must-not-be-printed", json.dumps(receipt))
                self.assertEqual(receipt["direct_child"]["reason"], "direct child wait timed out")
                self.assertIsNone(receipt["pending"])
                self.assertIsNone(receipt["observed"])
            finally:
                if child.poll() is None:
                    child.kill()
                child.wait(timeout=5)

    def private_sleep(self, directory):
        executable = Path(directory) / "owned sleep"
        shutil.copyfile("/bin/sleep", executable)
        executable.chmod(0o700)
        if sys.platform == "darwin":
            subprocess.run(["codesign", "--force", "--sign", "-", str(executable)],
                           check=True, capture_output=True)
        return executable

    @unittest.skipUnless(sys.platform in ("darwin", "linux"), "native kernel process identity")
    def test_release_cleanup_stops_only_measured_instance(self):
        source = (HELPER.parents[1] / "release-smoke.sh").read_text()
        cleanup = source.split("stop_launched_app() {", 1)[1].split("\ncleanup() {", 1)[0]
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            owned = subprocess.Popen(["/bin/sleep", "300"])
            foreign = subprocess.Popen(["/bin/sleep", "300"])
            try:
                processes.capture(record, owned.pid, initialize=True)
                script = "stop_launched_app() {" + cleanup + '''
PROJECT_ROOT="$1"
LAUNCH_REQUESTED=1
LAUNCH_RECORDER_PID=""
LAUNCH_RECORDER_FAILED=0
LAUNCH_PROCESS_RECORD="$2"
stop_launched_app
'''
                result = subprocess.run(["bash", "-c", script, "release-cleanup",
                                         str(HELPER.parents[2]), str(record)],
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertEqual(json.loads(result.stdout)["state"], "partial")
                owned.wait(timeout=5)
                self.assertIsNone(foreign.poll())
                record.unlink()
                refused = subprocess.run(["bash", "-c", script, "release-cleanup",
                                          str(HELPER.parents[2]), str(record)],
                                         capture_output=True, text=True, timeout=10)
                self.assertNotEqual(refused.returncode, 0)
                self.assertIsNone(foreign.poll())
            finally:
                for child in (owned, foreign):
                    if child.poll() is None:
                        child.kill()
                    child.wait(timeout=5)

    @unittest.skipUnless(sys.platform in ("darwin", "linux"), "native kernel process identity")
    def test_release_retains_paths_when_unrecorded_descendants_are_unknown(self):
        source = (HELPER.parents[1] / "release-smoke.sh").read_text()
        start = source.index("cleanup_paths=()")
        cleanup = source[start:source.index("\ntrap cleanup EXIT\n", start)]
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            retained = Path(directory) / "retained"
            retained.mkdir()
            diagnostic = retained / "launch.log"
            diagnostic.write_text("disposable diagnostics")
            owned = subprocess.Popen(["/bin/sleep", "300"])
            foreign = subprocess.Popen(["/bin/sleep", "300"])
            try:
                processes.capture(record, owned.pid, initialize=True)
                script = "set -euo pipefail\n" + cleanup + '''
PROJECT_ROOT="$1"
LAUNCH_REQUESTED=1
LAUNCH_PROCESS_RECORD="$2"
cleanup_paths=("$3")
cleanup_files=("$4")
trap cleanup EXIT
exit 0
'''
                result = subprocess.run(["/bin/bash", "-c", script, "release-cleanup",
                                         str(HELPER.parents[2]), str(record), str(retained), str(diagnostic)],
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                receipt = json.loads(result.stdout)
                self.assertEqual(receipt["state"], "partial")
                self.assertEqual(receipt["observed"], 1)
                self.assertEqual(receipt["pending"], 0)
                self.assertFalse(receipt["census_complete"])
                owned.wait(timeout=5)
                self.assertIsNone(foreign.poll())
                self.assertEqual(diagnostic.read_text(), "disposable diagnostics")
                self.assertIn("complete descendant closure is unproven", result.stderr)
                self.assertIn(str(retained), result.stderr)
            finally:
                for child in (owned, foreign):
                    if child.poll() is None:
                        child.kill()
                    child.wait(timeout=5)

    @unittest.skipUnless(sys.platform in ("darwin", "linux"), "native kernel process identity")
    def test_adopt_exact_executable_preserves_foreign_instance(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = self.private_sleep(directory)
            record = Path(directory) / "record.json"
            owned = subprocess.Popen([str(executable), "300"])
            foreign = subprocess.Popen(["/bin/sleep", "300"])
            try:
                self.assertEqual(processes.adopt(record, executable), owned.pid)
                processes.stop(record)
                owned.wait(timeout=5)
                self.assertIsNone(foreign.poll())
            finally:
                for child in (owned, foreign):
                    if child.poll() is None:
                        child.kill()
                    child.wait(timeout=5)

    @unittest.skipUnless(sys.platform in ("darwin", "linux"), "native kernel process identity")
    def test_adoption_refuses_absent_and_ambiguous_instances_without_signaling(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = self.private_sleep(directory)
            record = Path(directory) / "record.json"
            with patch.object(processes.os, "kill") as kill:
                with self.assertRaisesRegex(ValueError, "0 matching"):
                    processes.adopt(record, executable)
                kill.assert_not_called()
            children = [subprocess.Popen([str(executable), "300"]) for _ in range(2)]
            try:
                with patch.object(processes.os, "kill") as kill:
                    with self.assertRaisesRegex(ValueError, "2 matching"):
                        processes.adopt(record, executable)
                    kill.assert_not_called()
                self.assertFalse(record.exists())
                self.assertTrue(all(child.poll() is None for child in children))
            finally:
                for child in children:
                    child.kill()
                    child.wait(timeout=5)

    def test_failed_census_stops_known_app_and_retains_workspace(self):
        source = (HELPER.parents[1] / "run-ui-smoke.sh").read_text()
        cleanup_source = source[:source.index("trap cleanup EXIT\n")]
        for census_failed, stopped in ((0, 0), (0, 1), (1, 0), (1, 1)):
            with self.subTest(census_failed=census_failed, stopped=stopped), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                workspace = root / "workspace"
                artifacts = root / "artifacts"
                workspace.mkdir()
                (workspace / "diagnostic.log").write_text("incomplete census")
                script = root / "cleanup.sh"
                script.write_text(cleanup_source + '''
TMP_DIR="$1"
ARTIFACT_DIR="$2"
ROOT_DIR="$5"
APP_TREE_RECORD="${TMP_DIR}/absent-record.json"
APP_TREE_CENSUS_FAILED="$4"
"$3" -c 'import os; r,w=os.pipe(); os.read(r,1)' &
APP_PID=$!
original_pid="$APP_PID"
trap 'alive=0; kill -0 "$original_pid" 2>/dev/null && alive=1; printf "%s" "$alive" > "${TMP_DIR}/app-alive"; kill -KILL "$original_pid" 2>/dev/null || true; wait "$original_pid" 2>/dev/null || true' EXIT
if [[ "$6" -eq 1 ]]; then kill -STOP "$APP_PID"; fi
cleanup
''')
                result = subprocess.run(
                    ["bash", str(script), str(workspace), str(artifacts), sys.executable,
                     str(census_failed), str(HELPER.parents[2]), str(stopped)],
                    capture_output=True, text=True, timeout=10,
                    env={**os.environ, "TMPDIR": directory})
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual((workspace / "app-alive").read_text(), "0", result.stderr)
                self.assertEqual((artifacts / "diagnostic.log").read_text(), "incomplete census")

    def test_failed_census_retains_workspace_and_failure_diagnostics(self):
        # Run the actual shell cleanup before its expensive app-build entrypoint.
        source = (HELPER.parents[1] / "run-ui-smoke.sh").read_text()
        cleanup_source = source[:source.index("trap cleanup EXIT\n")]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workspace = root / "workspace"
            artifacts = root / "artifacts"
            workspace.mkdir()
            (workspace / "diagnostic.log").write_text("measured failure")
            script = root / "cleanup.sh"
            script.write_text(cleanup_source + '\nTMP_DIR="$1"\nARTIFACT_DIR="$2"\nAPP_TREE_CENSUS_FAILED=1\ncleanup\n')
            result = subprocess.run(["bash", str(script), str(workspace), str(artifacts)],
                                    capture_output=True, text=True,
                                    env={**os.environ, "TMPDIR": directory})
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertTrue(workspace.exists())
            self.assertEqual((artifacts / "diagnostic.log").read_text(), "measured failure")

    def test_reused_pid_is_never_signaled(self):
        original = {"pid": 42, "uid": os.getuid(), "birth": [100, 1], "status": 2}
        recycled = {**original, "birth": [100, 2]}
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            processes.write_record(record, {"schema": 1, "processes": [original]})
            with patch.object(processes, "identity", return_value=recycled), patch.object(processes.os, "kill") as kill:
                verdict = processes.stop(record)
            self.assertEqual(verdict["state"], "partial")
            self.assertEqual(verdict["pending"], 0)
            self.assertFalse(verdict["census_complete"])
            kill.assert_not_called()

    def test_a_killed_root_still_tearing_down_past_the_grace_is_waited_out(self):
        # A terminal app's exit drains its tty, so SIGKILL can take seconds to land.
        root = {"pid": 42, "uid": os.getuid(), "birth": [100, 1], "status": 4}
        clock = iter(i * 0.5 for i in range(1000))
        reads = []
        def tearing_down(pid):
            reads.append(pid)
            return dict(root, exiting=True) if len(reads) < 40 else None
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            processes.write_record(record, {"schema": 1, "processes": [root]})
            with patch.object(processes, "freeze_tree", return_value=True), \
                    patch.object(processes, "identity", side_effect=tearing_down), \
                    patch.object(processes, "signal_process", return_value=True), \
                    patch.object(processes.time, "monotonic", side_effect=lambda: next(clock)), \
                    patch.object(processes.time, "sleep"):
                verdict = processes.stop(record)
            self.assertEqual(verdict["pending"], 0)
            self.assertEqual(verdict["state"], "partial")

    def test_reused_descendant_pid_does_not_block_terminal_cleanup(self):
        root = {"pid": 41, "uid": os.getuid(), "birth": [99, 1], "status": 2}
        child = {**root, "pid": 42, "birth": [100, 1]}
        replacement = {**child, "birth": [101, 1]}
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            processes.write_record(record, {"schema": 1, "processes": [root, child]})
            with patch.object(processes, "identity", side_effect=lambda pid: replacement if pid == 42 else None), \
                    patch.object(processes.os, "kill") as kill:
                verdict = processes.stop(record)
            self.assertEqual(verdict["pending"], 0)
            self.assertEqual(verdict["observed"], 2)
            self.assertEqual(verdict["state"], "partial")
            self.assertFalse(verdict["census_complete"])
            kill.assert_not_called()

    def test_identity_changes_without_a_proven_later_birth_stay_unmeasured(self):
        original = {"pid": 42, "uid": os.getuid(), "birth": [100, 1], "status": 2,
                    "boot": "11111111-1111-1111-1111-111111111111"}
        for changed in ({**original, "uid": os.getuid() + 1},
                        {**original, "birth": [99, 1]},
                        {**original, "birth": [101, 1],
                         "boot": "22222222-2222-2222-2222-222222222222"}):
            with self.subTest(changed=changed), patch.object(processes, "identity", return_value=changed):
                with self.assertRaisesRegex(ValueError, "changed kernel identity"):
                    processes.pending([original])

    def test_signal_boundary_refuses_other_owner_and_group_ids(self):
        measured = {"pid": 42, "uid": os.getuid(), "birth": [100, 1], "status": 2}
        for invalid in ({**measured, "uid": os.getuid() + 1}, {**measured, "pid": -42}):
            with self.subTest(identity=invalid), patch.object(processes.os, "kill") as kill:
                with self.assertRaisesRegex(ValueError, "identity or owner"):
                    processes.signal_process(invalid, signal.SIGKILL)
                kill.assert_not_called()

    @unittest.skipUnless(sys.platform in ("darwin", "linux"), "native kernel process identity")
    def test_actual_recycled_root_refuses_success_without_signaling(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            child = subprocess.Popen(["/bin/sleep", "300"])
            try:
                measured = processes.identity(child.pid)
                measured["birth"][0] += 1
                processes.write_record(record, {"schema": 1, "processes": [measured]})
                result = subprocess.run([sys.executable, str(HELPER), "stop", str(record)],
                                        capture_output=True, text=True, timeout=10)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn("changed kernel identity", result.stderr)
                self.assertNotIn('"pending": 0', result.stdout)
                self.assertIsNone(child.poll())
                refusal = json.loads(result.stderr.split("Process cleanup unproven: ", 1)[1])
                self.assertEqual(refusal["expected_identity"], measured)
                observed = processes.identity(child.pid)
                for key in ("pid", "uid", "birth"):
                    self.assertEqual(refusal["observed_identity"][key], observed[key])
            finally:
                if child.poll() is None:
                    child.kill()
                child.wait(timeout=5)

    @unittest.skipUnless(sys.platform in ("darwin", "linux"), "native kernel process identity")
    def test_root_exit_before_child_capture_refuses_cleanup_success(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            root = subprocess.Popen(
                [sys.executable, "-c", "import subprocess,sys; sys.stdin.read(1); p=subprocess.Popen(['/bin/sleep','300']); print(p.pid,flush=True)"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            child = None
            try:
                processes.capture(record, root.pid, initialize=True)
                root.stdin.write("x")
                root.stdin.close()
                child = processes.identity(int(root.stdout.readline()))
                self.assertIsNotNone(child, "the unrecorded child must actually be reached")
                root.wait(timeout=5)
                result = subprocess.run([sys.executable, str(HELPER), "stop", str(record)],
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 2, "incomplete teardown must not return success: " + result.stdout)
                verdict = json.loads(result.stdout)
                self.assertEqual(verdict["state"], "partial")
                self.assertFalse(verdict["census_complete"])
                self.assertFalse(verdict["observed_tree_stable"])
                self.assertEqual(verdict["scope"], "recorded-identities")
                self.assertEqual(verdict["unrecorded_descendants"], "unknown")
                self.assertTrue(processes.same_process(child, processes.identity(child["pid"])))
            finally:
                if child is not None:
                    processes.signal_process(child, signal.SIGKILL)
                if root.poll() is None:
                    root.kill()
                root.wait(timeout=5)
                root.stdout.close()

    @unittest.skipUnless(sys.platform in ("darwin", "linux"), "native kernel process identity")
    def test_frozen_root_cannot_fork_after_final_census(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            child_file = Path(directory) / "child-pid"
            root = subprocess.Popen(
                [sys.executable, "-c", "import subprocess,sys; from pathlib import Path; sys.stdin.read(1); p=subprocess.Popen(['/bin/sleep','300']); Path(sys.argv[1]).write_text(str(p.pid))", str(child_file)],
                stdin=subprocess.PIPE, text=True)
            try:
                processes.capture(record, root.pid, initialize=True)
                capture = processes.capture
                observed = []

                def fork_after_census(*args, **kwargs):
                    reached = capture(*args, **kwargs)
                    if not observed:
                        measured = processes.identity(root.pid)
                        observed.append(measured)
                        root.stdin.write("x")
                        root.stdin.flush()
                        if measured["status"] != 4:
                            root.wait(timeout=5)
                    return reached

                with patch.object(processes, "capture", side_effect=fork_after_census):
                    processes.stop(record)
                root.wait(timeout=5)
                self.assertTrue(observed, "the real final census must be reached")
                self.assertEqual(observed[0]["status"], 4, "the actual kernel root must be suspended")
                self.assertFalse(child_file.exists(), "a fork queued after census must never run")
            finally:
                if child_file.exists():
                    child = processes.identity(int(child_file.read_text()))
                    if child is not None:
                        processes.signal_process(child, signal.SIGKILL)
                if root.poll() is None:
                    root.kill()
                root.wait(timeout=5)
                root.stdin.close()

    @unittest.skipUnless(sys.platform in ("darwin", "linux"), "native kernel process identity")
    def test_failed_frozen_census_stops_known_tree_and_preserves_foreign(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            root = subprocess.Popen(
                [sys.executable, "-c", "import subprocess,sys; p=subprocess.Popen(['/bin/sleep','300']); print(p.pid,flush=True); sys.stdin.read()"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            child = processes.identity(int(root.stdout.readline()))
            foreign = subprocess.Popen(["/bin/sleep", "300"])
            try:
                processes.capture(record, root.pid, initialize=True)
                known = processes.read_record(record)["processes"]
                self.assertIn(child["pid"], [item["pid"] for item in known])
                with patch.object(processes, "capture", side_effect=ValueError("census vanished")):
                    with self.assertRaisesRegex(ValueError, "census vanished"):
                        processes.stop(record)
                root.wait(timeout=5)
                self.assertEqual(processes.pending(known), [])
                self.assertIsNone(foreign.poll())
            finally:
                processes.signal_process(child, signal.SIGKILL)
                for process in (root, foreign):
                    if process.poll() is None:
                        process.kill()
                    process.wait(timeout=5)
                root.stdin.close()
                root.stdout.close()

    @unittest.skipUnless(sys.platform in ("darwin", "linux"), "native kernel process identity")
    def test_live_root_with_unrecorded_orphan_cannot_prove_descendant_closure(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            intermediate = "import subprocess; p=subprocess.Popen(['/bin/sleep','300'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); print(p.pid,flush=True)"
            root = subprocess.Popen(
                [sys.executable, "-c", "import subprocess,sys; sys.stdin.read(1); p=subprocess.run([sys.executable,'-c',sys.argv[1]],capture_output=True,text=True,check=True); print(p.stdout.strip(),flush=True); sys.stdin.read()", intermediate],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            grandchild = None
            try:
                processes.capture(record, root.pid, initialize=True)
                root.stdin.write("x")
                root.stdin.flush()
                grandchild = processes.identity(int(root.stdout.readline()))
                self.assertIsNotNone(grandchild, "the orphan must actually be reached")
                self.assertIsNone(root.poll(), "the root must still be alive")
                self.assertNotEqual(grandchild["ppid"], root.pid)
                result = subprocess.run([sys.executable, str(HELPER), "stop", str(record)],
                                        capture_output=True, text=True, timeout=10)
                verdict = json.loads(result.stdout)
                self.assertEqual(result.returncode, 2, result.stdout)
                self.assertEqual(verdict["state"], "partial")
                self.assertFalse(verdict["census_complete"], "snapshots cannot prove persistent descendant closure")
                self.assertTrue(processes.same_process(grandchild, processes.identity(grandchild["pid"])))
            finally:
                if grandchild is not None:
                    processes.signal_process(grandchild, signal.SIGKILL)
                if root.poll() is None:
                    root.kill()
                root.wait(timeout=5)
                root.stdin.close()
                root.stdout.close()

    def test_recycled_launch_pid_is_not_recorded_during_adoption(self):
        original = {"pid": 42, "uid": os.getuid(), "birth": [100, 1], "status": 2}
        recycled = {**original, "birth": [100, 2]}
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            with patch.object(processes, "identity", return_value=recycled):
                with self.assertRaisesRegex(ValueError, "changed before census"):
                    processes.capture(record, 42, initialize=True, expected_root=original)
            self.assertFalse(record.exists())

    def test_absent_empty_and_unreadable_census_refuse(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            with self.assertRaises(FileNotFoundError):
                processes.stop(record)
            record.write_text(json.dumps({"schema": 1, "processes": []}))
            with self.assertRaisesRegex(ValueError, "measured root"):
                processes.stop(record)
            root = {"pid": 42, "uid": os.getuid(), "birth": [100, 1]}
            processes.write_record(record, {"schema": 1, "processes": [root]})
            with patch.object(processes, "identity", side_effect=PermissionError("unreadable")):
                with self.assertRaises(PermissionError):
                    processes.stop(record)

    @unittest.skipUnless(sys.platform in ("darwin", "linux"), "native kernel process identity")
    def test_actual_reparented_child_is_observed_and_stopped(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            root = subprocess.Popen([sys.executable, "-c", "import subprocess,sys; p=subprocess.Popen([sys.executable,'-c','import sys;sys.stdin.read()']);print(p.pid,flush=True);sys.stdin.read()"],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            child_pid = int(root.stdout.readline())
            try:
                processes.capture(record, root.pid, initialize=True)
                identities = processes.read_record(record)["processes"]
                self.assertIn(child_pid, [item["pid"] for item in identities])
                root.terminate()
                root.wait(timeout=5)
                processes.stop(record)
                self.assertEqual(processes.pending(identities), [])
            finally:
                if root.poll() is None:
                    root.kill()
                    root.wait(timeout=5)
                root.stdin.close()
                root.stdout.close()

    def test_surviving_process_is_reported_as_failure(self):
        root = {"pid": 42, "uid": os.getuid(), "birth": [100, 1], "status": 2}
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "record.json"
            processes.write_record(record, {"schema": 1, "processes": [root]})
            with patch.object(processes, "freeze_tree", return_value=True), patch.object(processes, "identity", return_value=root), patch.object(processes.os, "kill") as kill, patch.object(processes.time, "monotonic", side_effect=range(0, 100, 10)):
                with self.assertRaisesRegex(RuntimeError, "did not exit"):
                    processes.stop(record)
            self.assertEqual(kill.call_count, 1)


if __name__ == "__main__":
    unittest.main()
