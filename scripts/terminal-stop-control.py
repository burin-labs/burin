#!/usr/bin/env python3
"""Press Stop in the installed terminal during a running tool and time what follows, without provider calls."""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time

SCRIPTS = Path(__file__).resolve().parent
STOP_LIMIT_MS = 2000
STUBBORN_ISSUE = "#13222"
TOOL = "printf '%s' $$ > child.pid; exec sleep 60"
# The shell and its sleep both ignore the polite signals a stop sends first.
STUBBORN_TOOL = "trap '' TERM INT HUP; printf '%s' $$ > child.pid; sleep 60; true"
# With no stop, this tool ends by itself and the turn moves on to the next one.
UNSTOPPED_TOOL = "printf '%s' $$ > child.pid; exec sleep 2"
# A shell whose foreground child dies moves on to its next statement unless the stop reached it first.
NEXT_STATEMENT = "after-stop.txt"
SEQUENCE_TOOL = f"printf '%s' $$ > child.pid; sleep 60; printf x > {NEXT_STATEMENT}"
STALE = "printf stale > stale.txt"
CASES = {
    "esc": {"key": "\x1b", "tool": TOOL},
    "esc_mid_sequence": {"key": "\x1b", "tool": SEQUENCE_TOOL},
    "esc_ignores_term": {"key": "\x1b", "tool": STUBBORN_TOOL},
    "ctrl_c": {"key": "\x03", "tool": TOOL},
    "ctrl_c_ignores_term": {"key": "\x03", "tool": STUBBORN_TOOL},
}


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


recovery = load("terminal_crash_recovery", SCRIPTS / "terminal-crash-recovery.py")


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def elapsed_ms(start):
    return round((time.monotonic() - start) * 1000)


def write_fixture(replay, tool):
    rows = [{"schemaVersion": 1, "strictScopes": False},
            {"id": "auxiliary", "scope": "default", "consume": "sticky", "match": "*", "text": "{}"},
            {"id": "main", "scope": "agent.main", "consume": "once", "match": "*", "text": "Running.",
             "tool_calls": [{"name": "run", "arguments": {"command": tool}}]},
            {"id": "stale", "scope": "agent.main", "consume": "once", "match": "*", "text": "Continuing.",
             "tool_calls": [{"name": "run", "arguments": {"command": STALE}}]},
            {"id": "done", "scope": "agent.main", "consume": "sticky", "match": "*",
             "text": "Done. <done>##DONE##</done>", "tool_calls": []}]
    replay.write_text("\n".join(map(json.dumps, rows)) + "\n")


def stop_settled(frames, prompt_frame_count):
    """The structured prompt reply, not screen text, says the turn ended."""
    for event in frames[prompt_frame_count:]:
        result = recovery.object_result(event["frame"])
        if event["direction"] == "inbound" and result.get("stopReason"):
            return result["stopReason"]
    return None


def stale_tool_reached(frames):
    """A later tool waits on its approval card, so a file on disk alone would prove nothing."""
    return any(STALE in json.dumps(event["frame"]) for event in frames)


def run_trial(case, root, args, owner):
    project, home = root / "project", root / "home"
    project.mkdir()
    home.mkdir()
    (home / "config.json").write_text(json.dumps(
        {"privacy": {"inferenceReach": "localOnly", "allowTrainingDiscounts": False}}) + "\n")
    replay = project / "replay.jsonl"
    tool = CASES[case]["tool"] if case in CASES else UNSTOPPED_TOOL
    write_fixture(replay, tool)
    env = recovery.terminal_product_environment(project, home, replay, args.pipeline_root,
                                                args.harn_binary, args.harn_cache_dir)
    terminal = recovery.Terminal([str(args.binary.resolve()), str(project)], env, root, "terminal", owner)

    def frames():
        notes = home / "runtime-notes.log"
        text = notes.read_text(errors="replace") if notes.exists() else ""
        text += Path(terminal.stderr.name).read_text(errors="replace")
        return recovery.trace_frames(text)

    result = {"case": case}
    try:
        recovery.wait_for(terminal, lambda: b"Trust the authors of this folder" in terminal.captured,
                          args.timeout, "workspace trust")
        terminal.send("\x19")
        _, created = recovery.wait_for(terminal, lambda: recovery.response_for(frames(), "session/new"),
                                       args.timeout, "new session")
        session_id = created["sessionId"]
        recovery.wait_for_terminal_input(terminal, args.timeout)
        prompt_frame_count = len(frames())
        terminal.send("Run the stop control.\r")
        recovery.approve_once(terminal, frames, session_id, tool, args.timeout)
        recovery.approve_consent(terminal, frames, session_id, tool, args.timeout)
        pid_file = project / "child.pid"
        recovery.wait_for(terminal, lambda: pid_file.exists() and pid_file.read_text().strip()
                          and recovery.running_tool(frames(), session_id), args.timeout, "running tool")
        child = int(pid_file.read_text())
        if not alive(child):
            raise ValueError("the tool's child was not running when Stop was pressed")
        if case not in CASES:
            # Negative control: an unstopped turn must reach the tool this check calls stale.
            deadline = time.monotonic() + args.timeout
            while time.monotonic() < deadline and not stale_tool_reached(frames()):
                terminal.drain_output()
            result["stale_tool_reached"] = stale_tool_reached(frames())
            result["failures"] = [] if result["stale_tool_reached"] else ["an unstopped turn never reached the next tool"]
            return result
        # Hold the tool past its start so a stop cannot race the launch itself.
        time.sleep(0.5)
        start = time.monotonic()
        terminal.send(CASES[case]["key"])
        deadline = start + args.timeout
        quits = CASES[case]["key"] == "\x03"
        while time.monotonic() < deadline and ("child_gone_ms" not in result or "settled_ms" not in result):
            terminal.drain_output()
            if "child_gone_ms" not in result and not alive(child):
                result["child_gone_ms"] = elapsed_ms(start)
            if "settled_ms" not in result:
                if quits and terminal.process.poll() is not None:
                    result["settled_ms"], result["exit_status"] = elapsed_ms(start), terminal.process.returncode
                elif not quits:
                    reason = stop_settled(frames(), prompt_frame_count)
                    if reason:
                        result["settled_ms"], result["stop_reason"] = elapsed_ms(start), reason
        # A stale turn would ask to start its next tool once the stopped one returned.
        settle_until = time.monotonic() + 3
        while time.monotonic() < settle_until:
            terminal.drain_output()
        result["stale_tool_reached"] = stale_tool_reached(frames())
        result["next_statement_ran"] = (project / NEXT_STATEMENT).exists()
        if not quits:
            result["still_running_after_stop"] = terminal.process.poll() is None
    finally:
        terminal.close()
    failures = []
    for name in ("settled_ms", "child_gone_ms"):
        if name not in result:
            failures.append(f"{name} unmeasured")
        elif result[name] > STOP_LIMIT_MS:
            failures.append(f"{name} {result[name]} over {STOP_LIMIT_MS}")
    if result["stale_tool_reached"]:
        failures.append("the next tool started after Stop")
    if result["next_statement_ran"]:
        failures.append("the command's next statement ran after Stop")
    if not quits and result.get("stop_reason") != "cancelled":
        failures.append(f"stop reason {result.get('stop_reason')}")
    if not quits and not result["still_running_after_stop"]:
        failures.append("Esc closed the app instead of stopping the turn")
    result["failures"] = failures
    return result


def run_headless(signal_flag, root, args):
    """The headless run has no Stop key; its operator stop is a signal to the process."""
    case = "headless_" + (signal_flag.lstrip("-") if signal_flag else "sigint")
    argv = ["bash", str(SCRIPTS / "stop-control-smoke.sh"), "--ci-product-gate", "--binary", str(args.binary.resolve()),
            "--evidence", str(root), "--stop-limit-ms", str(STOP_LIMIT_MS)] + ([signal_flag] if signal_flag else [])
    if args.source_revision:
        argv += ["--source-revision", args.source_revision]
    done = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=False)
    elapsed = re.search(r"stop elapsed: (\d+) ms", done.stdout)
    result = {"case": case, "exit_status": done.returncode, "settled_ms": int(elapsed[1]) if elapsed else None}
    product = "STOP PRODUCT ASSERTIONS: PASS" in done.stdout
    result["failures"] = [] if elapsed and product and done.returncode == 0 else [
        f"exit {done.returncode}: " + " ".join(line for line in done.stdout.splitlines() if "FAIL" in line or "ASSERTIONS" in line)]
    print(json.dumps(result), flush=True)
    return result


def report(results, binary_identity):
    """The launch flow's evidence: a stubborn tool's miss is named apart, and a control failure proves nothing."""
    control = next(row for row in results if row["case"] == "unstopped_control")
    failures = [f"{row['case']}: {problem}" for row in results for problem in row["failures"]]
    timed = [row for row in results if row["case"] != "unstopped_control"]
    measured = [row for row in timed if isinstance(row.get("settled_ms"), int)]
    unmeasured = bool(control["failures"]) or not measured or len(measured) != len(timed) or any(
        "unmeasured" in problem for problem in failures)
    worst = {}
    for row in measured:
        worst[row["case"]] = max(worst.get(row["case"], 0), row["settled_ms"])
    readings = ", ".join(f"{case} {value} ms" for case, value in sorted(worst.items()))
    if unmeasured:
        status = "unmeasured"
    elif failures:
        status = "failed"
    else:
        status = "passed"
    failure = "" if status == "passed" else (
        ("; ".join(failures))[:600] + f" Worst per case: {readings}."
        + (f" A tool that ignores the stop signal is tracked in {STUBBORN_ISSUE}." if any("ignores_term" in p for p in failures) else ""))
    checks = [f"worst stop per case on {binary_identity}: {readings}",
              "no later tool started after Stop, and an unstopped control reached it"] if status == "passed" else []
    return {"result": status, "checks": checks, "failure": failure, "binary": binary_identity, "trials": results}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--evidence", type=Path)
    parser.add_argument("--report", type=Path, help="Write the launch flow result here")
    parser.add_argument("--binary-identity", default="an unnamed build")
    parser.add_argument("--source-revision")
    parser.add_argument("--pipeline-root", type=Path)
    parser.add_argument("--harn-binary", type=Path)
    parser.add_argument("--harn-cache-dir", type=Path)
    parser.add_argument("--trials", type=int, default=1)
    parser.add_argument("--timeout", type=float, default=60)
    args = parser.parse_args()
    if args.trials < 1:
        parser.error("--trials must be at least 1: a run with no timed stop proves nothing")
    owner = load("smoke_processes", SCRIPTS / "lib" / "ui-smoke-processes.py")
    evidence = args.evidence or Path(tempfile.mkdtemp(prefix="terminal-stop-"))
    evidence.mkdir(parents=True, exist_ok=True)
    results = []
    root = evidence / "unstopped_control"
    root.mkdir()
    results.append(attempt("unstopped_control", root, args, owner))
    for trial in range(args.trials):
        for case in CASES:
            root = evidence / f"{case}-{trial}"
            root.mkdir()
            results.append(attempt(case, root, args, owner) | {"trial": trial})
        for flag in ("", "--sigterm"):
            root = evidence / f"headless{flag}-{trial}"
            results.append(run_headless(flag, root, args) | {"trial": trial})
    (evidence / "result.json").write_text(json.dumps(results, indent=2) + "\n")
    outcome = report(results, args.binary_identity)
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(outcome, indent=2) + "\n")
    print(json.dumps({key: outcome[key] for key in ("result", "checks", "failure")}), flush=True)
    return 0 if outcome["result"] == "passed" else 1


def attempt(case, root, args, owner):
    try:
        result = run_trial(case, root, args, owner)
    except (ValueError, OSError, recovery.Unmeasured) as error:
        result = {"case": case, "failures": [f"unmeasured: {error}"]}
    print(json.dumps(result), flush=True)
    return result


if __name__ == "__main__":
    sys.exit(main())
