#!/usr/bin/env python3
"""Forward ACP requests without buffered reader threads at interpreter shutdown."""

import json
import os
import subprocess
import sys
import selectors
import time


child = subprocess.Popen(
    [os.environ["BURIN_RUNTIME_RELAY_TARGET"], *sys.argv[1:]],
    stdin=subprocess.PIPE,
    stdout=sys.stdout.buffer,
    stderr=sys.stderr.buffer,
)
selector = selectors.DefaultSelector()
selector.register(sys.stdin.fileno(), selectors.EVENT_READ)
pending = b""
with open(os.environ["BURIN_RUNTIME_RELAY_LOG"], "a", encoding="utf-8") as log:
    while child.poll() is None:
        if not selector.select(timeout=0.05):
            continue
        chunk = os.read(sys.stdin.fileno(), 65536)
        if not chunk:
            child.stdin.close()
            break
        pending += chunk
        while b"\n" in pending:
            line, pending = pending.split(b"\n", 1)
            message = json.loads(line)
            if "method" in message:
                log.write(json.dumps({
                    "method": message["method"], "processId": child.pid,
                    "monotonicNanoseconds": time.monotonic_ns(),
                    "delivery": (message.get("params") or {}).get("delivery"),
                }) + "\n")
                log.flush()
            try:
                child.stdin.write(line + b"\n")
                child.stdin.flush()
            except BrokenPipeError:
                break
selector.close()
sys.exit(child.wait())
