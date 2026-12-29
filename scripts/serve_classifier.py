#!/usr/bin/env python3
"""Serve a model saved by train_classifier.py to the app.

    ~/.local-ledger/venv/bin/python -I scripts/serve_classifier.py ~/.local-ledger/model

POST /classify {"description": "...", "bank_category": "..."} -> {"account": "...", "confidence": 0.9}
GET /health -> {"status": "ok"}

There is no authentication, so listen only where the app can reach it. Requests
are never logged: they are the user's financial data.
"""
import argparse
import json
import pathlib
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from classifier import Classifier

MAX_BODY = 20_000


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"  # keep connections open between merchants
    disable_nagle_algorithm = True
    wbufsize = -1
    timeout = 120
    model = None
    lock = threading.Lock()  # one at a time: each request already uses every core

    def do_GET(self):
        if self.path == "/health":
            self.reply(200, {"status": "ok"})
        else:
            self.reply(404, {"error": "not found"})

    def do_POST(self):
        length = self.headers.get("content-length", "")
        if not length.isdecimal() or int(length) > MAX_BODY:
            self.close_connection = True  # the body was not read
            return self.reply(413, {"error": "the body is missing or too long"})
        body = self.rfile.read(int(length))
        if self.path != "/classify":
            return self.reply(404, {"error": "not found"})
        try:
            state = json.loads(body)
            state = {key: state.get(key) or "" for key in ("description", "bank_category")}
            if not all(isinstance(value, str) for value in state.values()) or not state["description"].strip():
                raise ValueError
            for value in state.values():
                value.encode()  # refuses broken characters the tokenizer cannot read
        except (ValueError, AttributeError):
            return self.reply(400, {"error": "description and bank_category must be text"})
        with self.lock:
            [(account, confidence)] = self.model.predict([state])
        self.reply(200, {"account": account, "confidence": confidence})

    def reply(self, status, answer):
        body = json.dumps(answer).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        if self.close_connection:
            self.send_header("connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def main():
    p = argparse.ArgumentParser()
    p.add_argument("model", type=pathlib.Path)
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=8001)
    a = p.parse_args()
    Handler.model = Classifier.load(a.model.expanduser())
    Handler.model.predict([{"description": "warm up"}])
    print(f"Serving {len(Handler.model.accounts)} accounts on http://{a.host}:{a.port}", flush=True)
    ThreadingHTTPServer((a.host, a.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
