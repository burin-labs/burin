"""Count real provider requests without contacting a hosted service."""

import http.server
import json
import os
from pathlib import Path
import select
import signal
import socketserver
import sys
import threading

receipt: Path
requests = []
response_plan = None


def watch_parent(expected):
    if sys.platform != "linux":
        return None
    if expected <= 1 or os.getppid() != expected:
        raise RuntimeError("owning test exited before fixture startup")
    parent = os.pidfd_open(expected)
    if os.getppid() != expected:
        os.close(parent)
        raise RuntimeError("owning test exited while arming fixture custody")
    return parent


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/v1/models":
            self.send_error(404)
            return
        body = json.dumps({"object": "list", "data": [
            {"id": "llama-3.3-70b-versatile", "object": "model"}
        ]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        request = json.loads(body)
        receipt.with_suffix(".last").write_bytes(body)
        requests.append(self.path)
        receipt.write_text(json.dumps(requests))
        response = {
            "id": "privacy-proof", "object": "chat.completion",
            "model": "llama-3.3-70b-versatile",
            "choices": [{"index": 0, "message": {
                "role": "assistant", "content": "privacy transport fired"
            }, "finish_reason": "stop"}],
            "usage": {"prompt_tokens": 3, "completion_tokens": 2, "total_tokens": 5}
        }
        if response_plan is not None:
            index = len(requests) - 1
            if index >= len(response_plan) or request.get("model") != response_plan[index]["model"]:
                self.send_error(409, "provider request differs from the fixture plan")
                return
            response = response_plan[index]["response"]
        if self.path == "/api/chat":  # Ollama's own form
            body = json.dumps({
                "model": request.get("model"), "message": response["choices"][0]["message"],
                "done": True, "done_reason": "stop", "prompt_eval_count": 3, "eval_count": 2
            }).encode() + b"\n"
            content_type = "application/x-ndjson"
        elif request.get("stream"):
            chunks = [
                {"id": "privacy-proof", "object": "chat.completion.chunk",
                 "choices": [{"index": 0, "delta": {
                     "role": "assistant", "content": "privacy transport fired"
                 }, "finish_reason": None}]},
                {"id": "privacy-proof", "object": "chat.completion.chunk",
                 "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
                 "usage": response["usage"]},
            ]
            body = ("".join("data: " + json.dumps(chunk) + "\n\n" for chunk in chunks)
                    + "data: [DONE]\n\n").encode()
            content_type = "text/event-stream"
        else:
            body = json.dumps(response).encode()
            content_type = "application/json"
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_args):
        pass


class LoopbackServer(http.server.HTTPServer):
    """Binds without HTTPServer's reverse lookup of the host (`getfqdn`), which
    can stall for longer than a test's startup deadline (bc#10783)."""

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name = "127.0.0.1"
        self.server_port = self.server_address[1]


def exit_with_parent(parent):
    select.select([parent], [], [])
    # The owner may die while an HTTP handler is blocked reading a request.
    os._exit(0)


def serve(server, parent):
    if parent is not None:
        if select.select([parent], [], [], 0)[0]:
            return
        # A pidfd follows XCTest itself, rather than its launching Swift thread.
        threading.Thread(target=exit_with_parent, args=(parent,), daemon=True).start()
    print(f"http://127.0.0.1:{server.server_port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    # Swift's Linux async executor can launch with SIGTERM blocked (#10319).
    if hasattr(signal, "pthread_sigmask"):
        signal.pthread_sigmask(signal.SIG_SETMASK, [])
    parent = watch_parent(int(sys.argv[2]))
    try:
        receipt = Path(sys.argv[1])
        receipt.write_text("[]")
        if len(sys.argv) == 4:
            response_plan = json.loads(Path(sys.argv[3]).read_text())
            if not isinstance(response_plan, list) or not response_plan:
                raise ValueError("provider response plan must be nonempty")
        with LoopbackServer(("127.0.0.1", 0), Handler) as server:
            serve(server, parent)
    finally:
        if parent is not None:
            os.close(parent)
