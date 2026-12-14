#!/usr/bin/env python3
"""Fail the provider in the installed terminal and read what a person sees, without provider calls.

Every model request goes to a loopback server this script owns, with a fake key. It answers with
the bodies the real providers send, or not at all. The verdict comes from the screen and the clock.
"""

import argparse
import hashlib
import http.server
import importlib.util
import json
from pathlib import Path
import re
import socket
import sys
import tempfile
import threading
import time

SCRIPTS = Path(__file__).resolve().parent
ALLOW = "\x19"
REPLY = "RECOVERED-AND-READY"
KEY = "fake-loopback-fixture-key"
# A person must see the turn end within this. Retries for a rate limit are inside it. Three minutes,
# plus the 52 s longer a provider on a loopback address gives the intent classifier than a hosted one.
# Macs have no loopback address that reads as hosted.
SETTLE_LIMIT_SECONDS = 240
# Once the provider is back, saying it again must work within this.
RECOVERY_LIMIT_SECONDS = 60
ANTHROPIC, OPENAI = ("anthropic", "claude-haiku-5-5"), ("openai", "gpt-5.5-mini")
CREDIT_ANTHROPIC = {"type": "error", "error": {"type": "invalid_request_error", "message":
                    "Your credit balance is too low to access the Anthropic API. "
                    "Please go to Plans & Billing to upgrade or purchase credits."}}
QUOTA_OPENAI = {"error": {"message": "You exceeded your current quota, please check your plan and billing details.",
                          "type": "insufficient_quota", "param": None, "code": "insufficient_quota"}}
RATE_ANTHROPIC = {"type": "error", "error": {"type": "rate_limit_error", "message":
                  "This request would exceed your organization's rate limit of 50 requests per minute."}}
OVERLOADED = {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}
# `words` must all be on screen, ignoring case: what happened and what to do next.
CASES = {
    "out_of_credit_anthropic": {"route": ANTHROPIC, "status": 400, "body": CREDIT_ANTHROPIC,
                                "words": ["credit", "/model"]},
    "out_of_credit_openai": {"route": OPENAI, "status": 429, "body": QUOTA_OPENAI, "words": ["credit", "/model"]},
    "rate_limited": {"route": ANTHROPIC, "status": 429, "body": RATE_ANTHROPIC, "headers": {"retry-after": "1"},
                     "words": ["rate", "/model"]},
    "overloaded": {"route": ANTHROPIC, "status": 529, "body": OVERLOADED, "words": ["unavailable", "/model"]},
    "never_answers": {"route": ANTHROPIC, "silent": True, "words": ["/model"]},
    "stalls_mid_answer": {"route": ANTHROPIC, "stalls": True, "words": ["/model"]},
    "content_policy": {"route": ANTHROPIC, "status": 400,
                       "body": {"type": "error", "error": {"type": "invalid_request_error",
                                "code": "content_policy_violation", "message": "Blocked by content policy."}},
                       "words": ["content policy", "/model"], "terminal_class": "provider_content_policy",
                       "error_kind": "terminal", "error_reason": "content_policy", "no_retry": True},
    "authentication": {"route": ANTHROPIC, "status": 401,
                       "body": {"type": "error", "error": {"type": "authentication_error", "message": "Invalid API key."}},
                       "words": ["key", "/model"], "terminal_class": "provider_misconfigured",
                       "error_kind": "terminal", "error_reason": "auth_failure", "no_retry": True},
    "transport_reset": {"route": ANTHROPIC, "reset": True,
                        "words": ["unavailable", "/model"], "terminal_class": "provider_unavailable",
                        "error_kind": "transient", "error_reason": "network_error"},
}
# Provider vocabulary and machine text a person should never have to read.
RAW = re.compile(r'\{"|"type"|invalid_request_error|insufficient_quota|rate_limit_error|overloaded_error'
                 r"|Traceback|Thrown:|llm_call|harn\.|HTTP \d{3}|\.harn:\d|completion checks", re.I)


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


recovery = load("terminal_crash_recovery", SCRIPTS / "terminal-crash-recovery.py")


class Screen:
    """The cells a person sees. The app repaints only what changed, so the byte stream alone misreads."""

    TOKEN = re.compile(rb"\x1b\[([0-9;?]*)([ -/]*[@-~])|\x1b[\]P_][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b.|([\r\n\x08])|([\x00-\x1f])")

    def __init__(self, rows=30, columns=100):
        self.rows, self.columns = rows, columns
        self.cells = [[" "] * columns for _ in range(rows)]
        self.row = self.column = 0

    def text(self):
        return "\n".join("".join(row).rstrip() for row in self.cells)

    def feed(self, data):
        position = 0
        for match in self.TOKEN.finditer(data):
            self.write(data[position:match.start()])
            position = match.end()
            if match.group(2):
                self.control(match.group(1).decode(), match.group(2).decode())
            elif match.group(3) == b"\r":
                self.column = 0
            elif match.group(3) == b"\n":
                self.row = min(self.row + 1, self.rows - 1)
            elif match.group(3) == b"\x08":
                self.column = max(self.column - 1, 0)
        self.write(data[position:])

    def write(self, data):
        for character in data.decode(errors="replace"):
            if self.column < self.columns:
                self.cells[self.row][self.column] = character
            self.column = min(self.column + 1, self.columns)

    def control(self, parameters, final):
        values = [int(part) if part.isdigit() else 0 for part in parameters.split(";")]
        first = values[0] if values else 0
        if final in "Hf":
            self.row = min(max(first, 1) - 1, self.rows - 1)
            self.column = min(max(values[1] if len(values) > 1 else 1, 1) - 1, self.columns - 1)
        elif final == "A":
            self.row = max(self.row - max(first, 1), 0)
        elif final == "B":
            self.row = min(self.row + max(first, 1), self.rows - 1)
        elif final == "C":
            self.column = min(self.column + max(first, 1), self.columns - 1)
        elif final == "D":
            self.column = max(self.column - max(first, 1), 0)
        elif final == "G":
            self.column = min(max(first, 1) - 1, self.columns - 1)
        elif final == "J" and first == 2:
            self.cells = [[" "] * self.columns for _ in range(self.rows)]
        elif final == "J" and first == 0:
            self.cells[self.row][self.column:] = [" "] * (self.columns - self.column)
            for row in range(self.row + 1, self.rows):
                self.cells[row] = [" "] * self.columns
        elif final == "K":
            start, end = {0: (self.column, self.columns), 1: (0, self.column + 1)}.get(first, (0, self.columns))
            self.cells[self.row][start:end] = [" "] * (end - start)


def seen(terminal, offset=0):
    screen = Screen()
    screen.feed(bytes(terminal.captured[offset:]))
    return screen.text()


class Provider:
    """Loopback only. It fails as the case says until told to heal, then answers as the provider would."""

    def __init__(self, case):
        self.case, self.requests, self.healed, self.release = case, [], False, threading.Event()
        owner = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("content-length", 0))
                body = json.loads(self.rfile.read(length) or b"{}")
                owner.requests.append({"path": self.path, "healed": owner.healed, "at": time.monotonic(),
                                       "stream": body.get("stream"), "system": str(body.get("system"))[:80],
                                       "system_sha256": system_fingerprint(body)})
                try:
                    owner.answer(self, body)
                except (BrokenPipeError, ConnectionResetError):
                    pass

            def log_message(self, *_):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def answer(self, handler, body):
        if handler.path.endswith("/count_tokens"):
            return self.send_json(handler, 200, {"input_tokens": 10})
        if self.healed:
            return self.send_reply(handler, body)
        if self.case.get("reset"):
            handler.connection.shutdown(socket.SHUT_RDWR)
            return None
        if self.case.get("silent"):
            self.release.wait(600)
            return None
        if self.case.get("stalls"):
            handler.send_response(200)
            handler.send_header("content-type", "text/event-stream")
            handler.end_headers()
            handler.wfile.write(self.anthropic_events("Starting")[0])
            handler.wfile.flush()
            self.release.wait(600)
            return None
        return self.send_json(handler, self.case["status"], self.case["body"], self.case.get("headers", {}))

    def send_json(self, handler, status, body, headers=None):
        data = json.dumps(body).encode()
        handler.send_response(status)
        handler.send_header("content-type", "application/json")
        handler.send_header("content-length", str(len(data)))
        for name, value in (headers or {}).items():
            handler.send_header(name, value)
        handler.end_headers()
        handler.wfile.write(data)

    def anthropic_events(self, text):
        def event(name, data):
            return f"event: {name}\ndata: {json.dumps(data | {'type': name})}\n\n".encode()
        usage = {"input_tokens": 10, "output_tokens": 5}
        return [event("message_start", {"message": {"id": "msg_fixture", "type": "message", "role": "assistant",
                                                     "content": [], "model": "fixture", "stop_reason": None,
                                                     "usage": usage}})
                + event("content_block_start", {"index": 0, "content_block": {"type": "text", "text": ""}})
                + event("content_block_delta", {"index": 0, "delta": {"type": "text_delta", "text": text}}),
                event("content_block_stop", {"index": 0})
                + event("message_delta", {"delta": {"stop_reason": "end_turn"}, "usage": usage})
                + event("message_stop", {})]

    def send_reply(self, handler, body):
        text = f"{REPLY}"
        streaming = body.get("stream") is True
        if self.case["route"][0] == "anthropic":
            if not streaming:
                return self.send_json(handler, 200, {
                    "id": "msg_fixture", "type": "message", "role": "assistant", "model": "fixture",
                    "content": [{"type": "text", "text": text}], "stop_reason": "end_turn",
                    "usage": {"input_tokens": 10, "output_tokens": 5}})
            data = b"".join(self.anthropic_events(text))
        else:
            if not streaming:
                return self.send_json(handler, 200, {
                    "id": "fixture", "object": "chat.completion", "model": "fixture",
                    "choices": [{"index": 0, "finish_reason": "stop",
                                 "message": {"role": "assistant", "content": text}}],
                    "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15}})
            chunk = {"id": "fixture", "object": "chat.completion.chunk", "model": "fixture",
                     "choices": [{"index": 0, "delta": {"role": "assistant", "content": text}, "finish_reason": None}]}
            done = chunk | {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                            "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15}}
            data = f"data: {json.dumps(chunk)}\n\ndata: {json.dumps(done)}\n\ndata: [DONE]\n\n".encode()
        handler.send_response(200)
        handler.send_header("content-type", "text/event-stream")
        handler.send_header("content-length", str(len(data)))
        handler.end_headers()
        handler.wfile.write(data)
        return None

    def close(self):
        self.release.set()
        self.server.shutdown()
        self.server.server_close()


def provider_config(path, provider, port):
    suffix = "/v1"
    path.write_text(f'[providers.{provider}]\nbase_url = "http://127.0.0.1:{port}{suffix}"\n'
                    f'[providers.{provider}.data_controls]\ntraining_default = "does_not_train"\n'
                    'retention_default = "retained"\ncontrol_scope = "none"\nchecked_on = "2026-11-04"\nsources = []\n'
                    'note = "Owned loopback fixture; synthetic requests stay in memory."\n')


def terminal_environment(project, home, config, route, args):
    env = recovery.terminal_product_environment(project, home, project / "unused-replay.jsonl", args.pipeline_root,
                                                args.harn_binary, args.harn_cache_dir)
    del env["BURIN_LLM_MOCK_PATH"]
    provider, model = route
    # A fake key, so a request that escaped the loopback could do nothing.
    env.update(HARN_LLM_PROVIDER=provider, HARN_LLM_MODEL=model, HARN_PROVIDERS_CONFIG=str(config),
               HARN_HOST_PROVIDERS_CONFIG=str(config), BURIN_LOCALE="en")
    env[{"anthropic": "ANTHROPIC_API_KEY", "openai": "OPENAI_API_KEY"}[provider]] = KEY
    return env


def judge_screen(text, words):
    """What a person reads: nothing raw, and every word that says what happened and what to do."""
    failures = []
    raw = RAW.search(text)
    if raw:
        failures.append(f"raw machine text on screen: {raw.group()}")
    missing = [word for word in words if word.lower() not in text.lower()]
    if missing:
        failures.append(f"the screen does not say {missing}")
    return failures


def system_fingerprint(body):
    if not isinstance(body, dict):
        return None
    system = body.get("system")
    if system is None:
        system = [message.get("content") for message in body.get("messages", [])
                  if message.get("role") in ("system", "developer")]
    return hashlib.sha256(json.dumps(system, sort_keys=True).encode()).hexdigest() if system else None


def refusal_retry_failures(requests):
    if not isinstance(requests, list) or not requests:
        return ["unmeasured: refusal request census is empty or missing"]
    fingerprints = []
    for request in requests:
        fingerprint = request.get("system_sha256") if isinstance(request, dict) else None
        if (not isinstance(fingerprint, str) or re.fullmatch(r"[0-9a-f]{64}", fingerprint) is None
                or request.get("healed") is not False):
            return ["unmeasured: refusal request identity or phase is missing"]
        fingerprints.append(fingerprint)
    repeats = len(fingerprints) - len(set(fingerprints))
    return [f"the refused route was retried {repeats} times for the same caller"] if repeats else []


def object_at(value, *keys):
    for key in keys:
        if not isinstance(value, dict):
            return None
        value = value.get(key)
    return value if isinstance(value, dict) else None


def provider_classification(reply, frames):
    terminal = object_at(reply, "result", "_meta", "harn", "terminal")
    if not isinstance(frames, list) or not frames:
        raise recovery.Unmeasured("provider event census is empty or missing")
    errors = []
    for event in frames:
        if not isinstance(event, dict):
            raise recovery.Unmeasured("provider event identity is malformed")
        if event.get("direction") != "inbound":
            continue
        params = object_at(event, "frame", "params")
        if params is None:
            continue
        info = params.get("iterationInfo")
        if params.get("kind") == "iteration_end" and not isinstance(info, dict):
            raise recovery.Unmeasured("provider iteration outcome is malformed")
        error = info.get("provider_error") if isinstance(info, dict) else None
        if error is not None:
            if params.get("kind") != "iteration_end" or not isinstance(error, dict):
                raise recovery.Unmeasured("provider error event is malformed")
            errors.append(error)
    if (terminal is None or terminal.get("kind") != "provider_error" or not isinstance(terminal.get("terminalClass"), str)
            or not terminal["terminalClass"] or len(errors) != 1
            or not all(isinstance(errors[0].get(key), str) and errors[0][key] for key in ("kind", "reason"))):
        raise recovery.Unmeasured("provider classification or its terminal census is incomplete")
    return {"terminal_class": terminal["terminalClass"], "error_kind": errors[0]["kind"],
            "error_reason": errors[0]["reason"]}


def within(terminal, check, limit, stage):
    """Whether the check came true in time. An app that exited still raises, as a blind spot."""
    try:
        recovery.wait_for(terminal, check, limit, stage)
        return True
    except ValueError as error:
        if str(error).startswith("deadline at"):
            return False
        raise


def run_trial(name, root, args, owner, result):
    case = CASES[name]
    project, home = root / "project", root / "home"
    project.mkdir()
    home.mkdir()
    canary = root / "scan-canary"
    canary.write_text(KEY)
    scan_reached = recovery.files_holding_value(root, KEY) == ["scan-canary"]
    canary.unlink()
    if not scan_reached:
        raise recovery.Unmeasured("the diagnostic scan did not find a planted key")
    (home / "config.json").write_text(json.dumps(
        {"privacy": {"inferenceReach": "anyHosted", "allowTrainingDiscounts": False}}) + "\n")
    provider = Provider(case)
    config = home / "fixture-providers.toml"
    provider_config(config, case["route"][0], provider.port)
    env = terminal_environment(project, home, config, case["route"], args)
    terminal = recovery.Terminal([str(args.binary.resolve()), str(project)], env, root, "terminal", owner)

    def frames():
        notes = home / "runtime-notes.log"
        text = notes.read_text(errors="replace") if notes.exists() else ""
        text += Path(terminal.stderr.name).read_text(errors="replace")
        return recovery.trace_frames(text)

    def prompt_answers():
        requests = [event["frame"]["id"] for event in frames() if event["direction"] == "outbound"
                    and event["frame"].get("method") == "session/prompt"]
        answers = {event["frame"]["id"]: event["frame"] for event in frames() if event["direction"] == "inbound"
                   and event["frame"].get("id") in requests and "method" not in event["frame"]}
        return [answers[request] for request in requests if request in answers]

    start = time.monotonic()
    try:
        recovery.wait_for(terminal, lambda: b"Trust the authors of this folder" in terminal.captured
                          or "Trust this folder" in seen(terminal), args.timeout, "workspace trust")
        terminal.send(ALLOW)
        recovery.wait_for(terminal, lambda: recovery.response_for(frames(), "session/new"), args.timeout, "new session")
        recovery.wait_for_terminal_input(terminal, args.timeout)
        start = time.monotonic()
        terminal.send("Reply with the word ready.\r")
        # A turn still running at the limit is the defect this flow measures, not a blind spot.
        failures = []
        if within(terminal, prompt_answers, SETTLE_LIMIT_SECONDS, "the turn ending"):
            result["settle_seconds"] = round(time.monotonic() - start, 1)
            # The screen settles just after the reply frame.
            time.sleep(1)
            terminal.drain_output()
            result["screen"] = seen(terminal)
            failures += judge_screen(result["screen"], case["words"])
            if "terminal_class" in case:
                result["classification"] = provider_classification(prompt_answers()[0], frames())
                for key, observed in result["classification"].items():
                    if observed != case[key]:
                        failures.append(f"{key} was {observed}, expected {case[key]}")
            result["refusal_requests"] = list(provider.requests)
            if case.get("no_retry"):
                failures += refusal_retry_failures(result["refusal_requests"])
            # Recovery: the provider is back, and the person only says it again.
            provider.healed = True
            provider.release.set()
            retried = time.monotonic()
            terminal.send("Reply with the word ready.\r")
            if within(terminal, lambda: len(prompt_answers()) > 1, RECOVERY_LIMIT_SECONDS, "the retried turn"):
                result["recovery_seconds"] = round(time.monotonic() - retried, 1)
                time.sleep(1)
                terminal.drain_output()
                stop = recovery.object_result(prompt_answers()[1]).get("stopReason")
                if stop != "end_turn" or REPLY not in seen(terminal):
                    failures.append(f"retrying did not recover: stop {stop}")
            else:
                failures.append(f"the retried turn had not ended after {RECOVERY_LIMIT_SECONDS} s")
        else:
            result["screen"] = seen(terminal)
            failures.append(f"the turn had not ended after {SETTLE_LIMIT_SECONDS} s")
    finally:
        result["provider_log"] = [request | {"at": round(request["at"] - start, 1)} for request in provider.requests]
        try:
            result["teardown"] = terminal.close()
        finally:
            provider.close()
    failures += recovery.recorded_teardown_failures(result.get("teardown"))
    result["files_holding_key"] = recovery.files_holding_value(root, KEY)
    if result["files_holding_key"]:
        failures.append(f"the fixture key was written to {result['files_holding_key']}")
    if not provider.requests:
        failures.append("unmeasured: no request reached the loopback provider")
    result["failures"] = failures


def judge_controls():
    """The screen judge must refuse a raw error and a silent screen, or a pass from it proves nothing."""
    raw = json.dumps(CREDIT_ANTHROPIC)
    return [name for name, refused in (("raw_error", judge_screen(raw + " /model credit", ["credit"])),
                                       ("silent_screen", judge_screen("Working...", ["credit"]))) if not refused]


def attempt(name, root, args, owner):
    result = {"case": name}
    try:
        run_trial(name, root, args, owner, result)
    except (ValueError, OSError, recovery.Unmeasured) as error:
        result["failures"] = [f"unmeasured: {error}"]
    print(json.dumps({key: value for key, value in result.items() if key != "screen"}), flush=True)
    return result


def report(results, blind, binary_identity, expected_cases):
    census, issues, rows = recovery.product_case_census(results, expected_cases)
    failures = [f"{row['case']}: {problem}" for row in rows for problem in row["failures"]] + issues
    if blind:
        failures.append(f"unmeasured: this check accepted {', '.join(blind)}")
    unmeasured = any("unmeasured" in problem for problem in failures)
    status = "unmeasured" if unmeasured else "failed" if failures else "passed"
    checks = [f"on {binary_identity}: {row['case']} ended in {row['settle_seconds']} s with plain words and a next step, "
              f"and saying it again worked in {row['recovery_seconds']} s once the provider was back"
              for row in rows if not row["failures"]]
    return {"result": status, "checks": checks, "failure": "" if status == "passed" else "; ".join(failures)[:800],
            **census, "binary": binary_identity, "trials": results}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--evidence", type=Path)
    parser.add_argument("--report", type=Path, help="Write the launch flow result here")
    parser.add_argument("--binary-identity", default="an unnamed build")
    parser.add_argument("--pipeline-root", type=Path)
    parser.add_argument("--harn-binary", type=Path)
    parser.add_argument("--harn-cache-dir", type=Path)
    parser.add_argument("--case", action="append", choices=sorted(CASES))
    parser.add_argument("--timeout", type=float, default=60)
    args = parser.parse_args()
    selected_cases = args.case or list(CASES)
    if len(selected_cases) != len(set(selected_cases)):
        parser.error("a product case may be selected only once")
    owner = load("smoke_processes", SCRIPTS / "lib" / "ui-smoke-processes.py")
    evidence = (args.evidence or Path(tempfile.mkdtemp(prefix="terminal-provider-failure-"))).resolve()
    evidence.mkdir(parents=True, exist_ok=True)
    results = []
    for name in selected_cases:
        root = evidence / name
        root.mkdir()
        results.append(attempt(name, root, args, owner))
    outcome = report(results, judge_controls(), args.binary_identity, selected_cases)
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(outcome, indent=2) + "\n")
    print(json.dumps({key: outcome[key] for key in ("result", "checks", "failure", "observed_cases",
                                                   "pending_cases", "failing_cases")}), flush=True)
    return 0 if outcome["result"] == "passed" else 1


if __name__ == "__main__":
    sys.exit(main())
