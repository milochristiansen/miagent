#!/usr/bin/env python3
"""Small mock provider used by tests/models_test.sh.

Serves an OpenAI-compatible endpoint (/v1/...) and an OpenCode Go style
endpoint (/inference/go/...), logging every request as JSON lines.
"""
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

GO_MODELS = {
    "object": "list",
    "data": [
        {"id": "gpt-5.6-luna", "name": "Luna", "type": "chat",
         "limit": {"context": 400000, "output": 128000},
         "capabilities": {"tools": {"supported": True}, "reasoning": {"supported": True, "effort": ["low", "high"]}},
         "api": {"responses": {"base_url": "https://opencode.ai/inference/go/openai/v1"}}},
        {"id": "glm-5.3", "name": "GLM", "type": "chat",
         "limit": {"context": 128000, "output": 8192},
         "capabilities": {"tools": {"supported": True}, "reasoning": {"supported": False}},
         "api": {"chat-completions": {"base_url": "https://opencode.ai/inference/go/openai/v1"}}},
        {"id": "decision-1", "name": "Decision", "type": "decision"},
    ],
}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def record(self, body):
        entry = {
            "t": time.time(),
            "method": self.command,
            "path": self.path,
            "headers": {k.lower(): v for k, v in self.headers.items()},
            "body": body.decode("utf-8", "replace") if body else "",
        }
        with open(self.server.log_path, "a", encoding="utf-8") as f:
            f.write(json.dumps(entry) + "\n")

    def reply_json(self, data):
        payload = json.dumps(data).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def reply_sse(self, chunks):
        out = b""
        for chunk in chunks:
            out += b"data: " + json.dumps(chunk).encode() + b"\n\n"
        out += b"data: [DONE]\n\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def do_GET(self):
        self.record(b"")
        if self.path == "/v1/models":
            self.reply_json({"object": "list", "data": [{"id": "m1"}]})
            return
        if self.path == "/inference/go/v1/models":
            self.reply_json(GO_MODELS)
            return
        if self.path == "/inference/go/v1/usage":
            self.reply_json({"usage": []})
            return
        self.send_error(404)

    def reply_429(self, retry_after):
        payload = json.dumps(
            {"error": {"message": "Rate limit exceeded", "type": "rate_limit_error"}}
        ).encode()
        self.send_response(429)
        self.send_header("Content-Type", "application/json")
        if retry_after is not None:
            self.send_header("Retry-After", str(retry_after))
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        self.record(body)
        # A rejected request: bad model, malformed body, auth failure. Resending
        # the same bytes cannot fix it, so the loop must not retry.
        if self.path.startswith("/reject/"):
            payload = json.dumps(
                {"error": {"message": "model not found", "type": "invalid_request_error"}}
            ).encode()
            self.send_response(400)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        # A limited endpoint answers 429 for the first LIMIT_HITS requests, then
        # behaves normally. It is how the backoff test observes pacing without
        # waiting on a real provider's quota.
        if self.path.startswith("/limited/"):
            with self.server.lock:
                self.server.limited_hits += 1
                hits = self.server.limited_hits
            if hits <= self.server.limit_hits:
                self.reply_429(self.server.retry_after)
                return
            if self.path.endswith("/responses"):
                self.reply_response_sse("Hello after backoff")
                return
        if self.path in ("/v1/responses", "/inference/go/openai/v1/responses"):
            self.reply_response_sse("Hello from responses")
            return
        self.send_error(404)

    def reply_response_sse(self, text):
        events = [
            {"type": "response.output_text.delta", "item_id": "msg_1", "delta": text},
            {"type": "response.completed", "response": {
                "output": [{"type": "message", "role": "assistant",
                            "content": [{"type": "output_text", "text": text}]}],
                "usage": {"input_tokens": 3, "output_tokens": 2, "total_tokens": 5}}},
        ]
        out = b""
        for event in events:
            out += b"event: " + event["type"].encode() + b"\ndata: " + json.dumps(event).encode() + b"\n\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)


def main():
    port_file, log_path = sys.argv[1], sys.argv[2]
    server = HTTPServer(("127.0.0.1", 0), Handler)
    server.log_path = log_path
    server.lock = threading.Lock()
    server.limited_hits = 0
    # How many 429s the /limited/ routes serve before succeeding, and the
    # Retry-After they name ("" for none). Defaults to always-limited so a
    # test that wants the "never recovers" case gets it.
    server.limit_hits = int(os.environ.get("MOCK_LIMIT_HITS", "1000"))
    server.retry_after = os.environ.get("MOCK_RETRY_AFTER", "1") or None
    with open(port_file, "w", encoding="utf-8") as f:
        f.write(str(server.server_address[1]))
    server.serve_forever()


if __name__ == "__main__":
    main()
