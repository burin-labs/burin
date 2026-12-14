#!/usr/bin/env python3
"""Exercise abrupt recovery through the installed terminal, without provider calls."""

import argparse
import contextlib
import fcntl
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import pty
import select
import signal
import subprocess
import struct
import sys
import termios
import threading
import time
import uuid


class Refused(ValueError):
    """An actual structured product response declined the request."""


class Unmeasured(ValueError):
    """The owning instrument could not observe the required process identity."""

    def __init__(self, reason, cleanup_receipt=None):
        super().__init__(reason)
        self.cleanup_receipt = cleanup_receipt


def terminal_product_environment(project, home, replay, pipeline_root=None,
                                 harn_binary=None, harn_cache_dir=None):
    """Closed fixture launch envelope shared by terminal product controls."""
    env = {"PATH": os.defpath, "HOME": str(home), "BURIN_HOME": str(home), "TERM": "xterm-256color",
           "HARN_PROJECT_ROOT": str(project), "HARN_LLM_PROVIDER": "mock", "HARN_LLM_MODEL": "recovery-control",
           "BURIN_SKIP_KEYCHAIN": "1", "HARN_SECRET_PROVIDERS": "env", "BURIN_CACHE_DISABLE": "1",
           "BURIN_LLM_MOCK_PATH": str(replay), "BURIN_TUI_ACP_TRACE": "1"}
    for name, path in (("BURIN_PIPELINE_DIR", pipeline_root),
                       ("BURIN_HARN_BINARY", harn_binary), ("HARN_CACHE_DIR", harn_cache_dir)):
        if path is not None:
            env[name] = str(Path(path).resolve())
    return env


def terminal_acceptance_blocker(result_path=None, receipt=None, phase=None):
    """One accountability projection for unknown terminal acceptance results."""
    action = {"required_resolution": (
        "Reconcile retained process custody, unknown descendant lineage and kernel observation before retrying."
        if receipt is not None else
        "Inspect the retained observations and terminal output, then resolve the named blocker before retrying."
    )}
    if result_path is not None:
        action["command"] = [sys.executable, "-m", "json.tool", str(Path(result_path).resolve())]
    else:
        action["required_resolution"] = (
            "Read this run's printed failure and preserve prior evidence; resolve the blocker before retrying with a fresh evidence directory."
        )
    blocker = {"blocker": receipt.get("pending_reason", "process_cleanup") if receipt is not None else "acceptance_observation_unmeasured",
               "pending": None,
               "owner": "Release process controls" if receipt is not None else "Quality terminal recovery acceptance",
               "next_action": action}
    if receipt is not None:
        blocker.update(phase=phase, state=receipt.get("launch_state", receipt["state"]),
                       pending=receipt["pending"], scope=receipt["scope"],
                       observed_processes=receipt["observed"],
                       unrecorded_descendants=receipt["unrecorded_descendants"])
        if "launch_state" in receipt:
            blocker.update(pid=receipt["launched_pid"], pending_reason=receipt["pending_reason"])
    return blocker


def files_holding_value(root, value):
    """Unreadable diagnostics fail the scan as visibly as a retained synthetic secret."""
    held = []
    for path in root.rglob("*"):
        if path.is_file() and not path.is_symlink():
            try:
                if value.encode() in path.read_bytes():
                    held.append(str(path.relative_to(root)))
            except OSError:
                held.append(f"unreadable: {path.relative_to(root)}")
    return held


def object_result(frame):
    result = frame.get("result")
    return result if isinstance(result, dict) else {}


def recorded_teardown_failures(receipt):
    """Classification probes require reaped known identities, not a global closure claim."""
    if not isinstance(receipt, dict):
        return ["unmeasured: recorded process teardown receipt is missing"]
    failures = []
    if type(receipt.get("observed")) is not int or receipt["observed"] <= 0:
        failures.append("unmeasured: teardown did not observe its known process root")
    if type(receipt.get("pending")) is not int or receipt["pending"] < 0:
        failures.append("unmeasured: recorded process pending count is missing or invalid")
    elif receipt["pending"] != 0:
        failures.append(f"{receipt['pending']} recorded processes remain pending")
    if receipt.get("pending_pids") != []:
        failures.append("unmeasured: recorded process identities were not all reaped")
    if (receipt.get("scope") != "recorded-identities"
            or type(receipt.get("census_complete")) is not bool
            or "unrecorded_descendants" not in receipt):
        failures.append("unmeasured: teardown observation scope is incomplete")
    if receipt.get("state") not in ("partial", "complete"):
        failures.append("unmeasured: teardown has no admitted recorded-identity outcome")
    return failures


def product_case_census(results, expected_cases):
    """Count reported product cases without treating an absent or partial census as success."""
    expected_known = (isinstance(expected_cases, list) and bool(expected_cases)
                      and all(isinstance(name, str) and name for name in expected_cases)
                      and len(expected_cases) == len(set(expected_cases)))
    rows_known = (isinstance(results, list) and all(isinstance(row, dict)
                  and isinstance(row.get("case"), str) and isinstance(row.get("failures"), list)
                  and all(isinstance(problem, str) for problem in row["failures"]) for row in results))
    rows = results if rows_known else []
    names = [row["case"] for row in rows]
    identity_known = (expected_known and rows_known and len(names) == len(set(names))
                      and all(name in expected_cases for name in names))
    missing = [name for name in expected_cases if name not in names] if identity_known else None
    issues = []
    if not identity_known:
        issues.append("unmeasured: product case census is absent, malformed, duplicated or unexpected")
    elif missing:
        issues.append(f"unmeasured: product cases did not report: {', '.join(missing)}")
    return ({"observed_cases": len(results) if isinstance(results, list) else None,
             "expected_cases": expected_cases if expected_known else None,
             "missing_cases": missing,
             "pending_cases": len(missing) + sum(any("unmeasured" in problem for problem in row["failures"]) for row in rows) if identity_known else None,
             "failing_cases": [row["case"] for row in rows if row["failures"]]}, issues, rows)


def native_terminal_binary(path):
    """A script fixture cannot qualify the built-terminal CI product gate."""
    with path.open("rb") as binary:
        magic = binary.read(4)
    return (magic == b"\x7fELF" or magic[:2] == b"MZ" or
            magic in (b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"))


def trace_frames(text):
    """Read the existing redacted ACP trace, including runtime-note prefixes."""
    frames = []
    for line in text.splitlines():
        start = line.find('{"')
        if start < 0:
            continue
        try:
            event = json.loads(line[start:])
        except json.JSONDecodeError:
            continue  # A final partial line is not a completed observation.
        if event.get("direction") in ("inbound", "outbound") and isinstance(event.get("frame"), dict):
            frames.append(event)
    return frames


def pipeline_digest(root):
    if root is None or not root.is_dir():
        raise Refused("warm receipt requires the product pipeline directory")
    digest = hashlib.sha256()
    sources = sorted(path for path in root.rglob("*") if path.is_file()
                     and (path.suffix == ".harn" or path.name.endswith(".harn.prompt")))
    if not sources:
        raise Refused("product pipeline source census is empty")
    for path in sources:
        digest.update(str(path.relative_to(root)).encode() + b"\0")
        digest.update(path.read_bytes())
    return digest.hexdigest()


def module_census(frames, session_id):
    measurements = []
    for event in frames:
        frame = event["frame"]
        params = frame.get("params", {})
        update = params.get("update", {})
        harn = update.get("_meta", {}).get("harn", {})
        data = harn.get("data", {})
        if (event["direction"] == "inbound" and frame.get("method") == "session/update"
                and params.get("sessionId") == session_id and update.get("sessionUpdate") == "progress"
                and harn.get("phase") == "module_preparation"
                and isinstance(data, dict) and data.get("schema") == "harn.module_preparation.v1"):
            compiled, loaded = data.get("modules_compiled"), data.get("modules_loaded")
            if (type(compiled) is not int or type(loaded) is not int
                    or compiled < 0 or loaded < 0):
                raise Refused("module preparation census is incomplete")
            measurements.append({"modules_compiled": compiled, "modules_loaded": loaded})
    if not measurements or max(row["modules_loaded"] for row in measurements) == 0:
        raise Refused("product warm turn did not measure loaded modules")
    return {name: max(row[name] for row in measurements) for name in measurements[0]}


WARM_IDENTITY = ("binary_sha256", "source_revision", "pipeline_sha256", "harn_cache_dir",
                 "harn_binary_sha256", "adapter_sha256", "process_helper_sha256")


def require_warm_receipt(path, artifact):
    if path is None:
        raise Refused("CI recovery requires a product warm receipt")
    try:
        receipt = json.loads(path.read_text())
    except (OSError, ValueError) as error:
        raise Refused("product warm receipt is missing or unreadable") from error
    if not isinstance(receipt, dict) or receipt.get("schema") != "burin.terminal_product_warm.v1":
        raise Refused("product warm receipt schema is invalid")
    if not all(isinstance(receipt.get(key), dict) for key in ("terminal", "artifact", "module_census")):
        raise Refused("product warm receipt fields are incomplete")
    if (receipt.get("product_status") != "passed"
            or receipt.get("terminal", {}).get("kind") != "natural"
            or receipt.get("visible_reply_admitted") is not True):
        raise Refused("product warm receipt lacks admitted terminal readiness")
    for key in WARM_IDENTITY:
        if not isinstance(artifact.get(key), str) or not artifact[key] or receipt["artifact"].get(key) != artifact[key]:
            raise Refused(f"product warm receipt identity mismatch: {key}")
    census = receipt.get("module_census", {})
    if (type(census.get("modules_compiled")) is not int or census["modules_compiled"] < 0
            or type(census.get("modules_loaded")) is not int or census["modules_loaded"] <= 0):
        raise Refused("product warm receipt has no measured module census")
    teardown = receipt.get("teardown", [])
    if (not isinstance(teardown, list) or len(teardown) != 1 or not isinstance(teardown[0], dict)
            or teardown[0].get("state") != "partial"
            or teardown[0].get("pending") != 0 or teardown[0].get("pending_pids") != []
            or type(teardown[0].get("observed")) is not int or teardown[0]["observed"] <= 0
            or teardown[0].get("census_complete") is not False
            or teardown[0].get("unrecorded_descendants") != "unknown"):
        raise Refused("product warm receipt lacks bounded recorded-process teardown")
    return receipt


def request_for(frames, method, request_id=None):
    requests = [e["frame"] for e in frames if e["direction"] == "outbound"
                and e["frame"].get("method") == method
                and (request_id is None or e["frame"].get("id") == request_id)]
    if len(requests) != 1:
        raise ValueError(f"expected one {method} request, observed {len(requests)}")
    return requests[0]


def response_for(frames, method, request_id=None):
    request = request_for(frames, method, request_id)
    replies = [e["frame"] for e in frames if e["direction"] == "inbound" and e["frame"].get("id") == request["id"] and "method" not in e["frame"]]
    if len(replies) == 1 and "error" in replies[0]:
        raise Refused(f"{method} refused: {replies[0]['error']}")
    if len(replies) != 1 or not isinstance(replies[0].get("result"), dict):
        raise ValueError(f"missing {method} response")
    return request, replies[0]["result"]


def checkpoint_event_id(value):
    """Mirror the headless session-control decoder's session/load checkpoint."""
    if not isinstance(value, dict):
        return None
    for key in ("lastEventId", "eventId"):
        if isinstance(value.get(key), int) and not isinstance(value.get(key), bool):
            return value[key]
    nested = checkpoint_event_id(value.get("session"))
    if nested is not None:
        return nested
    meta = value.get("_meta")
    return checkpoint_event_id(meta.get("harn")) if isinstance(meta, dict) else None


def timeline_checkpoint(frames, session_id):
    """The session store's durable cursor, as the restored terminal read it.

    The in-process terminal runs without an ACP event log, so its session/load
    reply names no lastEventId. The terminal then asks
    harn.session_timeline.query for the restored session, and the reply's
    session-event references identify the durable topic whose cursor it resumed
    from. Only a reply covering at least one stored event counts.
    """
    queries = {e["frame"].get("id") for e in frames
               if e["direction"] == "outbound" and e["frame"].get("method") == "harn.session_timeline.query"
               and e["frame"].get("params", {}).get("sessionId") == session_id}
    for event in frames:
        frame = event["frame"]
        if event["direction"] != "inbound" or "method" in frame or frame.get("id") not in queries:
            continue
        result = frame.get("result")
        if not isinstance(result, dict):
            continue
        query, coverage, cursor_value, nodes = (result.get(key) for key in
                                                ("query", "coverage", "cursor", "nodes"))
        if (not isinstance(query, dict) or query.get("sessionId") != session_id or
                not isinstance(coverage, dict) or
                not isinstance(coverage.get("returned"), int) or
                isinstance(coverage.get("returned"), bool) or
                coverage["returned"] <= 0 or
                not isinstance(cursor_value, dict) or
                not isinstance(cursor_value.get("topics"), dict) or
                not isinstance(nodes, list)):
            continue
        topics = cursor_value["topics"]
        references = [
            (reference["topic"], reference["eventId"]) for node in nodes
            if isinstance(node, dict)
            for reference in (
                node.get("references") if isinstance(node.get("references"), list) else []
            )
            if (isinstance(reference, dict) and reference.get("kind") == "session_event"
                and reference.get("id") == session_id
                and isinstance(reference.get("eventId"), int)
                and not isinstance(reference.get("eventId"), bool)
                and reference["eventId"] > 0
                and isinstance(reference.get("topic"), str))
        ]
        referenced_topics = {topic for topic, _ in references}
        if len(referenced_topics) != 1:
            continue
        cursor = topics.get(next(iter(referenced_topics)))
        if (isinstance(cursor, int) and not isinstance(cursor, bool) and
                cursor >= max(event_id for _, event_id in references)):
            return cursor
    return None


def restored_session(frames, session_id, marker, private_draft, interrupted_tool_id):
    if any(e["frame"].get("method") == "session/new" for e in frames):
        raise ValueError("resume substituted a new session")
    request, result = response_for(frames, "session/load")
    if request.get("params", {}).get("sessionId") != session_id or result.get("sessionId") != session_id:
        raise ValueError("restore changed session identity")
    checkpoint = checkpoint_event_id(result)
    if checkpoint is None:
        checkpoint = timeline_checkpoint(frames, session_id)
    if checkpoint is None or checkpoint <= 0:
        raise ValueError("restore named no durable checkpoint event")
    # Replayed assistant output is generated by the production journal, never
    # by the adapter appending a transcript row or repeating the prompt text.
    replay = []
    interrupted = None
    for event in frames:
        frame = event["frame"]
        params = frame.get("params", {})
        update = params.get("update", {})
        if (event["direction"] == "inbound" and frame.get("method") == "session/update"
                and params.get("sessionId") == session_id
                and (frame.get("_harn", {}).get("replayed") is True or params.get("replayed") is True or update.get("_meta", {}).get("harn", {}).get("replayed") is True)):
            if update.get("sessionUpdate") == "agent_message_chunk":
                replay.append(update.get("content", {}).get("text", ""))
            elif (update.get("sessionUpdate") == "tool_call_update"
                  and update.get("toolCallId") == interrupted_tool_id):
                interrupted = update
    replayed_text = "".join(replay)
    if private_draft in replayed_text:
        raise Refused("interrupted private assistant draft was replayed")
    if marker not in replayed_text:
        raise ValueError("prior assistant output was not replayed")
    if (interrupted is None or interrupted.get("status") != "failed"
            or interrupted.get("_meta", {}).get("harn", {}).get("mutationStatus") != "unknown"):
        raise ValueError("interrupted tool was not restored with failed outcome and unknown mutation status")
    return {**result, "checkpointEventId": checkpoint, "interruptedTool": interrupted}


def admitted_reply(frames, session_id, marker):
    terminal = resumed_terminal(frames, session_id)
    visible = []
    for event in frames:
        frame = event["frame"]
        params = frame.get("params", {})
        update = params.get("update", {})
        if (event["direction"] == "inbound" and frame.get("method") == "session/update"
                and params.get("sessionId") == session_id
                and update.get("sessionUpdate") == "agent_message_chunk"
                and not (frame.get("_harn", {}).get("replayed") is True
                         or params.get("replayed") is True
                         or update.get("_meta", {}).get("harn", {}).get("replayed") is True)):
            visible.append(update.get("content", {}).get("text", ""))
    if marker not in "".join(visible):
        raise ValueError("prior completed reply was not visibly published")
    return terminal


def resumed_terminal(frames, session_id, request_id=None):
    request, result = response_for(frames, "session/prompt", request_id)
    if request.get("params", {}).get("sessionId") != session_id:
        raise ValueError("resumed turn used another session")
    terminal = result.get("_meta", {}).get("harn", {}).get("terminal")
    if result.get("stopReason") != "end_turn" or not isinstance(terminal, dict) or terminal.get("kind") != "natural":
        raise ValueError("resumed turn lacks a successful typed terminal")
    return terminal


def running_tool(frames, session_id):
    """Require the latest observation, not a superseded start notification."""
    tools = {}
    for event in frames:
        frame = event["frame"]
        params = frame.get("params", {})
        update = params.get("update", {})
        if (event["direction"] == "inbound" and frame.get("method") == "session/update"
                and params.get("sessionId") == session_id
                and update.get("sessionUpdate") in ("tool_call", "tool_call_update")
                and isinstance(update.get("toolCallId"), str)):
            tools[update["toolCallId"]] = update
    return next((ident for ident, update in tools.items()
                 if update.get("title") == "run" and update.get("status") == "in_progress"), None)


class Terminal:
    PROCESS_CAPTURE_INTERVAL = 0.25

    def __init__(self, argv, env, root, name, owner):
        self.owner = owner
        self.record = root / f"{name}.processes.json"
        self.cleanup = root / f"{name}.cleanup.json"
        self.master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
        self.output = root / f"{name}.terminal.log"
        self.stderr = (root / f"{name}.stderr.log").open("wb")
        self.process = subprocess.Popen(argv, stdin=slave, stdout=slave, stderr=self.stderr,
                                        env=env, cwd=env["HARN_PROJECT_ROOT"], start_new_session=True,
                                        preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0))
        os.close(slave)
        self.captured = bytearray()
        self.next_process_capture = 0.0
        try:
            owner.observe_launched_child(self.process, self.record, self.cleanup)
        except owner.LaunchObservationError as error:
            os.close(self.master)
            self.stderr.close()
            raise Unmeasured(str(error), cleanup_receipt=error.receipt) from error

    def send(self, text):
        os.write(self.master, text.encode())

    def drain_output(self):
        if select.select([self.master], [], [], 0.05)[0]:
            try:
                self.captured.extend(os.read(self.master, 65536))
            except OSError:
                pass
        self.output.write_bytes(self.captured)

    def drain(self):
        self.drain_output()
        if time.monotonic() < self.next_process_capture:
            return
        try:
            self.owner.capture(self.record, self.process.pid)
        except (OSError, ValueError) as error:
            # An exiting process can disappear during census. Preserve its
            # already-measured root and let the structured terminal reply say
            # whether it refused; this supplies no descendant-closure credit.
            if self.process.poll() is None:
                raise Unmeasured(str(error)) from error
        finally:
            # Keep receipt polling responsive between these partial snapshots.
            # A slow capture must finish before its next interval starts.
            self.next_process_capture = time.monotonic() + self.PROCESS_CAPTURE_INTERVAL
        # A receipt can arrive while the process census blocks. Read it before
        # the caller judges absence against a deadline that the census crossed.
        self.drain_output()

    def close(self):
        captured = io.StringIO()
        # A killed terminal app's exit drains its tty and blocks until someone
        # reads the master, so keep reading while the owner stops the tree.
        stopping = threading.Event()

        def keep_reading():
            while not stopping.is_set():
                self.drain_output()

        reader = threading.Thread(target=keep_reading, daemon=True)
        reader.start()
        try:
            with contextlib.redirect_stdout(captured):
                verdict = self.owner.stop(self.record)
        except (OSError, ValueError, RuntimeError) as error:
            stopping.set()
            reader.join()
            # The owner can print a measured failure before raising. Preserve
            # that receipt rather than replace its pending count with unknown.
            if not captured.getvalue().strip():
                captured = io.StringIO(json.dumps({"state": "unmeasured", "reason": str(error),
                    "pending": None, "scope": "recorded-identities", "census_complete": False}) + "\n")
            os.close(self.master)
            self.stderr.close()
            raise Unmeasured("terminal cleanup observation: " + str(error)) from error
        finally:
            stopping.set()
            reader.join()
            self.cleanup.write_text(captured.getvalue())
        self.wait(timeout=5)
        self.drain()
        os.close(self.master)
        self.stderr.close()
        return verdict

    def wait(self, timeout):
        # PTY output can block native redraw/shutdown while a bare wait stops
        # reading. Drain within the same deadline; the owner still proves
        # cleanup separately from reaping this directly owned child.
        deadline = time.monotonic() + timeout
        while self.process.poll() is None and time.monotonic() < deadline:
            self.drain_output()
        return self.process.wait(timeout=max(0, deadline - time.monotonic()))

    def crash(self):
        root = self.owner.read_record(self.record)["processes"][0]
        try:
            if not self.owner.signal_process(root, signal.SIGKILL):
                raise Unmeasured("terminal identity changed before the intentional crash")
        except OSError as error:
            raise Unmeasured(str(error)) from error


def wait_for(terminal, check, timeout, stage="observation"):
    deadline = time.monotonic() + timeout
    last_error = "condition absent"
    while time.monotonic() < deadline:
        terminal.drain()
        try:
            value = check()
            if value:
                return value
        except Refused:
            raise
        except ValueError as error:
            last_error = str(error)
        if terminal.process.poll() is not None:
            raise ValueError(f"terminal exited {terminal.process.returncode}: {last_error}")
    raise ValueError(f"deadline at {stage}: {last_error}")


def wait_for_terminal_input(terminal, timeout):
    # ACP bring-up finishes before ratatui mounts the terminal. Sending into
    # canonical/echo mode loses or echoes a prompt instead of submitting it.
    return wait_for(terminal, lambda: not (
        termios.tcgetattr(terminal.master)[3] & (termios.ICANON | termios.ECHO)),
        timeout, "terminal input mode")


def allow_once_until_receipt(terminal, receipt, timeout, stage):
    # Requests are logged before their dialogs mount. Ctrl+Y selects allow-once
    # on either approval card and is an empty redo in this fixture's composer.
    sent = [float("-inf")]
    def answered():
        value = receipt()
        if value:
            return value
        now = time.monotonic()
        if now - sent[0] >= 2.0:
            terminal.send("\x19")
            sent[0] = now
        return None
    return wait_for(terminal, answered, timeout, stage)


def approve_once(terminal, frames, session_id, command, timeout):
    def pending():
        requests = [e["frame"] for e in frames() if e["direction"] == "inbound"
                    and e["frame"].get("method") == "session/request_permission"
                    and e["frame"].get("params", {}).get("sessionId") == session_id
                    and e["frame"].get("params", {}).get("toolCall", {}).get("rawInput", {}).get("command") == command]
        return requests[-1] if requests else None
    request = wait_for(terminal, pending, timeout, "tool approval")
    options = request.get("params", {}).get("options", [])
    indices = [i for i, option in enumerate(options) if option.get("kind") == "allow_once"]
    if len(indices) != 1:
        raise ValueError("approval request has no unique once-only choice")
    expected = options[indices[0]].get("optionId")
    tool_id = request.get("params", {}).get("toolCall", {}).get("toolCallId")
    if not isinstance(tool_id, str) or not tool_id:
        raise ValueError("approval request has no tool identity")
    def answered():
        replies = [e["frame"] for e in frames() if e["direction"] == "outbound"
                   and e["frame"].get("id") == request["id"] and "method" not in e["frame"]]
        if len(replies) != 1:
            return None
        outcome = object_result(replies[0]).get("outcome", {})
        if outcome.get("optionId") != expected or outcome.get("outcome") != "selected":
            raise Refused("once-only approval was not selected")
        return True
    allow_once_until_receipt(terminal, answered, timeout, "once-only approval receipt")
    return {"request_id": request["id"], "tool_call_id": tool_id,
            "option_id": expected, "kind": "allow_once", "outcome": "selected"}


def approve_consent(terminal, frames, session_id, command, timeout):
    """Answer the separate product command card, scoped to this exact fixture."""
    def pending():
        requests = [e["frame"] for e in frames() if e["direction"] == "inbound"
                    and e["frame"].get("method") == "host/call"
                    and e["frame"].get("params", {}).get("sessionId") == session_id
                    and e["frame"].get("params", {}).get("name") == "permission.request"
                    and e["frame"].get("params", {}).get("args", {}).get("tool") == "run"
                    and e["frame"].get("params", {}).get("args", {}).get("command") == command]
        if len(requests) > 1:
            raise Refused("multiple command consent requests for the fixture")
        return requests[0] if requests else None
    request = wait_for(terminal, pending, timeout, "command consent card")
    def answered():
        replies = [e["frame"] for e in frames() if e["direction"] == "outbound"
                   and e["frame"].get("id") == request["id"] and "method" not in e["frame"]]
        if len(replies) != 1:
            return None
        if object_result(replies[0]).get("approved") is not True:
            raise Refused("command consent was not approved")
        return True
    allow_once_until_receipt(terminal, answered, timeout, "command consent receipt")
    return {"request_id": request["id"], "approved": True, "command": command}


def run(args):
    root = args.evidence.resolve()
    root.mkdir(parents=True, exist_ok=False)
    args.evidence_owned = True
    args.observed = {"run_id": root.name}
    def record(**values):
        args.observed.update(values)
        (root / "observations.json").write_text(json.dumps(args.observed, indent=2) + "\n")

    artifact = {"binary": str(args.binary.resolve()),
                "binary_sha256": hashlib.sha256(args.binary.read_bytes()).hexdigest(),
                "adapter_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
                "timeout_seconds": args.timeout,
                "pipeline_root": str(args.pipeline_root.resolve()) if args.pipeline_root else None}
    artifact["source_revision"] = args.source_revision
    artifact["harn_cache_dir"] = str(args.harn_cache_dir.resolve()) if args.harn_cache_dir else None
    artifact["process_helper_sha256"] = hashlib.sha256(args.process_helper.read_bytes()).hexdigest()
    if args.harn_binary:
        artifact["harn_binary_sha256"] = hashlib.sha256(args.harn_binary.read_bytes()).hexdigest()
    if args.warm_only or args.warm_receipt:
        artifact["pipeline_sha256"] = pipeline_digest(args.pipeline_root)
    (root / "artifact.json").write_text(json.dumps(artifact, indent=2) + "\n")
    if not args.warm_only and (args.warm_receipt or (args.ci_product_gate and native_terminal_binary(args.binary))):
        record(warm_receipt=require_warm_receipt(args.warm_receipt, artifact))
    spec = importlib.util.spec_from_file_location("smoke_processes", args.process_helper)
    owner = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(owner)
    error_type = getattr(owner, "LaunchObservationError", None)
    if (not isinstance(error_type, type) or not issubclass(error_type, OSError)
            or not all(callable(getattr(owner, name, None)) for name in
               ("capture", "identity", "same_process", "signal_process", "pending", "stop", "write_record", "read_record",
                "observe_launched_child"))):
        raise Refused("process identity owner is not available; requires Release #10254")
    try:
        if owner.identity(os.getpid()) is None:
            raise Unmeasured("process observer could not measure its known reader")
    except OSError as error:
        raise Unmeasured(str(error)) from error
    args.teardown = []

    def launch_terminal(argv, name):
        try:
            return Terminal(argv, env, root, name, owner)
        except Unmeasured as error:
            if error.cleanup_receipt is not None:
                args.teardown.append(error.cleanup_receipt)
                record(launch_observation=terminal_acceptance_blocker(root / "result.json", error.cleanup_receipt, name))
            raise

    def close_active():
        # Cleanup evidence must not replace an exception from the product path.
        product_error = sys.exc_info()[1]
        try:
            args.teardown.append(active.close())
        except (ValueError, OSError, subprocess.SubprocessError) as error:
            args.teardown.append(json.loads(active.cleanup.read_text()))
            if product_error is None:
                raise

    project, home = root / "project", root / "home"
    project.mkdir()
    home.mkdir()
    # A saved local-only choice skips the first-run model-destination prompt.
    # It is the same ceiling an absent profile already applies, so the control
    # runs under the policy it ran under before that prompt existed.
    (home / "config.json").write_text(json.dumps(
        {"privacy": {"inferenceReach": "localOnly", "allowTrainingDiscounts": False}}) + "\n")
    checkpoint = project / "in-flight.txt"
    marker, private_draft, resumed = ("before-" + uuid.uuid4().hex,
                                     "private-" + uuid.uuid4().hex,
                                     "after-" + uuid.uuid4().hex)
    replay = project / "replay.jsonl"
    env = terminal_product_environment(project, home, replay, args.pipeline_root,
                                       args.harn_binary, args.harn_cache_dir)
    header = [{"schemaVersion": 1, "strictScopes": False},
              {"id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "{}"},
              {"id": "judge", "scope": "completion.judge", "consume": "sticky", "match": "*",
               "text": json.dumps({"verdict": "done", "detail": "Deterministic recovery control only; no model-quality claim.",
                                   "goal_assessment": {"kind": "unknown", "evidence_refs": []}})}]

    def fixture(text, command, prior_reply=None):
        seed = [] if prior_reply is None else [
            {"id": "prior", "scope": "agent.main", "consume": "once", "match": "*",
             "text": prior_reply + " <done>##DONE##</done>", "tool_calls": []}]
        rows = header + seed + [{"id": "main", "scope": "agent.main", "consume": "once", "match": "*", "text": text,
                          "tool_calls": [{"name": "run", "arguments": {"command": command}}]},
                         {"id": "done", "scope": "agent.main", "consume": "sticky", "match": "*", "text": "Done. <done>##DONE##</done>", "tool_calls": []}]
        replay.write_text("\n".join(map(json.dumps, rows)) + "\n")

    def frames():
        notes = home / "runtime-notes.log"
        text = notes.read_text(errors="replace") if notes.exists() else ""
        text += Path(active.stderr.name).read_text(errors="replace")
        return trace_frames(text)

    # This actual run effect proves the task fired. The bounded command cannot
    # leave a five-minute orphan behind when the owning process is killed.
    first_command = "printf '%s' reached > in-flight.txt; sleep 10"
    fixture(private_draft, first_command, prior_reply=marker)
    active = launch_terminal([str(args.binary.resolve()), str(project)], "before")
    try:
        record(first_pid=active.process.pid)
        wait_for(active, lambda: b"Trust the authors of this folder" in active.captured, args.timeout, "workspace trust")
        active.send("\x19")  # Trust only this newly created disposable project.
        _, created = wait_for(active, lambda: response_for(frames(), "session/new"), args.timeout, "new session")
        session_id = created.get("sessionId")
        if not isinstance(session_id, str) or not session_id:
            raise ValueError("new session identity absent")
        record(session_id=session_id)
        wait_for_terminal_input(active, args.timeout)
        active.send("Save a visible reply for the recovery control.\r")
        prior_terminal = wait_for(active, lambda: admitted_reply(frames(), session_id, marker),
                                  args.timeout, "admitted visible prior reply")
        record(prior_output_marker=marker, prior_reply_terminal=prior_terminal,
               interrupted_private_draft=private_draft)
        if args.warm_only:
            census = module_census(frames(), session_id)
            active.send("\x03")
            active.wait(timeout=10)
            return {"schema": "burin.terminal_product_warm.v1", "status": "partial",
                    "product_status": "passed", "visible_reply_admitted": True,
                    "terminal": prior_terminal, "module_census": census,
                    "artifact": artifact, "teardown": args.teardown,
                    "scope": "warm linked terminal product graph; cold startup not qualified"}
        # The canonical pipeline reloads the mock document on every prompt.
        # The second turn must start the tool, rather than replay the seed row.
        fixture(private_draft, first_command)
        prior_frame_count = len(frames())
        wait_for_terminal_input(active, args.timeout)
        active.send("Run the recovery control.\r")
        # The normal approval card remains authoritative. The operator fixture
        # approves this disposable command through its UI, never a policy edit.
        approval = approve_once(active, frames, session_id, first_command, args.timeout)
        record(before_acp_permission=approval)
        record(before_command_consent=approve_consent(active, frames, session_id, first_command, args.timeout))
        tool_id = wait_for(active, lambda: running_tool(frames(), session_id)
                           if checkpoint.exists() and checkpoint.read_text() == "reached" else None,
                           args.timeout, "in-flight tool and task effect")
        if tool_id != approval["tool_call_id"]:
            raise ValueError("running tool differs from the approved invocation")
        record(before_tool_effect={"tool_call_id": tool_id, "path": str(checkpoint),
                                   "content": "reached", "running": True})
        if any(object_result(e["frame"]).get("stopReason") for e in frames()[prior_frame_count:]):
            raise ValueError("tool turn already settled before the crash")
        active.crash()
        killed_exit = active.wait(timeout=5)
        if killed_exit != -signal.SIGKILL:
            raise ValueError("the first process did not die abruptly")
        args.crash_observed = True
        record(killed_exit=killed_exit, interrupted_tool_id=tool_id)
    finally:
        close_active()
    notes = home / "runtime-notes.log"
    if notes.exists():
        notes.rename(root / "before.runtime-notes.log")
    resumed_command = "printf '%s' resumed > resumed.txt"
    fixture(resumed, resumed_command)
    active = launch_terminal([str(args.binary.resolve()), str(project), "--continue", session_id], "after")
    try:
        record(resumed_pid=active.process.pid)
        restored = wait_for(active, lambda: restored_session(frames(), session_id, marker, private_draft, tool_id), args.timeout,
                            "same-session replay")
        record(restored_checkpoint_event_id=restored["checkpointEventId"],
               prior_reply_replayed=True, interrupted_private_draft_replayed=False,
               restored_interrupted_tool=restored["interruptedTool"])
        wait_for_terminal_input(active, args.timeout)
        active.send("Continue the recovery control.\r")
        record(after_acp_permission=approve_once(active, frames, session_id, resumed_command, args.timeout))
        record(after_command_consent=approve_consent(active, frames, session_id, resumed_command, args.timeout))
        terminal = wait_for(active, lambda: resumed_terminal(frames(), session_id), args.timeout, "resumed typed terminal")
        if (project / "resumed.txt").read_text() != "resumed":
            raise ValueError("the resumed task effect is absent")
        record(after_tool_effect={"path": str(project / "resumed.txt"), "content": "resumed"},
               after_terminal=terminal)
        # Ctrl+C is the terminal's direct quit control, including while the UI
        # finishes its checkpoint. Composer commands can still be parked then.
        active.send("\x03")
        active.wait(timeout=10)
    finally:
        close_active()
    return {"status": "partial", "product_status": "passed", "teardown": args.teardown,
            "session_id": session_id, "killed_exit": killed_exit,
            "observed": args.observed,
            "interrupted_tool_id": tool_id,
            "terminal": terminal, "binary_sha256": artifact["binary_sha256"],
            "descendant_closure": "unmeasured",
            "live_provider_calls": "unmeasured", "shipping_artifact_qualification": "unmeasured"}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--evidence", required=True, type=Path)
    parser.add_argument("--pipeline-root", type=Path)
    parser.add_argument("--harn-binary", type=Path)
    parser.add_argument("--harn-cache-dir", type=Path)
    parser.add_argument("--source-revision")
    parser.add_argument("--warm-only", action="store_true",
                        help="Admit one real product reply and record its module preparation census")
    parser.add_argument("--warm-receipt", type=Path,
                        help="Require a matching product warm receipt before recovery")
    parser.add_argument("--ci-product-gate", action="store_true",
                        help="Gate reached product assertions; retain partial teardown separately")
    parser.add_argument("--process-helper", type=Path,
                        default=Path(os.environ.get("BURIN_SMOKE_PROCESS_HELPER",
                            str(Path(__file__).parent / "lib" / "ui-smoke-processes.py"))))
    parser.add_argument("--timeout", type=float, default=30)
    args = parser.parse_args()
    if args.warm_only and args.warm_receipt:
        parser.error("warm-only produces a receipt and cannot consume one")
    try:
        result = run(args)
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        status = "unmeasured" if isinstance(error, Unmeasured) else "refused" if isinstance(error, Refused) else "failed" if getattr(args, "crash_observed", False) else "unmeasured"
        result = {"status": status, "product_status": status,
                  "teardown": getattr(args, "teardown", []),
                  "reason": str(error), "observed": getattr(args, "observed", {}),
                  "shipping_artifact_qualification": "unmeasured"}
        if status == "unmeasured":
            result.update(terminal_acceptance_blocker(
                args.evidence / "result.json" if getattr(args, "evidence_owned", False) else None,
                getattr(error, "cleanup_receipt", None)))
    if args.ci_product_gate and result.get("product_status") == "passed" and not native_terminal_binary(args.binary):
        result["product_status"] = "unmeasured"
        result["reason"] = "CI product gate requires a native built terminal binary"
    print(json.dumps(result))
    if getattr(args, "evidence_owned", False):
        (args.evidence / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    if args.ci_product_gate and result.get("product_status") == "passed":
        teardown = result.get("teardown", [])
        # A nonempty receipt from each launched phase is required. Missing or
        # unreadable counts never mean a measured zero.
        phase_count = 1 if args.warm_only else 2
        supported_partial = len(teardown) == phase_count and all(
            item.get("state") == "partial" and item.get("pending") == 0
            and isinstance(item.get("observed"), int) and item["observed"] > 0
            and item.get("pending_pids") == [] and item.get("census_complete") is False
            and item.get("unrecorded_descendants") == "unknown" for item in teardown)
        if supported_partial:
            summary = ("Terminal product warm assertions: passed.\n" if args.warm_only else
                       "Terminal recovery product assertions: passed.\n") + (
                       f"Fixture teardown: partial; recorded pending: 0 in {phase_count} phase(s).\n"
                       "Full descendant closure: unmeasured. Release owns the process instrument; "
                       "retain phase receipts for lineage follow-up.\n")
            print(summary, file=sys.stderr)
            if os.environ.get("GITHUB_STEP_SUMMARY"):
                with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as output:
                    output.write(summary)
            raise SystemExit(0)
    raise SystemExit(2 if result["status"] == "partial" else 0 if result["status"] == "passed" else 1)
