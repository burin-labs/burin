#!/usr/bin/env python3
"""Synthetic command delegates only: never query the machine's process table."""
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "cleanup_liveness_evidence", Path(__file__).parent / "lib/cleanup-liveness-evidence.py")
evidence = importlib.util.module_from_spec(spec)
spec.loader.exec_module(evidence)
CANARY = "SYNTHETIC_PRIVATE_CANARY"


class CleanupLivenessEvidence(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "fake-bin"
        self.bin.mkdir()
        self.trace = self.root / "trace"
        for name in ("ps", "awk", "python3", "sudo"):
            tool = self.bin / name
            tool.write_text(f"#!{sys.executable}\n" +
                            "import os,sys\n"
                            "sys.stdout.write(os.environ.get('FIXTURE_OUTPUT',''))\n"
                            "sys.stderr.write(os.environ.get('FIXTURE_ERROR',''))\n"
                            "sys.exit(int(os.environ.get('FIXTURE_STATUS','0')))\n")
            tool.chmod(0o700)
        with patch.dict(os.environ, {"PATH": str(self.bin)}):
            evidence.install(self.trace)

    def run_tool(self, name, output="", status=0, selected=True):
        arguments = {
            "ps": ["-axo", "pid=,ppid=,command="],
            "awk": ["synthetic argv matcher"],
            "python3": ["/synthetic/cargo-target-liveness.py", CANARY],
            "sudo": ["-n", "python3", "-I", "/synthetic/cargo-target-liveness.py", CANARY],
        }
        env = {"PATH": str(self.bin), "FIXTURE_OUTPUT": output,
               "FIXTURE_ERROR": CANARY, "FIXTURE_STATUS": str(status)}
        if selected:
            env["FLEET_LIVENESS_TREE"] = CANARY
        result = subprocess.run([str(self.trace / "bin" / name), *arguments[name]],
                                env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, status)
        self.assertEqual(result.stdout, output)
        self.assertEqual(result.stderr, CANARY)
        report = evidence.report(self.trace)
        self.assertNotIn(CANARY, json.dumps(report))
        return report

    def test_process_and_argv_substages_distinguish_failed_empty_and_no_match(self):
        for name, output, status, stage, verdict in [
            ("ps", CANARY, 1, "process_list", "failed"),
            ("ps", "\n\n", 0, "process_list", "empty"),
            ("ps", CANARY, 0, "process_list", "nonempty"),
            ("awk", "", 2, "argv_match", "unknown"),
            ("awk", "", 1, "argv_match", "no_match"),
            ("awk", "", 0, "argv_match", "match"),
        ]:
            with self.subTest(stage=stage, verdict=verdict):
                row = self.run_tool(name, output, status)["events"][-1]
                self.assertEqual((row["stage"], row["result"]), (stage, verdict))

    def test_readers_require_success_and_the_exact_closed_stdout_protocol(self):
        for name in ("python3", "sudo"):
            for output, status, verdict in [
                ("idle\n", 0, "idle"), ("busy\n", 0, "busy"), ("unknown\n", 0, "unknown"),
                ("idle\n", 1, "failed"), (" idle \n", 0, "invalid"),
                ("idle" + "\n" * 100, 0, "invalid"), (CANARY, 0, "invalid"),
            ]:
                with self.subTest(name=name, status=status, verdict=verdict):
                    row = self.run_tool(name, output, status)["events"][-1]
                    self.assertEqual(row["stage"], "handle_reader" if name == "python3" else "privileged_reader")
                    self.assertEqual(row["result"], verdict)

    def test_unselected_commands_are_not_observed_and_missing_sudo_is_not_enabled(self):
        self.assertEqual(self.run_tool("awk", CANARY, 1, selected=False)["state"], "unavailable")
        (self.bin / "sudo").unlink()
        with patch.dict(os.environ, {"PATH": str(self.bin)}):
            evidence.install(self.root / "without-sudo")
        self.assertFalse((self.root / "without-sudo/bin/sudo").exists())

    def test_spawn_failure_is_recorded_without_path_or_exception_text(self):
        (self.bin / "ps").unlink()
        result = subprocess.run([str(self.trace / "bin/ps"), "-axo", "pid=,ppid=,command="],
                                env={"PATH": str(self.bin)}, capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (127, "", ""))
        row = evidence.report(self.trace)["events"][0]
        self.assertEqual((row["stage"], row["exit"], row["result"]),
                         ("process_list", "spawn_failed", "failed"))

    def test_delegate_preserves_argument_and_input_bytes_without_retaining_them(self):
        tool = self.bin / "awk"
        tool.write_text(f"#!{sys.executable}\nimport json,sys\n"
                        "print(json.dumps(sys.argv[1:]))\n"
                        "sys.stdout.write(sys.stdin.read())\nsys.exit(1)\n")
        args = [CANARY, "two words", "$(literal)"]
        result = subprocess.run([str(self.trace / "bin/awk"), *args],
                                env={"PATH": str(self.bin), "FLEET_LIVENESS_TREE": CANARY},
                                input=CANARY, capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        lines = result.stdout.splitlines()
        self.assertEqual(json.loads(lines[0]), args)
        self.assertEqual(lines[1], CANARY)
        self.assertNotIn(CANARY, json.dumps(evidence.report(self.trace)))

    def test_bounded_overflow_remains_explicit(self):
        row = {"stage": "process_list", "exit": "0", "result": "empty", "elapsed_ms": 0}
        for _ in range(200):
            evidence.record(self.trace, row)
        report = evidence.report(self.trace)
        self.assertEqual(report["state"], "overflow")
        self.assertEqual(len(report["events"]), evidence.LIMIT)
        self.assertLess((self.trace / "events.jsonl").stat().st_size, evidence.MAX_BYTES)

    def test_missing_partial_extra_field_and_symlink_evidence_fail_closed(self):
        target = self.trace / "events.jsonl"
        self.assertEqual(evidence.report(self.trace)["state"], "unavailable")
        valid = {"stage": "process_list", "exit": "0", "result": "empty", "elapsed_ms": 0}
        for content in [b'{"stage":', (json.dumps({**valid, "params": CANARY}) + "\n").encode(),
                        (json.dumps({"stage": CANARY}) + "\n").encode(),
                        b"x" * (evidence.MAX_BYTES + 1)]:
            target.write_bytes(content)
            report = evidence.report(self.trace)
            self.assertEqual((report["state"], report["events"]), ("invalid", []))
            self.assertNotIn(CANARY, json.dumps(report))
        target.unlink()
        target.symlink_to(self.root / CANARY)
        self.assertEqual(evidence.report(self.trace)["state"], "invalid")

    def test_recording_fault_preserves_delegate_status_and_marks_evidence_invalid(self):
        (self.trace / "events.jsonl").mkdir()
        self.assertEqual(self.run_tool("ps", CANARY, 2)["state"], "invalid")

    def test_invalid_configuration_cannot_report_success_or_print_raw_details(self):
        (self.trace / "commands.json").write_text(CANARY)
        result = subprocess.run([str(self.trace / "bin/ps"), "-axo", "pid=,ppid=,command="],
                                env={"PATH": str(self.bin)}, capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertEqual(result.stderr, "cleanup fixture evidence unavailable\n")
        self.assertNotIn(CANARY, result.stdout + result.stderr)

    def test_real_fixture_failure_wrapper_preserves_assertion_when_reporter_fails(self):
        # Load only the actual failure functions, never the cleanup suite or
        # its host probes. This reaches set -e behavior rather than mirroring
        # the wrapper in a test implementation.
        source = (Path(__file__).parent / "test_ci_runner_cleanup_sh.sh").read_text()
        fail = re.search(r"(?m)^fail\(\) \{.*\}$", source)
        wrapper = re.search(r"(?ms)^idle_fixture_fail\(\) \{\n.*?^\}", source)
        self.assertIsNotNone(fail)
        self.assertIsNotNone(wrapper)
        script = ("set -euo pipefail\n" + fail.group() + "\n" + wrapper.group()
                  + "\nprobe_observer=/synthetic/observer\nprobe_evidence=/synthetic/evidence\n"
                  + "idle_fixture_fail ORIGINAL_ASSERTION\n")
        prefix = "FLEET_CLEANUP_FIXTURE_PROBES "
        unavailable = {"scope": "observed_fixture_substages_only",
                       "state": "unavailable", "events": []}
        for status in (0, 2, 127):
            with self.subTest(reporter_status=status):
                result = subprocess.run(
                    ["/bin/bash", "-c", script], capture_output=True, text=True,
                    env={"PATH": str(self.bin), "FIXTURE_STATUS": str(status),
                         "FIXTURE_OUTPUT": prefix + json.dumps(unavailable) + "\n" if status == 0 else ""})
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout, "")
                lines = result.stderr.splitlines()
                self.assertIn("test-ci-runner-cleanup: ORIGINAL_ASSERTION", lines)
                reports = [json.loads(line[len(prefix):]) for line in lines if line.startswith(prefix)]
                self.assertEqual(reports, [unavailable])

    def test_fixture_census_selection_measures_host_then_isolates_linux_cases(self):
        # Exercise the actual fixture bootstrap with synthetic delegates only.
        # No host process census or cleanup is run in this control.
        source = (Path(__file__).parent / "test_ci_runner_cleanup_sh.sh").read_text()
        bootstrap = re.search(r"(?ms)^prepare_fixture_census\(\) \{\n.*?^\}", source)
        self.assertIsNotNone(bootstrap)
        fixture = self.root / "scripts/tests/lib/readable-process-census.sh"
        fixture.parent.mkdir(parents=True)
        fixture.write_text("fixture_readable_process_census() { printf 'fixture installed\\n'; }\n")
        runner = self.root / "bootstrap.sh"
        runner.write_text("set -euo pipefail\n"
                          "repo_root=$FIXTURE_ROOT\ntmp=$FIXTURE_ROOT\n"
                          "fail() { printf '%s\\n' \"$*\" >&2; exit 1; }\n"
                          "assert_unreadable_runner_retained() { printf 'host retained\\n'; }\n"
                          + bootstrap.group() + "\n"
                          "prepare_fixture_census \"$HOST_STATUS\" \"$HAS_PROC\"\n")
        for status, has_proc, exit_code, retained, installed in [
            ("1", "true", 0, False, True),
            ("2", "true", 0, True, True),
            ("0", "true", 1, False, False),
            ("1", "false", 0, False, False),
            ("2", "false", 77, True, False),
        ]:
            with self.subTest(status=status, has_proc=has_proc):
                result = subprocess.run(
                    ["/bin/bash", str(runner)], capture_output=True, text=True,
                    env={"PATH": str(self.bin), "FIXTURE_ROOT": str(self.root),
                         "HOST_STATUS": status, "HAS_PROC": has_proc,
                         "FIXTURE_OUTPUT": "forwarded\n"})
                self.assertEqual(result.returncode, exit_code, result.stderr)
                self.assertEqual("host retained" in result.stdout, retained)
                self.assertEqual("fixture installed" in result.stdout, installed)

    def test_unreadable_fixture_retention_does_not_depend_on_a_second_host_read(self):
        source = (Path(__file__).parent / "test_ci_runner_cleanup_sh.sh").read_text()
        assertion = re.search(r"(?ms)^assert_unreadable_runner_retained\(\) \{\n.*?^\}", source)
        self.assertIsNotNone(assertion)
        runner = self.root / "retention.sh"
        runner.write_text("set -euo pipefail\n"
                          "tmp=$FIXTURE_ROOT\ncleanup=/synthetic/cleanup\nstatus=0\nout=''\n"
                          "fail() { printf '%s\\n' \"$*\" >&2; exit 1; }\n"
                          "make_runner() { :; }\n"
                          "run_cleanup() {\n"
                          "  [[ $1 == env && $2 == PATH=* ]] || fail 'unreadable reader was not injected'\n"
                          "  if PATH=${2#PATH=} ps; then fail 'injected reader reported success'; fi\n"
                          "  out='runners=1 trees=3 reclaimed=0 FLEET_CLEANUP_INCOMPLETE'\n"
                          "  status=40\n"
                          "}\n"
                          + assertion.group() + "\n"
                          "assert_unreadable_runner_retained\n")
        result = subprocess.run(["/bin/bash", str(runner)], capture_output=True, text=True,
                                env={"PATH": "/usr/bin:/bin", "FIXTURE_ROOT": str(self.root)})
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
