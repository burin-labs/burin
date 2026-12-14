#!/usr/bin/env python3
"""Walk a first run in the installed terminal with a person's own key, against a provider this script owns.

The key is fake and the provider is a loopback server, so this spends nothing and no key leaves the machine.
"""

import argparse
import hashlib
import http.server
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import time

SCRIPTS = Path(__file__).resolve().parent
ENTER, UP = "\r", "\x1b[A"
HOLD_SECONDS = 5
DRAW_SECONDS = 5
REPLY_DELAY_SECONDS = 1
KEY = "sk-fake-first-run-control-0123456789"
REPLACEMENT_KEY = "sk-fake-first-run-replacement-only"
REPLY = "PROVIDER-REPLY-MARKER"
CARD_QUESTION = b"Where should model requests"
MODEL_CARD = b"Local model unavailable"
NO_LOCAL_MODEL = "can't answer until a local model is running"
KEY_REJECTED = "Groq rejected your API key"
# Each case names the keys that answer the privacy card. The default row keeps requests on this device.
# A person who types during the reconnect presses Enter once: it reaches the model card, whose
# default must answer, and the message still goes out. Nobody presses again.
CASES = {
    "online_after_consent": {"card_keys": [UP, ENTER], "reach": "anyHosted", "reaches_provider": True,
                             "says": REPLY, "types_ahead": True},
    "device_only_by_default": {"card_keys": [ENTER], "reach": "localOnly", "reaches_provider": False,
                               "says": NO_LOCAL_MODEL},
    "wrong_key_named": {"card_keys": [UP, ENTER], "reach": "anyHosted", "reaches_provider": True,
                        "rejects_key": True, "says": KEY_REJECTED, "repair_command": "/keys set groq"},
    "environment_key_repair": {"card_keys": [UP, ENTER], "reach": "anyHosted", "reaches_provider": True,
                               "rejects_key": True, "says": KEY_REJECTED, "repair_command": "/keys set groq",
                               "repair_environment_key": True},
}


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


recovery = load("terminal_crash_recovery", SCRIPTS / "terminal-crash-recovery.py")


class Provider:
    """An OpenAI-shaped loopback server that records who called it and with which key."""

    def __init__(self, rejects_key=False, inventory_only=False):
        requests = self.requests = []
        inventory = self.inventory_requests = []

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_POST(self):
                self.rfile.read(int(self.headers.get("content-length", 0)))
                if inventory_only:
                    path = self.path.split("?", 1)[0]
                    known = path in ("/api/chat", "/api/show", "/api/generate", "/v1/chat/completions", "/v1/completions")
                    inventory.append({"method": "POST", "path": path,
                                      "kind": "unavailable_model" if known else "unexpected",
                                      "served_models": 0,
                                      "credential_seen": self.headers.get("authorization") is not None})
                    payload = json.dumps({"error": "model 'fixture-missing' not found"}).encode()
                    self.send_response(404 if known else 400)
                    self.send_header("content-type", "application/json")
                    self.send_header("content-length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                    return
                requests.append({"path": self.path, "key_matches": self.headers.get("authorization") == f"Bearer {KEY}"})
                # Held open so the connection census can see this call: that is its positive control.
                time.sleep(REPLY_DELAY_SECONDS)
                if rejects_key:
                    refusal = json.dumps({"error": {"message": "Incorrect API key provided.", "type": "invalid_request_error",
                                                    "code": "invalid_api_key"}}).encode()
                    self.send_response(401)
                    self.send_header("content-type", "application/json")
                    self.send_header("content-length", str(len(refusal)))
                    self.end_headers()
                    self.wfile.write(refusal)
                    return
                delta = {"role": "assistant", "content": f"{REPLY} <done>##DONE##</done>"}
                chunk = {"id": "c", "object": "chat.completion.chunk",
                         "choices": [{"index": 0, "delta": delta, "finish_reason": "stop"}]}
                payload = f"data: {json.dumps(chunk)}\n\ndata: [DONE]\n\n".encode()
                self.send_response(200)
                self.send_header("content-type", "text/event-stream")
                self.send_header("content-length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def do_GET(self):
                if not inventory_only:
                    return self.do_POST()
                path = self.path.split("?", 1)[0]
                if path in ("/v1/models", "/models"):
                    kind, value = "models", {"object": "list", "data": []}
                elif path in ("/api/tags", "/api/ps"):
                    kind, value = "models", {"models": []}
                elif path == "/health":
                    kind, value = "health", {"status": "ok"}
                else:
                    kind, value = "unexpected", {"error": "Unknown local inventory request"}
                inventory.append({"method": "GET", "path": path, "kind": kind,
                                  "served_models": 0 if kind == "models" else None,
                                  "credential_seen": self.headers.get("authorization") is not None})
                payload = json.dumps(value).encode()
                self.send_response(200 if kind != "unexpected" else 404)
                self.send_header("content-type", "application/json")
                self.send_header("content-length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def log_message(self, *_):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def process_tree(root_pid):
    tree, pending = [], [root_pid]
    while pending:
        pid = pending.pop()
        tree.append(pid)
        children = subprocess.run(["pgrep", "-P", str(pid)], capture_output=True, text=True, check=False).stdout
        pending += [int(child) for child in children.split()]
    return tree


def open_connections(root_pid):
    """TCP connections the app's whole process tree holds now, read from the operating system."""
    pids = ",".join(map(str, process_tree(root_pid)))
    listing = subprocess.run(["lsof", "-nP", "-iTCP", "-a", "-p", pids], capture_output=True, text=True, check=False).stdout
    return [line.split()[8] for line in listing.splitlines()[1:]
            if "(ESTABLISHED)" in line or "(SYN_SENT)" in line]


def files_holding_key(root):
    return recovery.files_holding_value(root, KEY)


def prove_the_scan_finds_a_key(root):
    canary = root / "scan-canary"
    canary.write_text(KEY)
    found = files_holding_key(root) == ["scan-canary"]
    canary.unlink()
    if not found:
        raise recovery.Unmeasured("the file scan did not find a planted key")


def product_environment(project, home, provider, config):
    return {"PATH": os.defpath, "HOME": str(home), "BURIN_HOME": str(home), "TERM": "xterm-256color",
            "HARN_PROJECT_ROOT": str(project), "BURIN_SKIP_KEYCHAIN": "1", "HARN_SECRET_PROVIDERS": "env",
            "BURIN_CACHE_DISABLE": "1", "BURIN_TUI_ACP_TRACE": "1", "GROQ_API_KEY": KEY,
            "GROQ_BASE_URL": f"http://127.0.0.1:{provider.port}/v1", "HARN_HOST_PROVIDERS_CONFIG": str(config)}


def write_provider_facts(path, provider):
    # The privacy gate refuses a provider whose address changed unless these facts are stated.
    path.write_text(
        f'[providers.groq]\nbase_url = "http://127.0.0.1:{provider.port}/v1"\nbase_url_env = "GROQ_BASE_URL"\n'
        'auth_env = "GROQ_API_KEY"\n[providers.groq.data_controls]\ncontrol_scope = "none"\n'
        'retention_default = "unspecified"\ntraining_default = "does_not_train"\nchecked_on = "2026-11-04"\n'
        'sources = []\nnote = "The loopback fixture does not train on requests."\n')


def controlled_local_catalog(source, target, port):
    raw = source.read_bytes()
    catalog = json.loads(raw)
    providers = catalog.get("providers") if isinstance(catalog, dict) else None
    if not isinstance(providers, list) or not providers:
        raise recovery.Unmeasured("the matching provider catalog has no provider census")
    names, identities, environment = [], [], {}
    for provider in providers:
        if (not isinstance(provider, dict) or not isinstance(provider.get("id"), str) or not provider["id"]
                or provider.get("classification") not in ("local", "hosted")):
            raise recovery.Unmeasured("the matching provider classification is incomplete")
        identities.append(provider["id"])
        if provider["classification"] != "local":
            continue
        endpoint = provider.get("endpoint")
        variable = endpoint.get("base_url_env") if isinstance(endpoint, dict) else None
        if not isinstance(variable, str) or re.fullmatch(r"[A-Z_][A-Z0-9_]*", variable) is None:
            raise recovery.Unmeasured("a local provider has no measured endpoint authority")
        endpoint["base_url"] = f"http://127.0.0.1:{port}"
        environment[variable] = endpoint["base_url"]
        names.append(provider["id"])
    if not names or len(identities) != len(set(identities)):
        raise recovery.Unmeasured("the local provider census is empty or duplicated")
    target.write_text(json.dumps(catalog, indent=2) + "\n")
    return environment, {"source_sha256": hashlib.sha256(raw).hexdigest(), "providers": names,
                         "controlled_sha256": hashlib.sha256(target.read_bytes()).hexdigest()}


def inventory_failures(requests):
    if (not isinstance(requests, list) or not requests
            or not all(isinstance(row, dict) and row.get("kind") in ("models", "health", "unavailable_model", "unexpected") for row in requests)):
        return ["unmeasured: the local inventory request census is missing or malformed"]
    if any(row["kind"] == "unexpected" or row.get("credential_seen") is True for row in requests):
        return ["the local inventory received unexpected requests or credentials"]
    models = [row for row in requests if row["kind"] == "models"]
    counts = [row for row in requests if row["kind"] in ("models", "unavailable_model")]
    if (not models or not all(type(row.get("served_models")) is int for row in counts)
            or not all(type(row.get("credential_seen")) is bool for row in requests)):
        return ["unmeasured: the product did not read a measured empty local inventory"]
    return ["the controlled local inventory unexpectedly served models"] if any(row["served_models"] != 0 for row in counts) else []


def plain(terminal):
    """What the screen says: the renderer splits words with cursor moves."""
    return re.sub(rb"\x1b\[[0-9;?]*[ -/]*[@-~]", b" ", bytes(terminal.captured))


def says(terminal, words):
    """Whether the screen shows these words, however the renderer split and wrapped them."""
    squeezed = re.sub(rb"[\s\x00-\x1f]+", b"", plain(terminal))
    return re.sub(rb"\s+", b"", words.encode()) in squeezed


def turn_ended(frames, after):
    return next((recovery.object_result(event["frame"])["stopReason"] for event in frames[after:]
                 if event["direction"] == "inbound" and recovery.object_result(event["frame"]).get("stopReason")), None)


def run_trial(case, root, args, owner):
    spec = CASES[case]
    project, home = root / "project", root / "home"
    project.mkdir()
    home.mkdir()
    prove_the_scan_finds_a_key(root)
    provider, inventory, terminal = None, None, None

    def frames():
        notes = home / "runtime-notes.log"
        text = notes.read_text(errors="replace") if notes.exists() else ""
        return recovery.trace_frames(text + Path(terminal.stderr.name).read_text(errors="replace"))

    result = {"case": case}
    try:
        provider = Provider(spec.get("rejects_key", False))
        inventory = Provider(inventory_only=True)
        write_provider_facts(root / "providers.toml", provider)
        environment = product_environment(project, home, provider, root / "providers.toml")
        catalog = root / "controlled-catalog.json"
        local_environment, result["local_inventory"] = controlled_local_catalog(args.provider_catalog, catalog, inventory.port)
        environment.update(local_environment)
        environment["BURIN_PROVIDER_CATALOG"] = str(catalog)
        if args.pipeline_dir:
            environment["BURIN_PIPELINE_DIR"] = str(args.pipeline_dir.resolve())
        if spec.get("repair_environment_key"):
            environment.pop("BURIN_SKIP_KEYCHAIN")
            environment.pop("HARN_SECRET_PROVIDERS")
            # The named file fixture makes no operating-system Keychain claim.
            environment["BURIN_TESTING"] = "1"
            environment["NEXTEST"] = "1"
            environment["BURIN_CREDENTIAL_STORE_PATH"] = str(home / "credentials.json")
        terminal = recovery.Terminal([str(args.binary.resolve()), str(project)], environment, root, "terminal", owner)
        recovery.wait_for(terminal, lambda: CARD_QUESTION in plain(terminal), args.timeout, "the privacy card")
        early = set()
        hold_until = time.monotonic() + HOLD_SECONDS
        while time.monotonic() < hold_until:
            terminal.drain_output()
            # Local inventory reads stay on this Mac; the hosted endpoint remains counted.
            early.update(address for address in open_connections(terminal.process.pid)
                         if not address.endswith(f"->127.0.0.1:{inventory.port}"))
        result["connections_before_consent"] = sorted(early)
        result["requests_before_consent"] = len(provider.requests)
        for key in spec["card_keys"]:
            terminal.send(key)
            time.sleep(0.5)
        if not spec.get("types_ahead"):
            recovery.wait_for(terminal, lambda: MODEL_CARD in plain(terminal), args.timeout, "the model card")
            time.sleep(1)
            terminal.send(ENTER)
            recovery.wait_for(terminal, lambda: (home / "config.json").exists(), args.timeout, "the saved choice")
        terminal.send("Say hello.\r")
        seen = set()
        deadline = time.monotonic() + args.timeout
        while time.monotonic() < deadline and not turn_ended(frames(), 0):
            terminal.drain_output()
            seen.update(open_connections(terminal.process.pid))
        result["prompts_sent"] = sum(event["frame"].get("method") == "session/prompt" for event in frames())
        result["stop_reason"] = turn_ended(frames(), 0)
        result["provider_connection_seen"] = any(address.endswith(f"->127.0.0.1:{provider.port}") for address in seen)
        # The turn's end can arrive before the screen draws its last words.
        drawn_by = time.monotonic() + DRAW_SECONDS
        while time.monotonic() < drawn_by and not says(terminal, spec["says"]):
            terminal.drain_output()
        result["screen_tail"] = plain(terminal)[-600:].decode(errors="replace")
        result["said"] = says(terminal, spec["says"])
        if "repair_command" in spec:
            result["repair_command_shown"] = says(terminal, spec["repair_command"])
        result["key_error_leaked"] = b"HTTP 401" in plain(terminal)
        result["cards_shown"] = plain(terminal).count(CARD_QUESTION)
        result["key_in_terminal"] = KEY.encode() in terminal.captured or KEY.encode() in plain(terminal)
        if spec.get("repair_environment_key") and result["stop_reason"]:
            recovery.wait_for_terminal_input(terminal, 10)
            repair_start = len(terminal.captured)
            terminal.send("/keys set groq\r")
            recovery.wait_for(terminal, lambda: says(terminal, "input is hidden"), args.timeout, "hidden key entry")
            terminal.send(REPLACEMENT_KEY + ENTER)
            recovery.wait_for(terminal, lambda: says(terminal, "Stored credential for groq"), args.timeout, "saved key")
            drawn_by = time.monotonic() + DRAW_SECONDS
            while time.monotonic() < drawn_by and not says(terminal, "restart Burin"):
                terminal.drain_output()
            capture = type("Capture", (), {"captured": terminal.captured[repair_start:]})()
            result["override_explained"] = all(says(capture, word) for word in ("GROQ_API_KEY", "restart Burin"))
            credential = home / "credentials.json"
            result["replacement_stored"] = credential.is_file() and REPLACEMENT_KEY in credential.read_text()
            result["replacement_private"] = credential.is_file() and credential.stat().st_mode & 0o077 == 0
            request_start = len(provider.requests)
            notes = home / "runtime-notes.log"
            def repair_frames():
                return recovery.trace_frames(notes.read_text(errors="replace") if notes.exists() else "")
            frame_start = len(repair_frames())
            terminal.send("Say hello again.\r")
            recovery.wait_for(terminal, lambda: turn_ended(repair_frames(), frame_start), args.timeout, "next turn end")
            later = provider.requests[request_start:]
            result["environment_precedence_preserved"] = bool(later) and all(row["key_matches"] for row in later)
            result["key_in_terminal"] |= REPLACEMENT_KEY.encode() in terminal.captured
    finally:
        try:
            if terminal is not None:
                result["teardown"] = terminal.close()
        finally:
            try:
                if provider is not None:
                    provider.close()
            finally:
                if inventory is not None:
                    inventory.close()
    result["requests"] = provider.requests
    result["inventory_requests"] = inventory.inventory_requests
    result["reach"] = json.loads((home / "config.json").read_text()).get("privacy", {}).get("inferenceReach")
    result["files_holding_key"] = files_holding_key(root)
    result["failures"] = judge(spec, result)
    return result


def judge(spec, result):
    failures = recovery.recorded_teardown_failures(result.get("teardown"))
    failures += inventory_failures(result.get("inventory_requests"))
    if result["prompts_sent"] != 1:
        failures.append(f"one Enter sent the message {result['prompts_sent']} times, expected once")
    elif result["stop_reason"] is None:
        failures.append("unmeasured: the turn never ended")
    if not result["said"]:
        failures.append(f"the screen never said: {spec['says']}")
    if "repair_command" in spec and not result["repair_command_shown"]:
        failures.append(f"the recovery command did not name the rejected provider: {spec['repair_command']}")
    if spec.get("repair_environment_key"):
        for name in ("override_explained", "replacement_stored", "replacement_private", "environment_precedence_preserved"):
            if not result.get(name):
                failures.append(f"environment-key repair: {name} was not proven")
    if result["key_error_leaked"]:
        failures.append("the provider's raw error reached the screen")
    if result["requests_before_consent"] or result["connections_before_consent"]:
        failures.append(f"something left before consent: {result['requests_before_consent']} provider requests, "
                        f"connections {result['connections_before_consent']}")
    if result["cards_shown"] != 1:
        failures.append(f"the privacy card was drawn {result['cards_shown']} times, expected once")
    if result["reach"] != spec["reach"]:
        failures.append(f"the saved choice was {result['reach']}, expected {spec['reach']}")
    if result["key_in_terminal"]:
        failures.append("the key was printed in the terminal")
    if result["files_holding_key"]:
        failures.append(f"the key was written to {result['files_holding_key']}")
    if spec["reaches_provider"]:
        if not result["provider_connection_seen"]:
            failures.append("unmeasured: the connection census never saw the provider call, so its zero proves nothing")
        if not result["requests"] or not all(row["key_matches"] for row in result["requests"]):
            failures.append(f"the provider did not receive the person's key: {result['requests']}")
    elif result["requests"]:
        failures.append(f"{len(result['requests'])} requests reached the provider after choosing this device only")
    return failures


def report(results, binary_identity, expected_cases):
    census, issues, rows = recovery.product_case_census(results, expected_cases)
    failures = [f"{row['case']}: {problem}" for row in rows for problem in row["failures"]] + issues
    unmeasured = any("unmeasured" in problem for problem in failures)
    status = "unmeasured" if unmeasured else "failed" if failures else "passed"
    checks = [f"on {binary_identity}: {row['case']} behaved" for row in rows if not row["failures"]]
    return {"result": status, "checks": checks, "failure": "; ".join(failures)[:800],
            **census, "binary": binary_identity, "trials": results}


def attempt(case, root, args, owner):
    try:
        result = run_trial(case, root, args, owner)
    except (ValueError, OSError, recovery.Unmeasured) as error:
        result = {"case": case, "failures": [f"unmeasured: {error}"]}
    print(json.dumps(result), flush=True)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--evidence", type=Path)
    parser.add_argument("--report", type=Path, help="Write the launch flow result here")
    parser.add_argument("--binary-identity", default="an unnamed build")
    parser.add_argument("--provider-catalog", required=True, type=Path, help="Catalog from the exact app artifact being tested")
    parser.add_argument("--pipeline-dir", type=Path, help="Pipelines matching an unbundled development binary")
    parser.add_argument("--case", action="append", choices=sorted(CASES))
    parser.add_argument("--timeout", type=float, default=60)
    args = parser.parse_args()
    selected_cases = args.case or list(CASES)
    if len(selected_cases) != len(set(selected_cases)):
        parser.error("a product case may be selected only once")
    owner = load("smoke_processes", SCRIPTS / "lib" / "ui-smoke-processes.py")
    evidence = args.evidence or Path(tempfile.mkdtemp(prefix="terminal-first-run-"))
    evidence.mkdir(parents=True, exist_ok=True)
    results = []
    for case in selected_cases:
        root = evidence / case
        root.mkdir()
        results.append(attempt(case, root, args, owner))
    outcome = report(results, args.binary_identity, selected_cases)
    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(outcome, indent=2) + "\n")
    print(json.dumps({key: outcome[key] for key in ("result", "checks", "failure", "observed_cases",
                                                   "pending_cases", "failing_cases")}), flush=True)
    return 0 if outcome["result"] == "passed" else 1


if __name__ == "__main__":
    sys.exit(main())
