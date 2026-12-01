"""A deterministic OpenAI-compatible server on 127.0.0.1 for client check suites.

    python3 shared/tools/fake_openai_server.py --port 18299 --model fake-chat

Chat answers replace "Question" with "Answer" in the last user message, so the basic dataset
fixture produces exact matches. A planning request (system message "Plan the smallest...")
gets a fixed three-step plan. No network access, no model.
"""
from __future__ import annotations

import argparse
import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PLAN = {"steps": [
    {"tool": "dataset.inspect", "title": "Inspect the dataset", "arguments": {}},
    {"tool": "dataset.quality", "title": "Look for duplicates", "arguments": {}},
    {"tool": "model.prompt", "title": "Ask a question", "arguments": {"prompt": "Question 7"}},
]}


def answer(messages: list[dict], generic: bool = False) -> str:
    if messages and messages[0].get("role") == "system" and messages[0]["content"].startswith("Plan the smallest"):
        return "```json\n" + json.dumps(PLAN) + "\n```"
    last = next((m["content"] for m in reversed(messages) if m.get("role") == "user"), "")
    if generic and "Question" in last:
        return "Thanks for your question. Could you share a few more details so I can help?"
    return last.replace("Question", "Answer") if "Question" in last else "OK"


def handler(model: str, generic: bool = False, delay: float = 0.0):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):  # quiet
            pass

        def send_json(self, value, status=200):
            body = json.dumps(value).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path == "/v1/models":
                self.send_json({"data": [{"id": model, "object": "model"}]})
            else:
                self.send_json({"error": "not found"}, 404)

        def do_POST(self):
            if self.path != "/v1/chat/completions":
                self.send_json({"error": "not found"}, 404)
                return
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            text = answer(body["messages"], generic)
            if not body.get("stream"):
                self.send_json({"model": model, "choices": [{"index": 0, "message": {"role": "assistant", "content": text}, "finish_reason": "stop"}]})
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            pieces = [text[i:i + 5] for i in range(0, len(text), 5)] or [""]
            events = [{"model": model, "choices": [{"index": 0, "delta": {"reasoning_content": "thinking"}}]}]
            events += [{"model": model, "choices": [{"index": 0, "delta": {"content": p}}]} for p in pieces]
            events.append({"model": model, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]})
            for event in events:
                if delay:
                    time.sleep(delay)
                self.wfile.write(b": waiting\n\n")
                self.wfile.write(b"data: " + json.dumps(event).encode() + b"\n\n")
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            self.close_connection = True

    return Handler


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=18299)
    parser.add_argument("--model", default="fake-chat")
    parser.add_argument("--generic", action="store_true", help="answer held-out questions generically, like an untuned base model")
    parser.add_argument("--delay", type=float, default=0.0, help="seconds to wait before each streamed event")
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), handler(args.model, args.generic, args.delay))
    print(f"ready http://127.0.0.1:{args.port}/", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
