#!/usr/bin/env python3
"""Local timings for the reply schedules Lumen used to use and uses now."""

import json
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 8877


class Handler(BaseHTTPRequestHandler):
    reply_at = 0.0
    status_delay = 0.0
    started = 0.0

    def do_GET(self):
        if self.path.startswith("/api/status"):
            time.sleep(self.status_delay)
            self._send(200, {"ok": True})
            return
        if self.path.startswith("/replies/"):
            wait = 0
            if "wait=" in self.path:
                wait = int(self.path.split("wait=")[1].split("&")[0])
            remaining = self.reply_at - (time.time() - self.started)
            if wait and remaining > 0:
                time.sleep(min(wait, remaining))
            ready = (time.time() - self.started) >= self.reply_at
            rows = [{"id": 1, "text": "Ready.", "created_at": "t"}] if ready else []
            self._send(200, {"replies": rows})
            return
        self._send(404, {})

    def do_POST(self):
        length = int(self.headers.get("content-length", "0"))
        self.rfile.read(length)
        if self.path.startswith("/api/text"):
            time.sleep(0.04)
            self._send(200, {"say": "From the computer."})
            return
        if self.path.startswith("/sse"):
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.end_headers()
            words = ["Hello", " there.", " More", " words", " follow", " here."]
            for word in words:
                line = json.dumps({"choices": [{"delta": {"content": word}}]})
                self.wfile.write(f"data: {line}\n\n".encode())
                self.wfile.flush()
                time.sleep(0.03)
            self.wfile.write(b"data: [DONE]\n\n")
            return
        self._send(404, {})

    def _send(self, code, obj):
        raw = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, fmt, *args):
        return


def get(path):
    with urllib.request.urlopen(f"http://127.0.0.1:{PORT}{path}", timeout=30) as resp:
        return json.load(resp)


def first_sentence_ms():
    start = time.perf_counter()
    req = urllib.request.Request(f"http://127.0.0.1:{PORT}/sse", data=b"{}", method="POST")
    text = ""
    first = None
    with urllib.request.urlopen(req, timeout=30) as resp:
        buf = ""
        while True:
            chunk = resp.read(64)
            if not chunk:
                break
            buf += chunk.decode()
            while "\n" in buf:
                line, buf = buf.split("\n", 1)
                if not line.startswith("data:"):
                    continue
                payload = line[5:].strip()
                if payload == "[DONE]":
                    break
                piece = json.loads(payload)["choices"][0]["delta"]["content"]
                text += piece
                if first is None and any(mark in text for mark in ".!?"):
                    first = (time.perf_counter() - start) * 1000
    full = (time.perf_counter() - start) * 1000
    return first, full


def main():
    Handler.started = time.time()
    Handler.reply_at = 0.2
    Handler.status_delay = 1.5
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    time.sleep(0.05)

    # Old inbox: empty poll, then the next poll is 3s later. Reply exists at 0.2s.
    t0 = time.perf_counter()
    get("/replies/abc?after=0")
    while not get("/replies/abc?after=0")["replies"]:
        time.sleep(3)
    old_poll = (time.perf_counter() - t0) * 1000

    Handler.started = time.time()
    t0 = time.perf_counter()
    while not get("/replies/abc?after=0&wait=25")["replies"]:
        pass
    new_poll = (time.perf_counter() - t0) * 1000

    def post(path):
        urllib.request.urlopen(
            urllib.request.Request(f"http://127.0.0.1:{PORT}{path}", data=b"{}", method="POST"),
            timeout=8,
        ).read()

    t0 = time.perf_counter()
    get("/api/status")
    post("/api/text")
    old_send = (time.perf_counter() - t0) * 1000
    t0 = time.perf_counter()
    post("/api/text")
    new_send = (time.perf_counter() - t0) * 1000

    first, full = first_sentence_ms()
    print(f"inbox old 3s poll: {old_poll:.0f} ms")
    print(f"inbox long-poll: {new_poll:.0f} ms")
    print(f"server status then text: {old_send:.0f} ms")
    print(f"server text only: {new_send:.0f} ms")
    print(f"sse first sentence: {first:.0f} ms")
    print(f"sse full reply: {full:.0f} ms")
    server.shutdown()


if __name__ == "__main__":
    main()
