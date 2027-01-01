#!/usr/bin/env python3
"""A language server whose symbols are the `func NAME` lines of the last text it was sent.

While a file named `<this file>.indexing` exists it answers with no symbols, as a
server does that has not finished loading a project. It completes with the names of
the same lines; while `<this file>.holding` exists it creates `<this file>.asked` and
keeps the answer back.
"""

import json
import os
import re
import sys
import time

texts = {}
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
    params = message.get("params") or {}
    if method == "textDocument/didOpen":
        texts[params["textDocument"]["uri"]] = params["textDocument"]["text"]
    if method == "textDocument/didChange":
        texts[params["textDocument"]["uri"]] = params["contentChanges"][-1]["text"]
    if method == "exit":
        break
    if "id" in message and method:
        result = {"capabilities": {"textDocumentSync": 1, "documentSymbolProvider": True, "completionProvider": {}}} if method == "initialize" else None
        if method == "textDocument/documentSymbol":
            result = []
            if not os.path.exists(__file__ + ".indexing"):
                for number, text in enumerate(texts.get(params["textDocument"]["uri"], "").split("\n")):
                    found = re.match(r"func (\w+)", text)
                    if found:
                        span = {"start": {"line": number, "character": 0}, "end": {"line": number, "character": len(text)}}
                        result.append({"name": found.group(1), "kind": 12, "range": span, "selectionRange": span})
        if method == "textDocument/completion":
            names = re.findall(r"^func (\w+)", texts.get(params["textDocument"]["uri"], ""), re.M)
            while os.path.exists(__file__ + ".holding"):
                open(__file__ + ".asked", "w").close()
                time.sleep(0.01)
            result = [{"label": name, "kind": 3} for name in names]
        body = json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}).encode()
        sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        sys.stdout.buffer.flush()
