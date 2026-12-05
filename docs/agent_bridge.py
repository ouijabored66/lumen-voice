#!/usr/bin/env python3
"""Tiny Lumen agent. POST /webhook -> {"reply": "..."}. Stdlib only."""

import json
import os
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST, PORT = "127.0.0.1", int(os.environ.get("LUMEN_BRIDGE_PORT", "8788"))


def complete(message: str) -> str:
    model = os.environ.get("LUMEN_MODEL", "")
    if os.environ.get("ANTHROPIC_API_KEY"):
        body = json.dumps({
            "model": model or "claude-sonnet-4-5",
            "max_tokens": 400,
            "messages": [{"role": "user", "content": message}],
        }).encode()
        req = urllib.request.Request(
            "https://api.anthropic.com/v1/messages",
            data=body,
            headers={
                "content-type": "application/json",
                "x-api-key": os.environ["ANTHROPIC_API_KEY"],
                "anthropic-version": "2023-06-01",
            },
        )
        with urllib.request.urlopen(req, timeout=60) as resp:
            data = json.load(resp)
        return "".join(part.get("text", "") for part in data.get("content", []))
    key = os.environ.get("OPENAI_API_KEY", "")
    if not key:
        return "Set OPENAI_API_KEY or ANTHROPIC_API_KEY."
    body = json.dumps({
        "model": model or "gpt-4o-mini",
        "messages": [{"role": "user", "content": message}],
    }).encode()
    req = urllib.request.Request(
        "https://api.openai.com/v1/chat/completions",
        data=body,
        headers={"content-type": "application/json", "authorization": "Bearer " + key},
    )
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = json.load(resp)
    return data["choices"][0]["message"]["content"]


class Handler(BaseHTTPRequestHandler):
    def _json(self, code, obj):
        raw = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path.startswith("/health"):
            self._json(200, {"ok": True})
            return
        self._json(404, {"error": "not found"})

    def do_POST(self):
        if not self.path.startswith("/webhook"):
            self._json(404, {"error": "not found"})
            return
        length = int(self.headers.get("content-length", "0"))
        try:
            payload = json.loads(self.rfile.read(length) or b"{}")
        except json.JSONDecodeError:
            self._json(400, {"error": "bad json"})
            return
        if payload.get("source") == "probe":
            self._json(200, {"ok": True})
            return
        text = complete(str(payload.get("message", "")))
        self._json(200, {"reply": text})

    def log_message(self, fmt, *args):
        return


if __name__ == "__main__":
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
