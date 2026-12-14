"""Process-boundary controls for the terminal crash/recovery instrument."""

import importlib.util
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

SCRIPT = Path(__file__).resolve().parents[1] / "terminal-crash-recovery.py"
# The complete fixture owns two process lifecycles, including both teardowns.
FIXTURE_WATCHDOG_SECONDS = 30
FIXTURE_CENSUS_DELAY_SECONDS = 2


def fixture_timeout_evidence(root, mode, error):
    """Capture only this synthetic fixture's named receipts before temp cleanup."""
    limit = 8192
    evidence = root / "evidence"
    receipts = {}
    names = ("observations.json", "result.json", "before.processes.json",
             "before.cleanup.json", "after.processes.json", "after.cleanup.json")
    for name in names:
        try:
            if evidence.is_symlink():
                receipts[name] = {"state": "symlink_directory"}
                continue
            descriptor = os.open(evidence / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(descriptor, "rb") as source:
                if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
                    receipts[name] = {"state": "not_regular"}
                    continue
                content = source.read(limit + 1)
            receipts[name] = {"state": "truncated" if len(content) > limit else "captured",
                              "text": content[:limit].decode("utf-8", errors="replace")}
        except FileNotFoundError:
            receipts[name] = {"state": "missing"}
        except OSError as failure:
            receipts[name] = {"state": "unreadable", "errno": failure.errno}
    stdout = error.stdout or b""
    if isinstance(stdout, str):
        stdout = stdout.encode("utf-8")
    return json.dumps({"schema": "burin.terminal_recovery_fixture_timeout.v1",
                       "mode": mode, "timeout_seconds": error.timeout,
                       "stdout": {"text": stdout[:limit].decode("utf-8", errors="replace"),
                                  "truncated": len(stdout) > limit},
                       "receipts": receipts}, sort_keys=True)


# This disposable executable tests the adapter's process and ACP checks. The
# CI build leg runs the same adapter against the built Burin terminal to prove
# product persistence and replay after a crash.
FIXTURE = r'''#!/usr/bin/env python3
import json, os, sys, time, tty, termios
from pathlib import Path
project = Path(sys.argv[1])
if Path.cwd() != project:
    raise SystemExit('the terminal inherited the operator launch directory')
mode = Path(sys.argv[0]).stem
resuming = "--continue" in sys.argv
if mode != "delayed-input" or not resuming:
    tty.setraw(0)
rows = [json.loads(line) for line in (project / "replay.jsonl").read_text().splitlines()]
draft = next(row["text"] for row in rows if row.get("id") == "main")
def emit(direction, frame):
    print(json.dumps({"direction": direction, "frame": frame}), file=sys.stderr, flush=True)
def rpc(method, params, result, ident=1):
    emit("outbound", {"id": ident, "method": method, "params": params})
    emit("inbound", {"id": ident, "result": result})
def until(value):
    while os.read(0, 1) != value:
        pass
def approve(session_id):
    command = next(row["tool_calls"][0]["arguments"]["command"] for row in rows if row.get("id") == "main")
    emit("inbound", {"id": 30, "method": "session/request_permission", "params": {
        "toolCall": {"toolCallId": "other-tool" if mode == "mismatched-tool" else "run-1",
                     "rawInput": {"command": "another command" if mode == "mismatched-command" else command}},
        "sessionId": session_id, "options": [
            {"optionId": "deny", "kind": "reject_once", "name": "No"},
            {"optionId": "once", "kind": "allow_once", "name": "Permit this task"}]}})
    until(b"\x19")
    emit("outbound", {"id": 30, "result": {"outcome": {"outcome": "selected", "optionId": "once"}}})
def consent(session_id):
    command = next(row["tool_calls"][0]["arguments"]["command"] for row in rows if row.get("id") == "main")
    emit("inbound", {"id": 99, "method": "host/call", "params": {"sessionId": session_id,
         "name": "permission.request", "args": {"tool": "run", "command": command}}})
    until(b"\x19")
    if mode != "missing-consent":
        emit("outbound", {"id": 99, "result": {"approved": mode != "denied-consent"}})
if not resuming:
    print("Trust the authors of this folder", flush=True)
    until(b"\x19")
    rpc("session/new", {}, {"sessionId": "fixture-session"})
    until(b"\r")
    marker = next(row["text"] for row in rows if row.get("id") == "prior")
    emit("outbound", {"id": 10, "method": "session/prompt", "params": {"sessionId": "fixture-session"}})
    if mode != "unpublished-prior":
        emit("inbound", {"method": "session/update", "params": {"sessionId": "fixture-session",
             "update": {"sessionUpdate": "agent_message_chunk", "content": {"text": marker}}}})
    if mode != "unfinished-prior":
        emit("inbound", {"id": 10, "result": {"stopReason": "end_turn",
             "_meta": {"harn": {"terminal": {"kind": "natural"}}}}})
    until(b"\r")
    # Match mode/auto's actual per-prompt fixture reload, not a process-wide FIFO.
    rows = [json.loads(line) for line in (project / "replay.jsonl").read_text().splitlines()]
    if any(row.get("id") == "prior" for row in rows):
        raise SystemExit("the tool prompt reloaded the prior reply fixture")
    approve("fixture-session")
    consent("fixture-session")
    # Native host capability replies legitimately contain scalar results.
    emit("inbound", {"id": 98, "result": True})
    emit("outbound", {"id": 2, "method": "session/prompt", "params": {"sessionId": "fixture-session"}})
    (project / "fixture-journal.json").write_text(json.dumps({"text": marker, "draft": draft}))
    if mode != "no-running-tool":
        emit("inbound", {"method": "session/update", "params": {"sessionId": "fixture-session",
             "update": {"sessionUpdate": "tool_call_update", "toolCallId": "run-1",
                        "title": "run", "status": "in_progress"}}})
    if mode == "settled-tool":
        emit("inbound", {"method": "session/update", "params": {"sessionId": "fixture-session",
             "update": {"sessionUpdate": "tool_call_update", "toolCallId": "run-1",
                        "title": "run", "status": "completed"}}})
    if mode == "settled":
        emit("inbound", {"id": 2, "result": {"stopReason": "end_turn"}})
    if mode != "no-work":
        (project / "in-flight.txt").write_text("reached")
    time.sleep(20) # The adapter must terminate this process with SIGKILL.
else:
    if mode in ("corrupt", "corrupt-unreadable"):
        emit("outbound", {"id": 1, "method": "session/load", "params": {"sessionId": "fixture-session"}})
        emit("inbound", {"id": 1, "error": {"message": "corrupt checkpoint"}})
        sys.exit(1)
    if mode == "fresh-start":
        rpc("session/new", {}, {"sessionId": "substitute"}, ident=9)
    session_id = "other-session" if mode == "wrong-session" else "fixture-session"
    if mode != "missing-replay":
        prior = json.loads((project / "fixture-journal.json").read_text())["text"]
        emit("inbound", {"method": "session/update", "params": {"sessionId": session_id,
             "update": {"sessionUpdate": "agent_message_chunk", "content": {"text": prior},
                        "_meta": {"harn": {"replayed": True}}}}})
        if mode == "private-draft-replay":
            draft = json.loads((project / "fixture-journal.json").read_text())["draft"]
            emit("inbound", {"method": "session/update", "params": {"sessionId": session_id,
                 "update": {"sessionUpdate": "agent_message_chunk", "content": {"text": draft},
                            "_meta": {"harn": {"replayed": True}}}}})
    # The in-process terminal has no ACP event log, so session/load names no
    # lastEventId; the durable cursor arrives on the timeline query it sends
    # next, exactly as the real binary does.
    checkpoint = {"lastEventId": 7} if mode == "load-checkpoint" else {}
    rpc("session/load", {"sessionId": "fixture-session"}, {"sessionId": session_id, **checkpoint})
    stored = 0 if mode == "no-checkpoint" else 7
    rpc("harn.session_timeline.query", {"sessionId": session_id, "limit": 1024},
        {"query": {"sessionId": session_id},
         "cursor": {"topics": {} if stored == 0 else {"session-store:" + session_id: stored}},
         "coverage": {"returned": stored, "available": stored, "truncated": False},
         "nodes": [] if stored == 0 else [{"references": [{"kind": "session_event", "id": session_id,
             "topic": "session-store:" + session_id, "eventId": stored}]}]},
        ident=5)
    if mode != "missing-interrupted-tool":
        emit("inbound", {"method": "session/update", "params": {"sessionId": session_id,
             "update": {"sessionUpdate": "tool_call_update",
                        "toolCallId": "other-tool" if mode == "wrong-interrupted-tool" else "run-1",
                        "status": "in_progress" if mode == "running-interrupted-tool" else "failed",
                        "_meta": {"harn": {"replayed": True, "mutationStatus": "unknown"}}}}})
    if mode == "delayed-input":
        # ACP replay finishes before the real terminal mounts raw input.
        time.sleep(0.2)
        termios.tcflush(0, termios.TCIFLUSH)
        tty.setraw(0)
    until(b"\r")
    approve(session_id)
    consent(session_id)
    (project / "resumed.txt").write_text("resumed")
    terminal = {} if mode == "no-terminal" else {"_meta": {"harn": {"terminal": {"kind": "natural"}}}}
    rpc("session/prompt", {"sessionId": session_id}, {"stopReason": "end_turn", **terminal}, ident=2)
    if mode == "backpressured-exit":
        os.write(1, b"x" * 131072)
    until(b"\x03")
'''


class RecoveryProcessControls(unittest.TestCase):
    def test_outer_timeout_keeps_only_named_synthetic_evidence_after_temp_cleanup(self):
        for mode in ("good", "no-terminal", "backpressured-exit"):
            deadline = FIXTURE_WATCHDOG_SECONDS
            with self.subTest(mode=mode):
                timeout = subprocess.TimeoutExpired("synthetic fixture", deadline,
                    output=b"synthetic partial stdout", stderr=b"stderr-must-not-be-retained")
                roots = []

                def timed_out(argv, *, deadline=deadline, roots=roots, failure=timeout, **kwargs):
                    self.assertEqual(kwargs["timeout"], deadline)
                    evidence = Path(argv[argv.index("--evidence") + 1])
                    roots.append(evidence.parent)
                    evidence.mkdir()
                    (evidence / "observations.json").write_text('{"stage": "prior_reply"}')
                    (evidence / "before.cleanup.json").write_text('{"pending": 1}')
                    (evidence / "operator.env").write_text("ignored-fixture-canary")
                    raise failure

                with patch.object(subprocess, "run", side_effect=timed_out), \
                        self.assertRaises(subprocess.TimeoutExpired) as raised:
                    self.run_fixture(mode)
                self.assertIs(raised.exception, timeout)
                self.assertFalse(roots[0].exists())
                note = timeout.__notes__[-1]
                diagnostic = json.loads(note.split(": ", 1)[1])
                self.assertEqual(diagnostic["timeout_seconds"], deadline)
                self.assertEqual(diagnostic["mode"], mode)
                self.assertEqual(diagnostic["stdout"]["text"], "synthetic partial stdout")
                self.assertEqual(diagnostic["receipts"]["observations.json"]["text"],
                                 '{"stage": "prior_reply"}')
                self.assertEqual(diagnostic["receipts"]["after.processes.json"]["state"], "missing")
                self.assertNotIn("ignored-fixture-canary", note)
                self.assertNotIn("stderr-must-not-be-retained", note)

    def test_timeout_evidence_bounds_reads_and_refuses_links_and_special_files(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            evidence = root / "evidence"
            evidence.mkdir()
            canary = root / "outside.txt"
            canary.write_text("outside-must-not-be-read")
            (evidence / "result.json").symlink_to(canary)
            os.mkfifo(evidence / "before.cleanup.json")
            (evidence / "observations.json").write_bytes(b"x" * 8192 + b"unread-tail")
            timeout = subprocess.TimeoutExpired("fixture", 8, output=b"y" * 8193)
            note = fixture_timeout_evidence(root, "good", timeout)
            diagnostic = json.loads(note)
            self.assertEqual(diagnostic["receipts"]["observations.json"]["state"], "truncated")
            self.assertEqual(len(diagnostic["receipts"]["observations.json"]["text"]), 8192)
            self.assertEqual(diagnostic["receipts"]["result.json"]["state"], "unreadable")
            self.assertEqual(diagnostic["receipts"]["before.cleanup.json"]["state"], "not_regular")
            self.assertTrue(diagnostic["stdout"]["truncated"])
            self.assertNotIn("outside-must-not-be-read", note)
            self.assertNotIn("unread-tail", note)
            evidence.rename(root / "original-evidence")
            evidence.symlink_to(root / "original-evidence", target_is_directory=True)
            diagnostic = json.loads(fixture_timeout_evidence(root, "good", timeout))
            self.assertTrue(all(row["state"] == "symlink_directory"
                                for row in diagnostic["receipts"].values()))

    def test_warm_receipt_requires_admitted_product_and_exact_runtime_identity(self):
        spec = importlib.util.spec_from_file_location("terminal_crash_recovery", SCRIPT)
        adapter = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(adapter)
        artifact = {key: key + "-measured" for key in adapter.WARM_IDENTITY}
        receipt = {"schema": "burin.terminal_product_warm.v1", "product_status": "passed",
                   "visible_reply_admitted": True, "terminal": {"kind": "natural"},
                   "artifact": artifact, "module_census": {"modules_compiled": 0, "modules_loaded": 714},
                   "teardown": [{"state": "partial", "pending": 0, "pending_pids": [],
                                 "observed": 7, "census_complete": False,
                                 "unrecorded_descendants": "unknown"}]}
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "warm.json"
            path.write_text(json.dumps(receipt))
            self.assertEqual(adapter.require_warm_receipt(path, artifact), receipt)
            for key in adapter.WARM_IDENTITY:
                with self.subTest(stale=key), self.assertRaises(adapter.Refused):
                    adapter.require_warm_receipt(path, {**artifact, key: "other"})
            for mutation in ({"module_census": {}},
                             {"module_census": {"modules_compiled": 1, "modules_loaded": 0}},
                             {"module_census": {"modules_compiled": False, "modules_loaded": 1}},
                             {"visible_reply_admitted": False}, {"terminal": {"kind": "failed"}},
                             {"product_status": "unmeasured"}, {"teardown": []},
                             {"artifact": None}, {"terminal": None}, {"teardown": None}):
                path.write_text(json.dumps({**receipt, **mutation}))
                with self.subTest(mutation=mutation), self.assertRaises(adapter.Refused):
                    adapter.require_warm_receipt(path, artifact)
            for missing in (None, Path(temp) / "absent.json"):
                with self.subTest(missing=missing), self.assertRaises(adapter.Refused):
                    adapter.require_warm_receipt(missing, artifact)

    def test_warm_census_uses_actual_session_and_refuses_empty_or_partial_measurement(self):
        spec = importlib.util.spec_from_file_location("terminal_crash_recovery", SCRIPT)
        adapter = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(adapter)
        def frame(data, session="product"):
            return {"direction": "inbound", "frame": {"method": "session/update", "params": {
                "sessionId": session, "update": {"sessionUpdate": "progress", "_meta": {
                    "harn": {"phase": "module_preparation", "data": {
                    "schema": "harn.module_preparation.v1", **data}}}}}}}
        measured = frame({"modules_compiled": 529, "modules_loaded": 714})
        self.assertEqual(adapter.module_census([measured], "product"),
                         {"modules_compiled": 529, "modules_loaded": 714})
        for frames in ([], [frame({"modules_compiled": 529, "modules_loaded": 714}, "foreign")],
                       [frame({"modules_compiled": 0, "modules_loaded": 0})],
                       [frame({"modules_loaded": 714})]):
            with self.subTest(frames=frames), self.assertRaises(adapter.Refused):
                adapter.module_census(frames, "product")

    def test_approval_controls_wait_for_mount_and_stop_at_the_receipt(self):
        spec = importlib.util.spec_from_file_location("terminal_crash_recovery", SCRIPT)
        adapter = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(adapter)
        for kind in ("acp", "consent"):
            for reply in ("delayed", "selected", "refused"):
                with self.subTest(kind=kind, reply=reply):
                    clock = [0.0]
                    frames = []
                    request = {"id": 30, "params": {"sessionId": "sess-1"}}
                    if kind == "acp":
                        request.update(method="session/request_permission")
                        request["params"].update(toolCall={"toolCallId": "run-1", "rawInput": {"command": "fixture"}},
                                                 options=[{"kind": "reject_once", "optionId": "deny"},
                                                          {"kind": "allow_once", "optionId": "once"}])
                        accepted = {"outcome": {"outcome": "selected", "optionId": "once"}}
                        refused = {"outcome": {"outcome": "cancelled"}}
                        approve = adapter.approve_once
                    else:
                        request.update(method="host/call")
                        request["params"].update(name="permission.request", args={"tool": "run", "command": "fixture"})
                        accepted, refused = {"approved": True}, {"approved": False}
                        approve = adapter.approve_consent
                    frames.append({"direction": "inbound", "frame": request})
                    if reply != "delayed":
                        frames.append({"direction": "outbound", "frame": {"id": 30, "result": accepted if reply == "selected" else refused}})

                    class Terminal:
                        def __init__(self):
                            self.keys = []
                            self.process = self

                        def drain(self):
                            clock[0] += 1

                        def poll(self):
                            return None

                        def send(self, key):
                            self.keys.append(key)
                            # The request is logged before the dialog mounts.
                            if clock[0] >= 4 and key == "\x19":
                                frames.append({"direction": "outbound", "frame": {"id": 30, "result": accepted}})

                    terminal = Terminal()
                    with patch.object(adapter.time, "monotonic", side_effect=lambda: clock[0]):
                        if reply == "refused":
                            with self.assertRaises(adapter.Refused):
                                approve(terminal, lambda: frames, "sess-1", "fixture", 20)
                        else:
                            receipt = approve(terminal, lambda: frames, "sess-1", "fixture", 20)
                            self.assertEqual(receipt["request_id"], 30)
                    self.assertEqual(terminal.keys, ["\x19", "\x19"] if reply == "delayed" else [])

    def test_slow_process_census_does_not_delay_a_ready_terminal_receipt(self):
        spec = importlib.util.spec_from_file_location("terminal_crash_recovery", SCRIPT)
        adapter = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(adapter)
        clock = [0.0]
        drains = []
        captures = []
        terminal = adapter.Terminal.__new__(adapter.Terminal)
        terminal.process = Mock(pid=123)
        terminal.process.poll.return_value = None
        terminal.record = Path("synthetic.processes.json")
        terminal.next_process_capture = 0.0

        def drain_output():
            clock[0] += 0.05
            drains.append(clock[0])

        def capture(*args):
            captures.append(clock[0])
            clock[0] += 0.3

        def receipt():
            if clock[0] >= 0.5:
                raise ValueError("the observer delayed the receipt past its deadline")
            return {"kind": "natural"} if len(drains) >= 2 else None

        terminal.drain_output = drain_output
        terminal.owner = Mock(capture=capture)
        with patch.object(adapter.time, "monotonic", side_effect=lambda: clock[0]):
            result = adapter.wait_for(terminal, receipt, 0.5, "synthetic typed terminal")
            self.assertEqual(result, {"kind": "natural"})
            self.assertEqual(len(captures), 1, "the first census must still run")
            clock[0] = 0.7
            terminal.drain()
            self.assertEqual(len(captures), 2, "later descendants still need another census")

    def test_terminal_receipt_arriving_during_census_is_read_before_deadline_verdict(self):
        spec = importlib.util.spec_from_file_location("terminal_crash_recovery", SCRIPT)
        adapter = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(adapter)
        clock = [0.0]
        queued = []
        visible = []
        terminal = adapter.Terminal.__new__(adapter.Terminal)
        terminal.process = Mock(pid=123)
        terminal.process.poll.return_value = None
        terminal.record = Path("synthetic.processes.json")
        terminal.next_process_capture = 0.0

        def capture(*args):
            clock[0] += 2
            queued.append({"kind": "natural"})

        def drain_output():
            visible.extend(queued)
            queued.clear()

        terminal.drain_output = drain_output
        terminal.owner = Mock(capture=Mock(side_effect=capture))
        with patch.object(adapter.time, "monotonic", side_effect=lambda: clock[0]):
            result = adapter.wait_for(terminal, lambda: visible[0] if visible else None,
                                      1, "receipt queued during census")
        self.assertEqual(result, {"kind": "natural"})
        terminal.owner.capture.assert_called_once()

    def test_process_capture_failure_still_refuses_a_live_terminal(self):
        spec = importlib.util.spec_from_file_location("terminal_crash_recovery", SCRIPT)
        adapter = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(adapter)
        for exited in (False, True):
            with self.subTest(exited=exited):
                terminal = adapter.Terminal.__new__(adapter.Terminal)
                terminal.process = Mock(pid=123)
                terminal.process.poll.return_value = 0 if exited else None
                terminal.record = Path("synthetic.processes.json")
                terminal.next_process_capture = 0.0
                terminal.drain_output = Mock()
                terminal.owner = Mock(capture=Mock(side_effect=OSError("process identity unreadable")))
                if exited:
                    terminal.drain()
                else:
                    with self.assertRaisesRegex(adapter.Unmeasured, "process identity unreadable"):
                        terminal.drain()
                terminal.owner.capture.assert_called_once()

    def test_timeline_checkpoint_follows_the_product_session_event_reference(self):
        spec = importlib.util.spec_from_file_location("terminal_crash_recovery", SCRIPT)
        adapter = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(adapter)
        frames = [
            {"direction": "outbound", "frame": {"id": 1, "method": "harn.session_timeline.query",
                                                  "params": {"sessionId": "sess-1"}}},
            {"direction": "inbound", "frame": {"id": 1, "result": {
                "query": {"sessionId": "sess-1"},
                "coverage": {"returned": 1},
                "cursor": {"topics": {"session-store:sess-1": 4}},
                "nodes": [{"references": [{"kind": "session_event", "id": "sess-1",
                                          "topic": "session-store:sess-1", "eventId": 4}]}]}}},
        ]
        self.assertEqual(adapter.timeline_checkpoint(frames, "sess-1"), 4)
        frames[1]["frame"]["result"]["cursor"]["topics"] = {"observability.agent_events.sess-1": 4}
        self.assertIsNone(adapter.timeline_checkpoint(frames, "sess-1"))
        frames[1]["frame"]["result"]["cursor"]["topics"] = {"session-store:sess-1": 3}
        self.assertIsNone(adapter.timeline_checkpoint(frames, "sess-1"))

    def test_launched_but_unobserved_child_retains_custody_and_cleanup(self):
        with tempfile.TemporaryDirectory(prefix="recovery-startup-custody-") as folder:
            root = Path(folder)
            marker = root / "launched.json"
            binary = root / "bounded-child"
            binary.write_text(f"#!{sys.executable}\nimport json,os,time\n"
                              # Publish the marker atomically: the adapter may kill this child
                              # between creating and filling a plain write.
                              f"from pathlib import Path\nPath({str(marker)!r} + '.tmp').write_text(json.dumps(os.getpid()))\n"
                              f"os.replace({str(marker)!r} + '.tmp', {str(marker)!r})\n"
                              "time.sleep(0.5)\n")
            binary.chmod(0o700)
            helper = root / "helper.py"
            owner_path = str(SCRIPT.parent / "lib/ui-smoke-processes.py")
            helper.write_text("import importlib.util,os,time\nfrom pathlib import Path\n"
                              f"spec=importlib.util.spec_from_file_location('owner',{owner_path!r})\n"
                              "owner=importlib.util.module_from_spec(spec)\nspec.loader.exec_module(owner)\n"
                              "real_identity=owner.identity\n"
                              "def identity(pid):\n"
                              "    if pid==os.getpid(): return real_identity(pid)\n"
                              "    deadline=time.monotonic()+1\n"
                              f"    while not Path({str(marker)!r}).exists() and time.monotonic()<deadline: time.sleep(0.01)\n"
                              "    raise OSError('startup kernel identity unreadable')\n"
                              "owner.identity=identity\n"
                              "globals().update({k:v for k,v in vars(owner).items() if not k.startswith('_')})\n")
            foreign = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(5)"])
            try:
                result = subprocess.run([sys.executable, str(SCRIPT), "--binary", str(binary),
                                         "--process-helper", str(helper), "--evidence", str(root / "evidence"),
                                         "--ci-product-gate"], capture_output=True, text=True, timeout=5)
                self.assertTrue(marker.exists(), "the real child reached its launch marker")
                receipt = json.loads(result.stdout)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual(receipt["product_status"], "unmeasured")
                self.assertEqual(len(receipt["teardown"]), 1, "a launched child cannot disappear into empty teardown")
                cleanup = receipt["teardown"][0]
                self.assertEqual(cleanup["launch_state"], "launched-but-unobserved")
                self.assertEqual(cleanup["launched_pid"], json.loads(marker.read_text()))
                self.assertIsNone(cleanup["pending"])
                self.assertEqual(cleanup["pending_reason"], "kernel_identity_not_recorded")
                self.assertFalse(cleanup["census_complete"])
                self.assertEqual(cleanup["unrecorded_descendants"], "unknown")
                self.assertEqual(cleanup["direct_child"]["pending"], 0)
                self.assertIsInstance(cleanup["direct_child"]["returncode"], int)
                self.assertEqual(json.loads((root / "evidence" / "before.cleanup.json").read_text()), cleanup)
                self.assertEqual(receipt.get("blocker"), "kernel_identity_not_recorded")
                self.assertEqual(receipt.get("owner"), "Release process controls")
                action = receipt["next_action"]
                inspected = subprocess.run(action["command"], capture_output=True, text=True, timeout=3)
                self.assertEqual(inspected.returncode, 0, inspected.stderr)
                self.assertEqual(json.loads(inspected.stdout)["teardown"], receipt["teardown"])
                self.assertIn("before retrying", action["required_resolution"])
                self.assertNotIn("before_tool_effect", receipt["observed"])
                blocker = receipt["observed"]["launch_observation"]
                self.assertEqual(blocker["state"], "launched-but-unobserved")
                self.assertIsNone(blocker["pending"])
                self.assertTrue(blocker["owner"].strip())
                self.assertTrue(blocker["next_action"]["required_resolution"].strip())
                self.assertIsNone(foreign.poll(), "the unrelated owned fixture remains alive")
            finally:
                if foreign.poll() is None:
                    foreign.kill()
                foreign.wait(timeout=5)

    def test_incomplete_process_owner_is_refused_before_launch(self):
        methods = ("capture", "identity", "same_process", "signal_process", "pending", "stop", "write_record", "read_record",
                   "observe_launched_child", "LaunchObservationError")
        for missing in methods:
            with self.subTest(missing=missing), tempfile.TemporaryDirectory(prefix="recovery-owner-contract-") as folder:
                root = Path(folder)
                helper = root / "helper.py"
                helper.write_text("def available(*args): return {'pid': args[0]}\n" +
                                  ("class LaunchObservationError(OSError): pass\n" if missing != "LaunchObservationError" else "") +
                                  "\n".join(f"{name} = available" for name in methods
                                            if name not in (missing, "LaunchObservationError")))
                binary = root / "inert-terminal"
                binary.write_text("#!/bin/sh\nexit 0\n")
                binary.chmod(0o700)
                evidence = root / "evidence"
                result = subprocess.run([sys.executable, str(SCRIPT), "--binary", str(binary),
                                         "--process-helper", str(helper), "--evidence", str(evidence)],
                                        capture_output=True, text=True, timeout=3)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(json.loads(result.stdout)["product_status"], "refused")
                self.assertFalse((evidence / "before.stderr.log").exists(), "no terminal was launched")

    def test_unreadable_identity_is_unmeasured_before_any_terminal_launch(self):
        with tempfile.TemporaryDirectory(prefix="recovery-observer-refusal-") as folder:
            root = Path(folder)
            helper = root / "helper.py"
            helper.write_text("def identity(pid):\n    raise OSError('kernel identity unreadable')\n"
                             "def available(*args): pass\n"
                             "class LaunchObservationError(OSError): pass\n"
                             "capture = same_process = signal_process = pending = stop = write_record = read_record = observe_launched_child = available\n")
            marker = root / "launched"
            binary = root / "binary"
            binary.write_text(f"#!/bin/sh\ntouch '{marker}'\n")
            binary.chmod(0o700)
            result = subprocess.run([sys.executable, str(SCRIPT), "--binary", str(binary),
                                     "--process-helper", str(helper), "--evidence", str(root / "evidence")],
                                    capture_output=True, text=True, timeout=3)
            self.assertTrue(result.stdout.strip(), result.stderr)
            receipt = json.loads(result.stdout)
            self.assertEqual(receipt["status"], "unmeasured")
            self.assertIn("kernel identity unreadable", receipt["reason"])
            self.assertFalse(marker.exists())
            self.assertNotIn("first_pid", receipt["observed"])
            self.assertTrue((root / "evidence" / "artifact.json").exists())
            self.assertTrue(receipt["blocker"].strip())
            self.assertTrue(receipt["owner"].strip())
            inspected = subprocess.run(receipt["next_action"]["command"], capture_output=True, text=True, timeout=3)
            self.assertEqual(inspected.returncode, 0, inspected.stderr)
            self.assertEqual(json.loads(inspected.stdout)["status"], "unmeasured")

    def test_existing_evidence_is_refused_without_overwriting_it(self):
        with tempfile.TemporaryDirectory(prefix="terminal-evidence-custody-") as folder:
            root = Path(folder)
            evidence = root / "evidence"
            evidence.mkdir()
            receipt = evidence / "result.json"
            receipt.write_text('{"prior": "qualified"}\n')
            result = subprocess.run([sys.executable, str(SCRIPT), "--binary", "/nonexistent/burin",
                                     "--evidence", str(evidence)], capture_output=True, text=True, timeout=3)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(receipt.read_text(), '{"prior": "qualified"}\n')
            current = json.loads(result.stdout)
            self.assertTrue(current["owner"].strip())
            self.assertTrue(current["next_action"]["required_resolution"].strip())
            self.assertNotIn("command", current["next_action"], "never inspect a prior result as current evidence")

    def run_fixture(self, mode, ci_gate=False, check_launch_environment=False, slow_census=False):
        with tempfile.TemporaryDirectory(prefix="terminal-recovery-control-") as folder:
            root = Path(folder)
            binary = root / mode
            # The current interpreter path is fixture setup, never an argument
            # containing a credential or an inherited operator environment.
            fixture = FIXTURE.replace("#!/usr/bin/env python3", "#!" + sys.executable, 1)
            if check_launch_environment:
                fixture = fixture.replace('resuming = "--continue" in sys.argv',
                    'resuming = "--continue" in sys.argv\n'
                    "(project / ('after.env.json' if resuming else 'before.env.json')).write_text(json.dumps({"
                    "'canary_present': 'BURIN_STOP_UNDECLARED_HANDLE' in os.environ, "
                    "'dotenv_pointer': any(k in os.environ for k in ('BURIN_EVAL_ENV_FILE', 'BURIN_EVAL_DOTENV_PATH')), "
                    "'private_home': os.environ.get('HOME') == os.environ.get('BURIN_HOME'), "
                    "'path_present': bool(os.environ.get('PATH')), "
                    "'pipeline': os.environ.get('BURIN_PIPELINE_DIR'), "
                    "'harn': os.environ.get('BURIN_HARN_BINARY'), "
                    "'cache': os.environ.get('HARN_CACHE_DIR')}))")
            census_gate = root / "census-ready"
            if slow_census:
                os.mkfifo(census_gate)
                fixture = fixture.replace('resuming = "--continue" in sys.argv',
                    'resuming = "--continue" in sys.argv\n'
                    f"if not resuming:\n    with open({str(census_gate)!r}) as gate: gate.read(1)")
            binary.write_text(fixture)
            binary.chmod(0o700)
            helper_args = []
            if mode in ("unreadable-cleanup", "corrupt-unreadable", "unknown-pending", "known-cleanup-failure"):
                owner_path = os.environ.get("BURIN_SMOKE_PROCESS_HELPER",
                    str(SCRIPT.parent / "lib" / "ui-smoke-processes.py"))
                helper = root / "unreadable.py"
                override = ("def stop(record):\n    verdict = owner.stop(record)\n    verdict['pending'] = None\n    return verdict\n"
                            if mode == "unknown-pending" else
                            # Receipt-projection falsifier; no live PID is signaled
                            # by the injected failing receipt.
                            "def stop(record):\n    import contextlib, io, json\n"
                            "    with contextlib.redirect_stdout(io.StringIO()):\n        verdict = owner.stop(record)\n"
                            "    verdict.update(state='failed', pending=1, pending_pids=[123])\n"
                            "    print(json.dumps(verdict))\n    raise RuntimeError('recorded teardown failure')\n"
                            if mode == "known-cleanup-failure" else
                            "def stop(record):\n    if record.stem == 'after.processes':\n        raise OSError('cleanup identity unreadable')\n    return owner.stop(record)\n"
                            if mode == "corrupt-unreadable" else
                            "def stop(record):\n    raise OSError('cleanup identity unreadable')\n")
                helper.write_text("import importlib.util\n"
                    f"spec = importlib.util.spec_from_file_location('owner', {owner_path!r})\n"
                    "owner = importlib.util.module_from_spec(spec)\nspec.loader.exec_module(owner)\n"
                    "globals().update({k: v for k, v in vars(owner).items() if not k.startswith('_')})\n"
                    + override)
                helper_args = ["--process-helper", str(helper)]
            if ci_gate:
                helper_args.append("--ci-product-gate")
            if check_launch_environment:
                helper_args.extend(["--pipeline-root", str(root / "pipeline"),
                                    "--harn-binary", str(binary), "--harn-cache-dir", str(root / "cache")])
            extra_env = {}
            census_marker = root / "census-observations.txt"
            if slow_census:
                native_ps = shutil.which("ps")
                self.assertIsNotNone(native_ps)
                probe_bin = root / "bin"
                probe_bin.mkdir()
                probe = probe_bin / "ps"
                probe.write_text(f"#!{sys.executable}\nimport os,sys,time\nfrom pathlib import Path\n"
                                 f"first = not Path({str(census_marker)!r}).exists()\n"
                                 f"with Path({str(census_marker)!r}).open('a') as marker: marker.write('observed\\n')\n"
                                 f"if first:\n    with open({str(census_gate)!r}, 'w') as gate: gate.write('1')\n"
                                 f"time.sleep({FIXTURE_CENSUS_DELAY_SECONDS})\n"
                                 f"os.execv({native_ps!r}, [{native_ps!r}, *sys.argv[1:]])\n")
                probe.chmod(0o700)
                extra_env["PATH"] = str(probe_bin) + os.pathsep + os.environ.get("PATH", "")
            try:
                # A stage must admit its delayed census and the following PTY read.
                observation_timeout = 2 * FIXTURE_CENSUS_DELAY_SECONDS + 1 if slow_census else 1
                result = subprocess.run([sys.executable, str(SCRIPT), "--binary", str(binary),
                                         "--source-revision", "fixture-source",
                                         "--evidence", str(root / "evidence"), "--timeout", str(observation_timeout), *helper_args],
                                        env={**os.environ, **extra_env, **({"BURIN_STOP_UNDECLARED_HANDLE": "synthetic-canary",
                                            "HOME": str(root / "operator-home"),
                                            "BURIN_EVAL_ENV_FILE": str(root / "operator.env"),
                                            "BURIN_EVAL_DOTENV_PATH": str(root / "operator-alias.env")}
                                            if check_launch_environment else {})},
                                        capture_output=True, text=True, timeout=FIXTURE_WATCHDOG_SECONDS)
            except subprocess.TimeoutExpired as error:
                error.add_note("Synthetic recovery timeout evidence: " + fixture_timeout_evidence(root, mode, error))
                raise
            receipt = json.loads(result.stdout)
            if slow_census:
                self.assertGreater(len(census_marker.read_text().splitlines()), 0,
                                   "the delayed process census must actually execute")
            if mode in ("good", "unknown-pending", "load-checkpoint", "delayed-input", "backpressured-exit"):
                self.assertEqual(result.returncode, 2,
                                 result.stderr + result.stdout)
                self.assertEqual(receipt["status"], "partial")
                self.assertEqual(receipt["product_status"], "unmeasured" if ci_gate else "passed")
                if ci_gate:
                    self.assertEqual(receipt["reason"], "CI product gate requires a native built terminal binary")
                self.assertEqual(len(receipt["teardown"]), 2)
                self.assertTrue(all(item["state"] == "partial" and item["pending"] == (None if mode == "unknown-pending" else 0)
                                    and not item["census_complete"] for item in receipt["teardown"]))
                self.assertEqual(receipt["killed_exit"], -9)
                self.assertEqual(receipt["session_id"], "fixture-session")
                self.assertEqual(receipt["interrupted_tool_id"], "run-1")
                self.assertEqual(receipt["observed"]["restored_checkpoint_event_id"], 7)
                self.assertEqual(receipt["observed"]["prior_reply_terminal"]["kind"], "natural")
                self.assertTrue(receipt["observed"]["prior_reply_replayed"])
                self.assertFalse(receipt["observed"]["interrupted_private_draft_replayed"])
                self.assertEqual(receipt["observed"]["restored_interrupted_tool"]["toolCallId"], "run-1")
                self.assertEqual(receipt["observed"]["restored_interrupted_tool"]["status"], "failed")
                self.assertNotEqual(receipt["observed"]["first_pid"], receipt["observed"]["resumed_pid"])
                self.assertEqual(receipt["terminal"]["kind"], "natural")
                self.assertEqual(receipt["observed"]["before_acp_permission"]["tool_call_id"], "run-1")
                self.assertIs(receipt["observed"]["before_command_consent"]["approved"], True)
                self.assertEqual(receipt["observed"]["before_tool_effect"]["content"], "reached")
                self.assertEqual(receipt["observed"]["after_tool_effect"]["content"], "resumed")
                self.assertEqual(receipt["shipping_artifact_qualification"], "unmeasured")
                artifact = json.loads((root / "evidence" / "artifact.json").read_text())
                self.assertEqual(artifact["source_revision"], "fixture-source")
                if check_launch_environment:
                    for phase in ("before", "after"):
                        observed = json.loads((root / "evidence" / "project" / f"{phase}.env.json").read_text())
                        self.assertFalse(observed["canary_present"])
                        self.assertFalse(observed["dotenv_pointer"])
                        self.assertTrue(observed["private_home"])
                        self.assertTrue(observed["path_present"])
                        self.assertEqual(observed["pipeline"], str((root / "pipeline").resolve()))
                        self.assertEqual(observed["harn"], str(binary.resolve()))
                        self.assertEqual(observed["cache"], str((root / "cache").resolve()))
            else:
                self.assertEqual(result.returncode, 1, result.stderr + result.stdout)
                expected = "refused" if mode in ("corrupt", "corrupt-unreadable", "denied-consent", "private-draft-replay") else "unmeasured" if mode in ("no-work", "settled", "no-running-tool", "settled-tool", "missing-consent", "unreadable-cleanup", "known-cleanup-failure", "mismatched-tool", "mismatched-command", "unpublished-prior", "unfinished-prior") else "failed"
                self.assertEqual(receipt["status"], expected, result.stdout)
                self.assertTrue(receipt["reason"])
                if expected == "unmeasured":
                    self.assertTrue(receipt["blocker"].strip())
                    self.assertTrue(receipt["owner"].strip())
                    self.assertTrue(receipt["next_action"]["required_resolution"].strip())
                    self.assertTrue(receipt["next_action"]["command"])
                if mode in ("mismatched-tool", "mismatched-command", "missing-consent", "no-work",
                            "unpublished-prior", "unfinished-prior"):
                    self.assertNotIn("killed_exit", receipt["observed"])
                    self.assertNotIn("before_tool_effect", receipt["observed"])
                if mode == "corrupt-unreadable":
                    self.assertEqual(receipt["product_status"], "refused")
                    self.assertEqual(receipt["teardown"][-1]["state"], "unmeasured")
                if mode == "known-cleanup-failure":
                    self.assertEqual(receipt["teardown"][-1]["state"], "failed")
                    self.assertEqual(receipt["teardown"][-1]["pending"], 1)
                    self.assertNotIn("resumed_pid", receipt["observed"])
                if mode == "unreadable-cleanup":
                    self.assertEqual(receipt["observed"]["killed_exit"], -9)
                    self.assertNotIn("resumed_pid", receipt["observed"])
                    cleanup = json.loads((root / "evidence" / "before.cleanup.json").read_text())
                    self.assertEqual(cleanup["state"], "unmeasured")
                    self.assertIsNone(cleanup["pending"])

    def test_adapter_observes_abrupt_fixture_process_and_replay(self):
        self.run_fixture("good")

    def test_slow_census_preserves_the_terminal_result_and_both_teardowns(self):
        self.run_fixture("good", slow_census=True)

    def test_resume_waits_for_the_terminal_input_mode_after_replay(self):
        self.run_fixture("delayed-input")

    def test_terminal_exit_drains_output_within_the_existing_deadline(self):
        self.run_fixture("backpressured-exit")

    def test_shared_launch_envelope_preserves_recovery_without_operator_environment(self):
        self.run_fixture("good", ci_gate=True, check_launch_environment=True)

    def test_unreadable_cleanup_after_crash_is_unmeasured_not_failed_or_zero(self):
        self.run_fixture("unreadable-cleanup")

    def test_product_refusal_survives_an_unreadable_teardown(self):
        self.run_fixture("corrupt-unreadable")

    def test_ci_rejects_synthetic_replay_even_with_measured_partial_teardown(self):
        self.run_fixture("good", ci_gate=True)

    def test_ci_cannot_accept_an_unknown_pending_count(self):
        self.run_fixture("unknown-pending", ci_gate=True)

    def test_known_cleanup_failure_retains_its_measured_count(self):
        self.run_fixture("known-cleanup-failure", ci_gate=True)

    def test_another_commands_approval_cannot_reach_the_crash_checkpoint(self):
        self.run_fixture("mismatched-command")

    def test_another_tools_approval_cannot_reach_the_crash_checkpoint(self):
        self.run_fixture("mismatched-tool")

    def test_missing_prior_output_cannot_pass(self):
        self.run_fixture("missing-replay")

    def test_unpublished_prior_reply_cannot_reach_the_crash(self):
        self.run_fixture("unpublished-prior")

    def test_unfinished_prior_reply_cannot_reach_the_crash(self):
        self.run_fixture("unfinished-prior")

    def test_private_interrupted_draft_replay_is_refused(self):
        self.run_fixture("private-draft-replay")

    def test_missing_interrupted_tool_cannot_pass(self):
        self.run_fixture("missing-interrupted-tool")

    def test_another_interrupted_tool_cannot_pass(self):
        self.run_fixture("wrong-interrupted-tool")

    def test_interrupted_tool_cannot_resume_as_still_running(self):
        self.run_fixture("running-interrupted-tool")

    def test_changed_session_identity_cannot_pass(self):
        self.run_fixture("wrong-session")

    def test_missing_typed_terminal_cannot_pass(self):
        self.run_fixture("no-terminal")

    def test_fresh_start_substitution_cannot_pass(self):
        self.run_fixture("fresh-start")

    def test_corrupt_checkpoint_refuses(self):
        self.run_fixture("corrupt")

    def test_absent_durable_checkpoint_cannot_pass(self):
        self.run_fixture("no-checkpoint")

    def test_session_load_checkpoint_is_read_when_present(self):
        self.run_fixture("load-checkpoint")

    def test_task_never_reached_cannot_pass(self):
        self.run_fixture("no-work")

    def test_settled_turn_is_not_a_mid_task_crash(self):
        self.run_fixture("settled")

    def test_task_effect_without_running_tool_cannot_pass(self):
        self.run_fixture("no-running-tool")

    def test_completed_tool_is_not_an_in_flight_tool(self):
        self.run_fixture("settled-tool")

    def test_missing_host_consent_receipt_cannot_pass(self):
        self.run_fixture("missing-consent")

    def test_denied_host_consent_refuses(self):
        self.run_fixture("denied-consent")


class ProviderFailureClassificationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        path = SCRIPT.with_name("terminal-provider-failure-control.py")
        spec = importlib.util.spec_from_file_location("provider_failure_controls", path)
        cls.owner = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.owner)
        path = SCRIPT.with_name("terminal-first-run-control.py")
        spec = importlib.util.spec_from_file_location("first_run_controls", path)
        cls.first_run = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.first_run)

    def test_refusal_counter_requires_known_callers_and_rejects_replays(self):
        first = {"healed": False, "system_sha256": "a" * 64}
        second = {"healed": False, "system_sha256": "b" * 64}
        self.assertEqual(self.owner.refusal_retry_failures([first, second]), [])
        self.assertTrue(self.owner.refusal_retry_failures([first, first]))
        for value in (None, [], [{}], [first | {"healed": True}], [first | {"system_sha256": None}]):
            with self.subTest(value=value):
                self.assertIn("unmeasured", self.owner.refusal_retry_failures(value)[0])

    def test_diagnostic_scan_finds_a_planted_fixture_key(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            planted = root / "diagnostic"
            planted.write_text(self.owner.KEY)
            self.assertEqual(self.owner.recovery.files_holding_value(root, self.owner.KEY), ["diagnostic"])
            planted.unlink()
            self.assertEqual(self.owner.recovery.files_holding_value(root, self.owner.KEY), [])

    def test_classification_comes_from_the_real_terminal_and_one_error_event(self):
        reply = {"result": {"_meta": {"harn": {"terminal": {
            "kind": "provider_error", "terminalClass": "provider_content_policy"}}}}}
        event = {"direction": "inbound", "frame": {"params": {"kind": "iteration_end", "iterationInfo": {
            "provider_error": {"kind": "terminal", "reason": "content_policy"}}}}}
        self.assertEqual(self.owner.provider_classification(reply, [event]), {
            "terminal_class": "provider_content_policy", "error_kind": "terminal", "error_reason": "content_policy"})
        malformed = {"direction": "inbound", "frame": {"params": {"kind": "iteration_end", "iterationInfo": {
            "provider_error": "not a typed error"}}}}
        for terminal, events in (({}, [event]), (reply, []), (reply, None),
                                 (reply, [event, event]), (reply, [event, malformed]),
                                 ({"result": {"_meta": "malformed"}}, [event])):
            with self.subTest(terminal=terminal, events=events):
                with self.assertRaises(self.owner.recovery.Unmeasured):
                    self.owner.provider_classification(terminal, events)

    def test_partial_recorded_teardown_preserves_unknown_global_scope(self):
        receipt = {"state": "partial", "observed": 4, "pending": 0, "pending_pids": [],
                   "scope": "recorded-identities", "census_complete": False, "unrecorded_descendants": "unknown"}
        recovery = self.owner.recovery
        self.assertEqual(recovery.recorded_teardown_failures(receipt), [])
        self.assertFalse(receipt["census_complete"])
        self.assertEqual(receipt["unrecorded_descendants"], "unknown")
        for value in (None, {}, receipt | {"observed": 0}, receipt | {"pending": None},
                      receipt | {"pending": False}, receipt | {"pending": 1, "pending_pids": [42]},
                      receipt | {"census_complete": None}, receipt | {"scope": None}):
            with self.subTest(value=value):
                self.assertTrue(recovery.recorded_teardown_failures(value))

    def test_empty_or_partial_case_census_cannot_qualify_the_product(self):
        for rows, expected in (([], []), ([], ["content_policy"]),
                               ([{"case": "authentication", "failures": ["known wrong cause"]}], ["content_policy"])):
            with self.subTest(rows=rows, expected=expected):
                result = self.owner.report(rows, [], "fixture", expected)
                self.assertEqual(result["result"], "unmeasured")
                self.assertEqual(result["observed_cases"], len(rows))
                first_run = self.first_run.report(rows, "fixture", expected)
                self.assertEqual(first_run["result"], "unmeasured")

    def test_local_catalog_retains_hosted_facts_and_binds_every_local_endpoint(self):
        with tempfile.TemporaryDirectory() as directory:
            source, target = Path(directory) / "source.json", Path(directory) / "controlled.json"
            hosted = {"id": "fixture-hosted", "classification": "hosted", "endpoint": {"base_url": "https://hosted.invalid"}}
            local = {"id": "fixture-local", "classification": "local", "endpoint": {
                "base_url": "http://localhost:11434", "base_url_env": "FIXTURE_LOCAL_HOST"}}
            source.write_text(json.dumps({"providers": [hosted, local], "models": [{"id": "preserve"}]}))
            environment, receipt = self.first_run.controlled_local_catalog(source, target, 12345)
            result = json.loads(target.read_text())
            self.assertEqual(environment, {"FIXTURE_LOCAL_HOST": "http://127.0.0.1:12345"})
            self.assertEqual(result["providers"][0], hosted)
            self.assertEqual(result["models"], [{"id": "preserve"}])
            self.assertEqual(receipt["providers"], ["fixture-local"])
            for value in ({}, {"providers": []}, {"providers": [hosted]},
                          {"providers": [local, local]}, {"providers": [local | {"classification": None}]},
                          {"providers": [local | {"endpoint": {"base_url_env": None}}]}):
                source.write_text(json.dumps(value))
                with self.subTest(value=value), self.assertRaises(self.first_run.recovery.Unmeasured):
                    self.first_run.controlled_local_catalog(source, target, 12345)

    def test_owned_inventory_reaches_both_protocols_and_refuses_inference_or_credentials(self):
        import urllib.error
        import urllib.request
        provider = self.first_run.Provider(inventory_only=True)
        try:
            for path, expected in (("/v1/models", {"object": "list", "data": []}), ("/api/tags", {"models": []})):
                with urllib.request.urlopen(f"http://127.0.0.1:{provider.port}{path}") as response:
                    self.assertEqual(json.load(response), expected)
            self.assertEqual(self.first_run.inventory_failures(provider.inventory_requests), [])
            request = urllib.request.Request(f"http://127.0.0.1:{provider.port}/api/chat", data=b"{}")
            with self.assertRaises(urllib.error.HTTPError) as unavailable:
                urllib.request.urlopen(request)
            self.assertEqual(unavailable.exception.code, 404)
            self.assertEqual(json.load(unavailable.exception), {"error": "model 'fixture-missing' not found"})
            unavailable.exception.close()
            self.assertEqual(self.first_run.inventory_failures(provider.inventory_requests), [])
            request = urllib.request.Request(f"http://127.0.0.1:{provider.port}/v1/models",
                                             headers={"Authorization": "synthetic-only"})
            with urllib.request.urlopen(request) as response:
                response.read()
            self.assertTrue(self.first_run.inventory_failures(provider.inventory_requests))
            request = urllib.request.Request(f"http://127.0.0.1:{provider.port}/unknown-inference", data=b"{}")
            with self.assertRaises(urllib.error.HTTPError) as rejected:
                urllib.request.urlopen(request)
            rejected.exception.close()
            self.assertTrue(self.first_run.inventory_failures(provider.inventory_requests))
        finally:
            provider.close()
        for value in (None, [], [{}], [{"kind": "health", "credential_seen": False}],
                      [{"kind": "models", "credential_seen": False, "served_models": None}]):
            with self.subTest(value=value):
                self.assertIn("unmeasured", self.first_run.inventory_failures(value)[0])


if __name__ == "__main__":
    unittest.main()
