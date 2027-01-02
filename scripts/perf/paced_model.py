"""A stand-in for Ollama that streams one known reply at a steady pace.

Burin's own mock model delivers a whole reply in one burst, which says nothing
about how the window keeps up while text arrives. This server speaks the same
protocol a local model does, so an unmodified build can be measured. It sends
the long reply to the agent and short fixed answers to Burin's helper calls.

It listens on this Mac only, and only while the streaming scenario runs.
"""

import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODEL = "llama3.2"


class PacedModel:
    """The agent's own call streams and gets `reply`. Burin's helper calls do
    not stream; `helper(request)` answers those."""

    def __init__(self, port, reply, helper, chunks_per_s=75, chunk_length=12):
        self.requests = []       # "stream" or "helper", in order.
        self.sent_ns = []        # When each piece of the reply left.
        self.finished = False
        self.failure = None
        self.last = None         # The agent's latest request, as Burin sent it.
        self.received = []       # Every question as it came, with its time. A test may write it down.
        self.go = threading.Event()  # Clear it to keep a reply back until a reader is in place.
        self.go.set()
        model = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def answer(self, value, status=200):
                body = json.dumps(value).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                if self.path == "/api/tags":
                    self.answer({"models": [{"name": f"{MODEL}:latest", "model": f"{MODEL}:latest", "size": 1}]})
                elif self.path == "/v1/models":
                    self.answer({"object": "list", "data": [{"id": MODEL, "object": "model"}]})
                elif self.path == "/api/ps":
                    self.answer({"models": []})
                else:
                    self.answer({"error": "not found"}, 404)

            def do_POST(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                request = json.loads(body or b"{}")
                if self.path != "/v1/chat/completions":
                    known = self.path in ("/api/generate", "/api/show")
                    self.answer({"model": MODEL, "response": "", "done": True} if known else {"error": "not found"}, 200 if known else 404)
                    return
                streams = bool(request.get("stream"))
                model.requests.append("stream" if streams else "helper")
                model.received.append({"at": time.time(), "request": request})
                if not streams:
                    self.answer({"id": "perf", "object": "chat.completion", "model": MODEL, "choices": [
                        {"index": 0, "finish_reason": "stop", "message": {"role": "assistant", "content": helper(request)}}],
                        "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}})
                    return
                model.last = request
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                try:
                    self.stream()
                except OSError as problem:
                    model.failure = f"the app closed the reply early: {problem}"

            def stream(self):
                text = reply if isinstance(reply, str) else reply(model.requests.count("stream"))
                model.go.wait(120)
                if isinstance(text, dict):  # One tool call, {"name": ..., "arguments": {...}}, in the protocol's own form.
                    call = {"index": 0, "id": f"call_{len(model.requests)}", "type": "function",
                            "function": {"name": text["name"], "arguments": json.dumps(text["arguments"])}}
                    self.event({"role": "assistant", "tool_calls": [call]})
                    self.event({}, "tool_calls")
                    self.wfile.write(b"data: [DONE]\n\n")
                    model.finished = True
                    return
                start = time.monotonic()
                for index, at in enumerate(range(0, len(text), chunk_length)):
                    # Against the start, so one late piece does not slow the rest.
                    time.sleep(max(0, start + index / chunks_per_s - time.monotonic()))
                    model.sent_ns.append(time.clock_gettime_ns(time.CLOCK_UPTIME_RAW))
                    self.event({"content": text[at:at + chunk_length]})
                self.event({}, "stop")
                self.wfile.write(b"data: [DONE]\n\n")
                model.finished = True

            def event(self, delta, finish=None):
                value = {"id": "perf", "object": "chat.completion.chunk", "model": MODEL,
                         "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
                self.wfile.write(f"data: {json.dumps(value)}\n\n".encode())
                self.wfile.flush()

        self.server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
        self.server.daemon_threads = True

    def __enter__(self):
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return self

    def __exit__(self, *_):
        self.server.shutdown()
        self.server.server_close()
