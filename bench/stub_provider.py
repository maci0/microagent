#!/usr/bin/env python3
"""A local OpenAI-compatible chat endpoint for measuring the harness alone.

    uv run --no-project bench/stub_provider.py PORT [--frames N] [--fail-first K]

Every POST is answered with N content deltas ("word0 ", "word1 ", ...), one
chunked-encoding chunk per SSE frame, then a stop frame carrying usage and
`[DONE]`. With --fail-first K the first K requests get a 503 instead, which is
what exercises the client's retry path. Loopback only, no model: the same
bytes every run, so what a profiler sees is the client.
"""

from __future__ import annotations

import argparse
import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEFAULT_FRAMES = 5000

# ThreadingHTTPServer serves every request on its own thread, so the two
# pieces of shared mutable state here guard their read-modify-writes with
# this lock: the failure counter, and the frames cache below. CPython's GIL
# happens not to switch inside the counter's sequence, so no run was observed
# going short there; the lock is here because the flag promises the first K
# requests are refused and that promise should hold by construction rather
# than by accident of a language implementation. The cache needs it for a
# different reason: two threads racing to build the same frames are merely
# wasteful, but a thread that reads the cache count, switches, and then
# reads the frames after another thread replaced them can serve frames for
# the wrong count.
_failure_lock = threading.Lock()


def _word_frames(count: int) -> tuple[bytes, ...]:
    # Every frame is the same bytes on every request, so shelled once here the
    # per-request loop below writes them instead of rebuilding each frame's
    # JSON and chunk header 5000 times over (once per request, not once per frame).
    shelled = []
    for i in range(count):
        payload = b"data: " + json.dumps({"choices": [{"delta": {"content": f"word{i} "}}]}).encode() + b"\n\n"
        shelled.append(b"%x\r\n" % len(payload) + payload + b"\r\n")
    return tuple(shelled)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    frames = DEFAULT_FRAMES
    failures_left = 0
    # because: the frames every request answers are pure functions of their index,
    # so the shelled bytes are built once per count rather than per request
    _frames_cache: tuple[int, tuple[bytes, ...]] = (-1, ())

    def do_POST(self) -> None:
        self.rfile.read(int(self.headers.get("content-length", "0")))
        # Spend a failure under the lock and carry the answer out of it, so the
        # check and the decrement are one step: a request is refused exactly
        # while a failure is still owed, no matter how many arrive at once.
        with _failure_lock:
            refuse = Handler.failures_left > 0
            if refuse:
                Handler.failures_left -= 1
        if refuse:
            body = json.dumps({"error": "busy"}).encode()
            self.send_response(503)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            # The client drops the socket after an error answer, so a
            # kept-alive read for the next request would only fail.
            self.send_header("connection", "close")
            self.close_connection = True
            self.end_headers()
            self.wfile.write(body)
            return
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("transfer-encoding", "chunked")
        self.end_headers()
        with _failure_lock:
            if Handler._frames_cache[0] != self.frames:
                Handler._frames_cache = (self.frames, _word_frames(self.frames))
            frames = Handler._frames_cache[1]
        for frame in frames:
            self.wfile.write(frame)
        self.chunk(
            {
                "choices": [{"delta": {}, "finish_reason": "stop"}],
                "usage": {
                    "prompt_tokens": 10,
                    "completion_tokens": self.frames,
                    "total_tokens": self.frames + 10,
                },
            }
        )
        self.write_chunk(b"data: [DONE]\n\n")
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()

    def chunk(self, frame: dict[str, object]) -> None:
        self.write_chunk(b"data: " + json.dumps(frame).encode() + b"\n\n")

    def write_chunk(self, payload: bytes) -> None:
        self.wfile.write(b"%x\r\n" % len(payload) + payload + b"\r\n")

    # because: the name is the one BaseHTTPRequestHandler.log_message declares
    def log_message(self, format: str, *args: object) -> None:  # noqa: A002
        """Silence the per-request access log; stderr stays for errors."""


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("port", type=int)
    parser.add_argument("--frames", type=int, default=DEFAULT_FRAMES)
    parser.add_argument("--fail-first", type=int, default=0)
    args = parser.parse_args()
    if args.frames < 0 or args.fail_first < 0:
        parser.error("--frames and --fail-first take a count of 0 or more")
    Handler.frames = args.frames
    Handler.failures_left = args.fail_first
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
