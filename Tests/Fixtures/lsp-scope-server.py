#!/usr/bin/env python3
"""Protocol fixture shared by Core and native LSP lifecycle tests."""

import json
import os
import signal
import sys
import tempfile

sys.stderr = open(__file__ + ".stderr", "w", buffering=1)


def publish_marker(suffix, contents):
    path = __file__ + suffix
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=os.path.dirname(path), prefix=".lsp-marker-", delete=False
        ) as output:
            temporary = output.name
            output.write(contents)
        os.replace(temporary, path)
    finally:
        if temporary is not None:
            try:
                os.unlink(temporary)
            except FileNotFoundError:
                pass


def stopped(*_):
    publish_marker(".stopped", "stopped")
    sys.exit(0)


signal.signal(signal.SIGTERM, stopped)
publish_marker(".started", "started")
if "--fail-startup" in sys.argv:
    raise RuntimeError("controlled LSP startup failure")
opened = set()
while True:
    headers = {}
    line = sys.stdin.buffer.readline()
    if not line:
        break
    while line not in (b"\r\n", b"\n"):
        key, value = line.decode().split(":", 1)
        headers[key.lower()] = value.strip()
        line = sys.stdin.buffer.readline()
    message = json.loads(sys.stdin.buffer.read(int(headers["content-length"])))
    method = message.get("method")
    if method == "initialize":
        publish_marker(".root", message["params"].get("rootUri", ""))
    if method == "textDocument/didOpen":
        opened.add(message["params"]["textDocument"]["uri"])
        publish_marker(".opened", message["params"]["textDocument"]["text"])
    if method == "textDocument/didClose":
        publish_marker(".closed", message["params"]["textDocument"]["uri"])
    if method == "exit":
        break
    if "id" in message:
        result = {"capabilities": {}} if method == "initialize" else (
            (None if message["params"]["position"]["character"] == 1 else [])
            if method == "textDocument/references" else None
        )
        if method == "textDocument/documentSymbol" and message["params"]["textDocument"]["uri"] in opened:
            line = {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 1}}
            result = [{"name": "found", "kind": 12, "range": line, "selectionRange": line}]
        body = json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}).encode()
        sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        sys.stdout.buffer.flush()
stopped()
