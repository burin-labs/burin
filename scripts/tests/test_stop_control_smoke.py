"""Exercise the public Stop instrument with real disposable process trees."""
import os
import json
import hashlib
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import time
import unittest


SMOKE = Path(__file__).resolve().parents[1] / "stop-control-smoke.sh"
AGENT = r'''#!/usr/bin/env python3
import importlib.util, json, os, signal, subprocess, sys, time, uuid
from pathlib import Path
if Path.cwd().resolve() != Path(os.environ['BURIN_HOME']).parent.resolve():
    raise SystemExit('the agent inherited the operator launch directory')
spec = importlib.util.spec_from_file_location('owner', os.environ['STOP_TEST_IDENTITY_OWNER'])
owner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(owner)
mode = os.environ['STOP_TEST_MODE']
authority = Path.cwd() / '.burin' / 'run-authority'
if mode != 'unrelated':
    authority.mkdir(parents=True)
    (authority / 'fixture.ndjson').write_text('{"fixture":"startup-before-tool"}\n')
    if mode in ('late_terminal', 'late_missing_receipt'):
        with (authority / 'fixture.ndjson').open('a') as receipt:
            receipt.write(json.dumps({'stage': 'terminal', 'observed_at_ms': time.time_ns() // 1_000_000 - 1000}) + '\n')
    if mode == 'authority_escape':
        (authority / 'fixture.ndjson').unlink()
        (authority / 'fixture.ndjson').symlink_to(os.environ['STOP_TEST_AUTHORITY_TARGET'])
if mode == 'unrelated':
    observation = Path(os.environ['STOP_TEST_PIDS'] + '.census-ready')
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        if observation.exists():
            reached = json.loads(observation.read_text())
            if reached == {'root': os.getpid(), 'phase': 'child_probe'}:
                raise SystemExit(1)
        time.sleep(0.01)
    raise RuntimeError('the public adapter never reached the unrelated-child probe')
child = subprocess.Popen(
    ['sleep', '300'] if mode == 'direct' else [sys.executable, os.environ['STOP_TEST_WRAPPER']],
    start_new_session=True,
)
with open(os.environ['STOP_TEST_PIDS'], 'w') as receipt:
    receipt.write(f'{os.getpid()} {child.pid}\n')
from pathlib import Path
owner.write_record(Path(os.environ['STOP_TEST_PIDS'] + '.agent.json'),
                   {'schema': 1, 'processes': [owner.identity(os.getpid()), owner.identity(child.pid)]})
def stopped(signum, frame):
    try:
        os.killpg(child.pid, signal.SIGTERM)
    except ProcessLookupError:
        if mode not in ('intermediate_exit', 'root_exits'):
            raise
    child.wait(timeout=3)
    if mode not in ('missing_receipt', 'late_missing_receipt'):
        runs = Path.cwd() / '.harn-runs'
        runs.mkdir()
        run_record = runs / 'fixture.json'
        if mode == 'run_record_escape':
            run_record.symlink_to(os.environ['STOP_TEST_AUTHORITY_TARGET'])
        else:
            run_record.write_text('{"fixture":"run-record"}\n')
        terminal = None if mode in ('missing_typed_terminal', 'run_record_escape') else (
            {'kind': 'provider_error', 'owner': 'provider'} if mode == 'mislabeled_provider' else
            {'kind': 'user_cancelled', 'owner': 'user'})
        print(json.dumps({'completed': False, 'incomplete_reason': (
                          'terminal_user_cancelled' if mode == 'canonical_reason' else 'interrupted_sigint'),
                          'session_id': str(uuid.uuid4()),
                          'harn_run_record_path': str(run_record),
                          'terminal': terminal}), flush=True)
    raise SystemExit(0 if mode == 'successful_exit' else 1)
if mode in ('ignores_stop', 'ignores_all'):
    def finish_child(signum, frame):
        os.killpg(child.pid, signal.SIGTERM)
        child.wait(timeout=3)
    # A timer could end the tool before a loaded smoke observed it; tie it to the Stop instead.
    signal.signal(signal.SIGINT, finish_child if mode == 'ignores_stop' else signal.SIG_IGN)
else:
    signal.signal(signal.SIGINT, stopped)
if mode == 'root_exits':
    child.wait()
    raise SystemExit(1)
while True: time.sleep(0.05)
'''
WRAPPER = r'''import importlib.util, os, signal, subprocess, time
from pathlib import Path
spec = importlib.util.spec_from_file_location('owner', os.environ['STOP_TEST_IDENTITY_OWNER'])
owner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(owner)
if os.environ['STOP_TEST_MODE'] == 'ignores_all':
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
orphan = os.environ['STOP_TEST_MODE'] in ('intermediate_exit', 'root_exits')
child = subprocess.Popen(['sleep', '300'], start_new_session=orphan)
with open(os.environ['STOP_TEST_PIDS'], 'a') as receipt:
    receipt.write(f'{child.pid}\n')
owner.write_record(Path(os.environ['STOP_TEST_PIDS'] + '.tool.json'),
                   {'schema': 1, 'processes': [owner.identity(child.pid)]})
if orphan:
    # The adapter acknowledges its recorded identity before the wrapper exits.
    with open(os.environ['STOP_TEST_CENSUS_ACK'], 'rb', buffering=0) as ack:
        if ack.read(1) != b'1':
            raise RuntimeError('the orphan census acknowledgement was not received')
    census = Path(os.environ['BURIN_HOME']).parent / 'processes.json'
    if not any(p['pid'] == child.pid for p in owner.read_record(census)['processes']):
        raise RuntimeError('the acknowledgement did not name the orphan')
    raise SystemExit(0)
def stopped(signum, frame):
    child.terminate()
    child.wait(timeout=3)
    raise SystemExit(1)
if os.environ['STOP_TEST_MODE'] != 'ignores_all':
    signal.signal(signal.SIGTERM, stopped)
while True: time.sleep(0.05)
'''


class StopInstrumentTests(unittest.TestCase):
    def test_unreadable_kernel_identity_never_launches_an_agent(self):
        with tempfile.TemporaryDirectory(prefix="stop-kernel-refusal-") as temporary:
            work = Path(temporary)
            owner_path = os.environ.get("BURIN_SMOKE_PROCESS_HELPER",
                str(SMOKE.parent / "lib" / "ui-smoke-processes.py"))
            helper = work / "unreadable.py"
            helper.write_text("import importlib.util\n"
                f"spec = importlib.util.spec_from_file_location('owner', {owner_path!r})\n"
                "owner = importlib.util.module_from_spec(spec)\nspec.loader.exec_module(owner)\n"
                "globals().update({k: v for k, v in vars(owner).items() if not k.startswith('_')})\n"
                "def identity(pid):\n    raise OSError('kernel identity unreadable')\n")
            marker = work / "launched"
            binary = work / "agent"
            binary.write_text(f"#!/bin/sh\ntouch '{marker}'\n")
            binary.chmod(0o700)
            result = subprocess.run([str(SMOKE), "--binary", str(binary)],
                env={**os.environ, "BURIN_SMOKE_PROCESS_HELPER": str(helper)},
                capture_output=True, text=True, timeout=3)
            self.assertEqual(result.returncode, 1)
            self.assertIn("kernel identity unreadable", result.stderr)
            self.assertFalse(marker.exists())

    def test_unrecorded_launch_never_signals_an_unverified_pid(self):
        with tempfile.TemporaryDirectory(prefix="stop-unrecorded-launch-") as temporary:
            work = Path(temporary)
            owner_path = os.environ.get("BURIN_SMOKE_PROCESS_HELPER",
                str(SMOKE.parent / "lib" / "ui-smoke-processes.py"))
            pid_file = work / "agent.pid"
            helper = work / "launch-unreadable.py"
            # A shell can reap a background child before an explicit wait.
            # Force that reached state before refusing the first identity read.
            helper.write_text("import importlib.util, os, time\nfrom pathlib import Path\n"
                f"spec = importlib.util.spec_from_file_location('owner', {owner_path!r})\n"
                "owner = importlib.util.module_from_spec(spec)\nspec.loader.exec_module(owner)\n"
                "globals().update({k: v for k, v in vars(owner).items() if not k.startswith('_')})\n"
                "def identity(pid):\n"
                "    if pid == os.getpid():\n        return owner.identity(pid)\n"
                "    deadline = time.monotonic() + 3\n"
                f"    while not Path({str(pid_file)!r}).exists() and time.monotonic() < deadline:\n"
                "        time.sleep(0.01)\n"
                "    while owner.identity(pid) is not None and time.monotonic() < deadline:\n"
                "        time.sleep(0.01)\n"
                "    if owner.identity(pid) is not None:\n        raise RuntimeError('control child never exited')\n"
                "    raise OSError('launched identity unreadable')\n")
            binary = work / "agent"
            binary.write_text(f"#!/bin/sh\necho $$ > '{pid_file}'\nexec sleep 0.05\n")
            binary.chmod(0o700)
            signals = work / "unverified-signals"
            shell_env = work / "shell-env"
            shell_env.write_text(f"kill() {{ printf '%s\\n' \"$*\" >> '{signals}'; return 0; }}\n")
            result = subprocess.run([str(SMOKE), "--binary", str(binary)],
                env={**os.environ, "BURIN_SMOKE_PROCESS_HELPER": str(helper),
                     "BASH_ENV": str(shell_env)},
                capture_output=True, text=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("launched identity unreadable", result.stderr)
            self.assertIn("UNRECORDED LAUNCH", result.stderr)
            self.assertTrue(pid_file.exists(), "the control never reached a running agent")
            self.assertFalse(signals.exists(), "cleanup signalled a PID without kernel identity")
            self.assertIn("FIXTURE TEARDOWN: PARTIAL", result.stderr)
            with self.assertRaises(ProcessLookupError, msg="the control child never exited"):
                os.kill(int(pid_file.read_text()), 0)

    def test_existing_evidence_is_refused_before_launch(self):
        with tempfile.TemporaryDirectory(prefix="stop-evidence-custody-") as temporary:
            work = Path(temporary)
            evidence = work / "evidence"
            evidence.mkdir()
            receipt = evidence / "artifact.json"
            receipt.write_text('{"prior": "qualified"}\n')
            marker = work / "launched"
            binary = work / "agent"
            binary.write_text(f"#!/bin/sh\ntouch '{marker}'\n")
            binary.chmod(0o700)
            result = subprocess.run([str(SMOKE), "--binary", str(binary), "--evidence", str(evidence)],
                                    capture_output=True, text=True, timeout=3)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(marker.exists())
            self.assertEqual(receipt.read_text(), '{"prior": "qualified"}\n')

    def test_unavailable_process_census_refuses_before_launch(self):
        with tempfile.TemporaryDirectory(prefix="stop-census-refusal-") as temporary:
            work = Path(temporary)
            ps = work / "ps"
            ps.write_text("#!/bin/sh\nexit 1\n")
            ps.chmod(0o700)
            marker = work / "agent-started"
            agent = work / "agent"
            agent.write_text(f"#!/bin/sh\ntouch '{marker}'\n")
            agent.chmod(0o700)
            result = subprocess.run([str(SMOKE), "--binary", str(agent)],
                                    env={**os.environ, "PATH": str(work) + os.pathsep + os.environ["PATH"]},
                                    capture_output=True, text=True, timeout=3)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(marker.exists(), "a refused census must not start any agent")
            self.assertIn("REFUSED: process census unavailable", result.stderr)

    def run_control(self, mode, ci_gate=False, relative_binary=False):
        with tempfile.TemporaryDirectory(prefix="stop-instrument-control-") as temporary:
            work = Path(temporary)
            agent = work / "agent"
            agent.write_text(AGENT)
            agent.chmod(0o700)
            wrapper = work / "wrapper.py"
            wrapper.write_text(WRAPPER)
            authority_target = work / "outside-authority.ndjson"
            authority_target.write_text('{"private":"do-not-retain"}\n')
            owner_path = Path(os.environ.get("BURIN_SMOKE_PROCESS_HELPER",
                str(SMOKE.parent / "lib" / "ui-smoke-processes.py")))
            spec = importlib.util.spec_from_file_location("owner", owner_path)
            owner = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(owner)
            helper = owner_path
            helper_prelude = ("import importlib.util\n"
                f"spec = importlib.util.spec_from_file_location('owner', {str(owner_path)!r})\n"
                "owner = importlib.util.module_from_spec(spec)\nspec.loader.exec_module(owner)\n"
                "globals().update({k: v for k, v in vars(owner).items() if not k.startswith('_')})\n")
            if mode in ("intermediate_exit", "root_exits"):
                ack = work / "census-ack"
                os.mkfifo(ack)
                helper = work / "census-ack.py"
                helper.write_text(helper_prelude + "import errno, os\nfrom pathlib import Path\n"
                    "def capture(path, root_pid, *args, **kwargs):\n"
                    "    reached = owner.capture(path, root_pid, *args, **kwargs)\n"
                    "    tool = Path(os.environ['STOP_TEST_PIDS'] + '.tool.json')\n"
                    "    if reached and tool.exists():\n"
                    "        expected = owner.read_record(tool)['processes'][0]\n"
                    "        if any(owner.same_process(expected, item) for item in owner.read_record(path)['processes']):\n"
                    "            try:\n"
                    "                fd = os.open(os.environ['STOP_TEST_CENSUS_ACK'], os.O_WRONLY | os.O_NONBLOCK)\n"
                    "            except OSError as error:\n"
                    "                if error.errno != errno.ENXIO: raise\n"
                    "            else:\n"
                    "                try: os.write(fd, b'1')\n"
                    "                finally: os.close(fd)\n"
                    "    return reached\n")
            if mode == "unrelated":
                helper = work / "unrelated.py"
                helper.write_text(helper_prelude + "import os, sys\nfrom pathlib import Path\n"
                    "def capture(path, root_pid, *args, **kwargs):\n"
                    "    reached = owner.capture(path, root_pid, *args, **kwargs)\n"
                    "    if reached and sys.argv[4] == 'child':\n"
                    "        marker = Path(os.environ['STOP_TEST_PIDS'] + '.census-ready')\n"
                    "        owner.write_record(marker, {'root': root_pid, 'phase': 'child_probe'})\n"
                    "    return reached\n")
            if mode == "recycled":
                helper = work / "recycled.py"
                helper.write_text(helper_prelude + "import signal\n"
                    "def signal_process(expected, signum):\n"
                    "    if signum == signal.SIGINT:\n"
                    "        expected = {**expected, 'birth': [expected['birth'][0] + 1, expected['birth'][1]]}\n"
                    "    return owner.signal_process(expected, signum)\n")
            if mode in ("unknown-pending", "known-cleanup-failure"):
                helper = work / "unknown.py"
                helper.write_text(helper_prelude +
                    "def stop(record):\n    import contextlib, io, json\n"
                    "    with contextlib.redirect_stdout(io.StringIO()):\n        verdict = owner.stop(record)\n"
                    + ("    verdict['pending'] = None\n    print(json.dumps(verdict))\n    return verdict\n"
                       if mode == "unknown-pending" else
                       # An injected receipt proves projection, not a live leak.
                       "    verdict.update(state='failed', pending=1, pending_pids=[123])\n"
                       "    print(json.dumps(verdict))\n    raise RuntimeError('recorded teardown failure')\n"))
            # This real matching process is a sibling of the tested agent.
            decoy = subprocess.Popen(["sleep", "300"])
            try:
                result = subprocess.run(
                    [str(SMOKE), "--binary", "agent" if relative_binary else str(agent),
                     *(["--ci-product-gate", "--evidence", str(work / "evidence"),
                        "--source-revision", "fixture-source"] if ci_gate else [])],
                    cwd=work,
                    env={**os.environ, "STOP_TEST_MODE": mode,
                         "BURIN_SMOKE_PROCESS_HELPER": str(helper),
                         "STOP_TEST_IDENTITY_OWNER": str(owner_path),
                         "STOP_TEST_PIDS": str(work / "pids"),
                         "STOP_TEST_CENSUS_ACK": str(work / "census-ack"),
                         "STOP_TEST_AUTHORITY_TARGET": str(authority_target),
                         "STOP_TEST_WRAPPER": str(wrapper)},
                    # Above the smoke's own bounded waits (60s child start, 15s stop, 5s reap),
                    # so only an unbounded wait trips it, not a loaded runner.
                    capture_output=True, text=True, timeout=120,
                )
                self.assertIsNone(decoy.poll(), "the instrument must leave other runs alone")
                if mode == "unrelated":
                    observation = json.loads(Path(str(work / "pids") + ".census-ready").read_text())
                    recorded = owner.read_record(work / "evidence" / "processes.json")
                    self.assertEqual(observation,
                                     {"root": recorded["processes"][0]["pid"], "phase": "child_probe"})
                if ci_gate:
                    artifact = json.loads((work / "evidence" / "artifact.json").read_text())
                    self.assertEqual(artifact["source_revision"], "fixture-source")
                    self.assertEqual(artifact["binary"]["path"], str(agent.resolve()))
                    self.assertEqual(artifact["binary"]["sha256"], hashlib.sha256(agent.read_bytes()).hexdigest())
                    self.assertEqual(len(artifact["process_helper"]["sha256"]), 64)
                    retained = work / "evidence" / "run-authority" / "fixture.ndjson"
                    if mode == "authority_escape":
                        self.assertFalse(retained.exists())
                        self.assertFalse(retained.is_symlink())
                    else:
                        startup = json.loads((work / "evidence" / "startup-evidence.json").read_text())
                        if mode == "unrelated":
                            self.assertEqual(startup, {"state": "unmeasured", "authority_files": []})
                        else:
                            self.assertEqual(json.loads(retained.read_text().splitlines()[0]),
                                             {"fixture": "startup-before-tool"})
                            self.assertEqual(startup, {"state": "captured", "authority_files": ["fixture.ndjson"]})
                    signal_path = work / "evidence" / "signal.json"
                    if signal_path.exists():
                        signal_receipt = json.loads(signal_path.read_text())
                        self.assertLessEqual(signal_receipt["started_ns"], signal_receipt["finished_ns"])
                    if mode in ("late_terminal", "missing_typed_terminal"):
                        record_receipt = json.loads((work / "evidence" / "run-record-evidence.json").read_text())
                        self.assertEqual(record_receipt, {"state": "captured"})
                        self.assertEqual(json.loads((work / "evidence" / "harn-run-record.json").read_text()),
                                         {"fixture": "run-record"})
                    if mode == "run_record_escape":
                        record_receipt = json.loads((work / "evidence" / "run-record-evidence.json").read_text())
                        self.assertEqual(record_receipt, {"state": "unmeasured"})
                        self.assertFalse((work / "evidence" / "harn-run-record.json").exists())
                if mode in ("ignores_all", "intermediate_exit", "root_exits"):
                    for record in work.glob("pids.*.json"):
                        recorded = owner.read_record(record)["processes"]
                        remaining = owner.pending(recorded)
                        current = [owner.identity(item["pid"]) for item in remaining]
                        self.assertEqual(remaining, [],
                                         "owned identities survived failed Stop cleanup\n"
                                         f"current identities: {current}\n"
                                         f"instrument stdout:\n{result.stdout}\ninstrument stderr:\n{result.stderr}")
                print(f"{mode}: exit={result.returncode}\n{result.stdout}{result.stderr}")
                return result
            finally:
                import signal
                for record in work.glob("pids.*.json"):
                    for identity in owner.read_record(record)["processes"]:
                        owner.signal_process(identity, signal.SIGKILL)
                decoy.terminate()
                decoy.wait()

    def test_direct_child_reached_and_stopped(self):
        result = self.run_control("direct")
        self.assertEqual(result.returncode, 2)
        self.assertIn("agent wait exit: 1", result.stdout)
        self.assertIn("STOP PRODUCT ASSERTIONS: PASS", result.stdout)
        self.assertIn("FIXTURE TEARDOWN: PARTIAL", result.stderr)

    def test_ci_product_gate_preserves_partial_teardown(self):
        result = self.run_control("direct", ci_gate=True, relative_binary=True)
        self.assertEqual(result.returncode, 0)
        self.assertIn("FIXTURE TEARDOWN: PARTIAL", result.stderr)

    def test_ci_product_gate_rejects_unknown_pending(self):
        result = self.run_control("unknown-pending", ci_gate=True)
        self.assertEqual(result.returncode, 2)

    def test_known_teardown_failure_cannot_use_the_partial_exit(self):
        result = self.run_control("known-cleanup-failure", ci_gate=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn('"state": "failed"', result.stdout)
        self.assertIn('"pending": 1', result.stdout)

    def test_ci_product_gate_cannot_erase_an_orphan_failure(self):
        result = self.run_control("intermediate_exit", ci_gate=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("survived the stop", result.stdout)

    def test_grandchild_reached_and_stopped(self):
        result = self.run_control("grandchild")
        self.assertEqual(result.returncode, 2)
        self.assertIn("agent wait exit: 1", result.stdout)

    def test_unrelated_child_cannot_establish_request_reached(self):
        result = self.run_control("unrelated", ci_gate=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("never started its long child", result.stderr)

    def test_authority_symlink_cannot_publish_an_outside_file(self):
        result = self.run_control("authority_escape", ci_gate=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("STARTUP EVIDENCE: UNPROVEN", result.stderr)

    def test_successful_exit_cannot_be_a_stop_pass(self):
        result = self.run_control("successful_exit")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("agent wait exit: 0", result.stdout)

    def test_missing_terminal_result_is_not_a_pass(self):
        result = self.run_control("missing_receipt")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no parseable result", result.stdout)

    def test_missing_typed_terminal_cannot_pass_from_legacy_reason_text(self):
        result = self.run_control("missing_typed_terminal", ci_gate=True)
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("STOP PRODUCT ASSERTIONS: PASS", result.stdout)

    def test_late_signal_is_not_reported_as_a_product_stop_failure(self):
        result = self.run_control("late_terminal", ci_gate=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("signal after terminal", result.stdout)
        self.assertIn("STOP PRODUCT ASSERTIONS: UNMEASURED", result.stdout)
        self.assertNotIn("STOP PRODUCT ASSERTIONS: FAIL", result.stdout)
        self.assertNotIn("STOP PRODUCT ASSERTIONS: PASS", result.stdout)

    def test_run_record_symlink_cannot_publish_an_outside_file(self):
        result = self.run_control("run_record_escape", ci_gate=True)
        self.assertEqual(result.returncode, 1)

    def test_late_signal_is_classified_even_without_a_result(self):
        result = self.run_control("late_missing_receipt", ci_gate=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("STOP PRODUCT ASSERTIONS: UNMEASURED", result.stdout)

    def test_provider_terminal_cannot_pass_as_a_user_stop(self):
        result = self.run_control("mislabeled_provider", ci_gate=True)
        self.assertEqual(result.returncode, 1)
        self.assertNotIn("STOP PRODUCT ASSERTIONS: PASS", result.stdout)

    def test_canonical_stop_terminal_does_not_depend_on_legacy_reason_spelling(self):
        result = self.run_control("canonical_reason", ci_gate=True)
        self.assertEqual(result.returncode, 0)
        self.assertIn("STOP PRODUCT ASSERTIONS: PASS", result.stdout)

    def test_stop_deadline_cannot_enter_an_unbounded_wait(self):
        result = self.run_control("ignores_stop")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("still running after SIGINT", result.stdout)
        self.assertIn("agent wait exit: 137", result.stdout)

    def test_missed_stop_reaps_detached_wrapper_and_tool_without_passing(self):
        result = self.run_control("ignores_all")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("still running after SIGINT", result.stdout)
        self.assertNotIn("STOP PRODUCT ASSERTIONS: PASS", result.stdout)

    def test_recycled_kernel_identity_cannot_receive_the_product_stop(self):
        result = self.run_control("recycled")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("identity disappeared before signal", result.stderr)
        self.assertNotIn("STOP PRODUCT ASSERTIONS: PASS", result.stdout)

    def test_live_root_with_exited_intermediate_cannot_hide_an_orphan(self):
        result = self.run_control("intermediate_exit")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("survived the stop", result.stdout)
        self.assertNotIn("STOP PRODUCT ASSERTIONS: PASS", result.stdout)

    def test_exited_root_with_orphan_is_not_unobserved_zero(self):
        result = self.run_control("root_exits")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("STOP PRODUCT ASSERTIONS: PASS", result.stdout)
        self.assertIn('"unrecorded_descendants": "unknown"', result.stdout)


if __name__ == "__main__":
    unittest.main()
