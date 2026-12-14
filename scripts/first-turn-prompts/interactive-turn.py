# /// script
# requires-python = ">=3.11"
# dependencies = ["pyte==0.8.2", "pillow==11.3.0"]
# ///
"""Capture one original cohort request through the actual IDE or terminal."""

import argparse
import codecs
from datetime import datetime, timezone
import importlib.util
import json
import os
from pathlib import Path
import subprocess


SCRIPTS = Path(__file__).resolve().parents[1]
# Alphanumeric characters of the reply's end that must reach the terminal cells.
REPLY_TAIL_CHARS = 400


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


terminal_owner = load("cohort_terminal", SCRIPTS / "terminal-crash-recovery.py")
process_owner = load("cohort_processes", SCRIPTS / "lib/ui-smoke-processes.py")


def canonical_view(harn, project, target, from_session=False):
    argv = [str(harn), "runs", "view"]
    if from_session:
        argv.extend(["--from-session", target, "--session-root", str(project)])
    else:
        argv.append(target)
    result = subprocess.run(argv + ["--json"], cwd=project, capture_output=True,
                            text=True, timeout=30)
    if result.returncode:
        raise ValueError("canonical run view is not readable yet")
    view = json.loads(result.stdout)
    if view.get("schema") != "harn.run_view.v1":
        raise ValueError("canonical run view has the wrong schema")
    return view


def configure(args, root, project):
    home = root / "burin-home"
    home.mkdir(exist_ok=False)
    config = {"agent": {"spendingLimits": {"maxCostUsd": 0.40}},
              "privacy": {"inferenceReach": "localOnly" if args.mock else "anyHosted",
                          "allowTrainingDiscounts": True}}
    if not args.mock:
        config["modelSelection"] = {"provider": "anthropic", "modelId": args.model,
                                    "preference": "user"}
    (home / "config.json").write_text(json.dumps(config))
    import hashlib
    now = datetime.now(timezone.utc).isoformat()
    (home / "workspace-trust.json").write_text(json.dumps({"version": 1, "entries": [{
        "id": "sha256:" + hashlib.sha256(str(project).encode()).hexdigest(),
        "path": str(project), "trustLevel": "trusted", "createdAt": now, "updatedAt": now,
    }]}))
    env = dict(os.environ, BURIN_HOME=str(home), BURIN_TUI_CONFIG_DIR=str(home),
               BURIN_SKIP_KEYCHAIN="1", HARN_PROJECT_ROOT=str(project),
               TERM="xterm-256color", BURIN_TUI_ACP_TRACE="1")
    if args.mock:
        env = terminal_owner.terminal_product_environment(
            project, home, args.mock, args.pipeline_root, args.harn)
        env["BURIN_TUI_CONFIG_DIR"] = str(home)
    if args.surface == "ide":
        env.update(BURIN_UI_AUTOMATION="1", BURIN_UI_TEST_PROJECT_PATH=str(project),
                   BURIN_UI_TEST_FILE_PATH=str(project / "README.md"),
                   BURIN_UI_TEST_STATE_PATH=str(root / "state.json"),
                   BURIN_UI_TEST_PROMPT=args.prompt, BURIN_UI_TEST_PROMPT_ON_PROJECT_OPEN="1",
                   BURIN_UI_TEST_STEER_PROMPT=args.steer,
                   BURIN_UI_TEST_APPROVAL_LOG=str(root / "approvals.log"))
    return env


def ide_turn(active, args, root, project, capture):
    def settled():
        try:
            state = json.loads((root / "state.json").read_text())
        except (OSError, ValueError):
            return None
        if state.get("promptSubmitted") is not True:
            return None
        if (state.get("conversationOwnerID") != state.get("submittedOwnerID")
                or not state.get("submittedOwnerID")
                or Path(state.get("rootPath") or "/").resolve() != project):
            raise terminal_owner.Refused("IDE snapshot belongs to another submission")
        if state.get("isProcessing") is True and state.get("harnTurnStarted") is True:
            capture["progress_observed"] = True
        # A routed turn records a planning run first; only the idle panel has ended the turn.
        if state.get("isProcessing") is not False:
            return None
        # An agent-lane turn runs in the Burin runtime and records no workflow run,
        # so read it by session, the same way the terminal cell does.
        sid = state.get("canonicalSessionID")
        path = state.get("runRecordPath")
        if sid:
            view = canonical_view(args.harn, project, sid, from_session=True)
            capture.update(session_id=sid)
        elif path:
            record = Path(path)
            if not record.is_absolute():
                record = project / record
            if not record.resolve().is_relative_to(project):
                raise terminal_owner.Refused("IDE run record is outside its fixture")
            view = canonical_view(args.harn, project, str(record))
            capture.update(run_record=str(record),
                           session_id=view["run"].get("session_id") or view["run"].get("run_id"))
        else:
            return None
        capture.update(view=view, error_notice=state.get("turnOutcomeNoticeVisible"),
                       visible_reply_observed=state.get("visibleAssistantReplyObserved") is True)
        return view if view["run"].get("status") in ("completed", "failed", "cancelled") else None
    return terminal_owner.wait_for(active, settled, args.timeout, "IDE canonical terminal")


def tui_turn(active, args, root, project, capture):
    presentation = load("cohort_presentation", SCRIPTS / "capture-tui-smoke.py")
    screen = presentation.pyte.HistoryScreen(100, 30, history=5000)
    stream = presentation.pyte.Stream(screen)
    decoder = codecs.getincrementaldecoder("utf-8")("replace")
    fed = 0

    def frames():
        notes = root / "burin-home" / "runtime-notes.log"
        text = notes.read_text(errors="replace") if notes.exists() else ""
        text += Path(active.stderr.name).read_text(errors="replace")
        return terminal_owner.trace_frames(text)

    _, created = terminal_owner.wait_for(
        active, lambda: terminal_owner.response_for(frames(), "session/new"), args.timeout, "session creation")
    sid = created.get("sessionId")
    if not isinstance(sid, str) or not sid:
        raise terminal_owner.Refused("created session has no identity")
    capture["session_id"] = sid
    terminal_owner.wait_for_terminal_input(active, args.timeout)
    active.send(args.prompt + "\r")
    request = terminal_owner.wait_for(
        active, lambda: terminal_owner.request_for(frames(), "session/prompt"), args.timeout, "submitted prompt")
    if request.get("params", {}).get("sessionId") != sid:
        raise terminal_owner.Refused("prompt belongs to another session")
    request_id = request["id"]
    steered = False

    def settled():
        nonlocal fed, steered
        stream.feed(decoder.decode(active.captured[fed:]))
        fed = len(active.captured)
        observed = frames()
        activity = any(
            event["direction"] == "inbound" and event["frame"].get("method") == "session/update"
            and event["frame"].get("params", {}).get("sessionId") == sid
            and event["frame"].get("params", {}).get("update", {}).get("sessionUpdate")
                in ("tool_call", "tool_call_update", "agent_message_chunk", "progress")
            for event in observed)
        try:
            terminal_owner.response_for(observed, "session/prompt", request_id)
        except terminal_owner.Refused:
            raise
        except ValueError:
            if activity and fed > 0:
                capture["progress_observed"] = True
                if args.steer and not steered:
                    active.send(args.steer + "\r")
                    steered = True
            return None
        try:
            terminal = terminal_owner.resumed_terminal(observed, sid, request_id)
        except ValueError as error:
            raise terminal_owner.Refused(str(error)) from error
        if args.steer and not steered:
            raise terminal_owner.Refused("turn ended before the required mid-run steer")
        capture["terminal"] = terminal
        view = canonical_view(args.harn, project, sid, from_session=True)
        text = view.get("visible_text")
        if not isinstance(text, str) or not text.strip():
            raise ValueError("canonical reply is not published yet")
        visible = presentation.screen_text(screen, include_history=True)
        normalize = lambda value: "".join(char.lower() for char in value if char.isalnum())
        # The TUI redraws its own transcript viewport rather than scrolling the
        # terminal, so a reply taller than the window never sits in the cells at
        # once. Its end does: the view follows the tail as the reply lands.
        # A code block renders with a language label and line-number gutter, so
        # match the prose after the last fence when there is any.
        tail = normalize(text.rsplit("```", 1)[-1]) or normalize(text)
        if not tail or tail[-REPLY_TAIL_CHARS:] not in normalize(visible):
            raise ValueError("published reply has not reached the terminal cells")
        (root / "visible.txt").write_text(visible)
        capture.update(view=view, visible_reply_observed=True, error_notice=False, steer_sent=steered)
        return view
    return terminal_owner.wait_for(active, settled, args.timeout, "TUI canonical terminal and visible reply")


def run(args):
    root = args.run_dir.resolve(strict=True)
    project = (root / "project").resolve(strict=True)
    if (root / "capture.json").exists():
        raise ValueError("capture already exists; use regrade or a fresh run directory")
    if not terminal_owner.native_terminal_binary(args.binary):
        raise ValueError("the cohort requires an actual installed native product")
    env = configure(args, root, project)
    capture = {"surface": args.surface, "project": str(project), "prompt": args.prompt,
               "outcome": "unmeasured", "progress_observed": False,
               "visible_reply_observed": False, "error_notice": True}
    active = None
    try:
        argv = [str(args.binary.resolve())]
        if args.surface == "tui":
            argv.append(str(project))
        else:
            # A new user has Debug mode off; never inherit this Mac's setting.
            argv.extend(["-ApplePersistenceIgnoreState", "YES", "-burin_debugMode", "NO"])
        active = terminal_owner.Terminal(argv, env, root, args.surface, process_owner)
        if args.surface == "ide":
            view = ide_turn(active, args, root, project, capture)
        else:
            view = tui_turn(active, args, root, project, capture)
        if view["run"].get("status") != "completed":
            raise terminal_owner.Refused("canonical run did not complete successfully")
        capture["outcome"] = "completed"
    except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
        capture["error"] = str(error)
        capture["outcome"] = "failed"
    finally:
        if active is not None:
            try:
                active.close()
            except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
                capture["outcome"] = "failed"
                capture["cleanup_error"] = str(error)
            try:
                capture["cleanup"] = json.loads(active.cleanup.read_text())
            except (OSError, ValueError):
                capture["cleanup"] = {"state": "unmeasured", "pending": None}
        (root / "capture.json").write_text(json.dumps(capture, indent=2) + "\n")
    return capture


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--surface", choices=("ide", "tui"), required=True)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--harn", type=Path, required=True)
    parser.add_argument("--run-dir", type=Path, required=True)
    parser.add_argument("--prompt", required=True)
    parser.add_argument("--steer", default="")
    parser.add_argument("--model", required=True)
    parser.add_argument("--timeout", type=float, default=600)
    parser.add_argument("--mock", type=Path)
    parser.add_argument("--pipeline-root", type=Path)
    result = run(parser.parse_args())
    print(json.dumps({"outcome": result["outcome"], "error": result.get("error")}))
    raise SystemExit(0 if result["outcome"] == "completed" else 1)
