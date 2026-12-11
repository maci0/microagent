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
# A chat-completions body this stub discards needs no more room than this;
# a larger stated length would only park a handler thread in rfile.read.
MAX_BODY_BYTES = 16 * 1024 * 1024

# ThreadingHTTPServer serves every request on its own thread, so the two
# pieces of shared mutable state here guard their read-modify-writes with
# this lock: the failure counter, and the body cache build below. CPython's
# GIL happens not to switch inside the counter's sequence, so no run was
# observed going short there; the lock is here because the flag promises the
# first K requests are refused and that promise should hold by construction
# rather than by accident of a language implementation. The cache needs it
# for a different reason: two threads racing to build the same frames are
# merely wasteful, but a thread that reads the cache count, switches, and
# then reads the body after another thread replaced it can serve bytes
# for the wrong count. Readers take the whole cached tuple in one load (see
# `_body_for`), so the per-request hit path takes no lock at all.
_failure_lock = threading.Lock()


def _word_stream(count: int) -> bytes:
    # Every frame is the same bytes on every request, so shelled once here the
    # per-request path writes them instead of rebuilding each frame's
    # chunk header 5000 times over (once per request, not once per frame).
    # Joined into one bytes: wbufsize is 0, so each wfile.write below was a
    # syscall, and 5000 frames meant 5000 syscalls to serve a fixed body.
    # The frame is a fixed template around the decimal index -- the only
    # varying bytes are ASCII digits and a trailing space, so no JSON
    # escaping `json.dumps` would add can appear -- and spelling it as
    # bytes keeps the one-time build off a dict construction and a
    # `json.dumps` call per frame (measured 8.6x on the 5000-frame build,
    # which is startup the first request to a fresh count pays). The two
    # spellings emit identical bytes: `json.dumps`' separators are
    # `", "` and `": "`, written out here.
    shelled = []
    for i in range(count):
        payload = b'data: {"choices": [{"delta": {"content": "word' + str(i).encode() + b' "}}]}\n\n'
        shelled.append(b"%x\r\n" % len(payload) + payload + b"\r\n")
    return b"".join(shelled)


def _stop_tail(count: int) -> bytes:
    # The stop frame and [DONE] are the same function of the count on every
    # request, so shelled once here rather than rebuilt
    # in do_POST per request alongside the already-cached word frames.
    # Spelled as one template like `_word_stream`'s frames: the only
    # varying bytes are the two counts in decimal, so the template emits
    # the same bytes `json.dumps` on the dict did, without building it.
    done = b"data: [DONE]\n\n"
    payload = (
        b'data: {"choices": [{"delta": {}, "finish_reason": "stop"}], '
        b'"usage": {"prompt_tokens": 10, "completion_tokens": '
        + str(count).encode()
        + b', "total_tokens": '
        + str(count + 10).encode()
        + b"}}\n\n"
    )
    return b"%x\r\n" % len(payload) + payload + b"\r\n" + b"%x\r\n" % len(done) + done + b"\r\n0\r\n\r\n"


def _body_for(count: int) -> bytes:
    # Hot callers read the cache without the lock, so the count and the body
    # travel in one tuple and a published entry is never mutated. A miss builds
    # under the lock and rechecks, since two threads can both miss; readers
    # take the whole tuple in one load, so a thread that switches mid-lookup
    # still serves the count it read. The lock is uncontended after the first
    # build, so a per-request lookup never waits on it. Frames and tail share
    # one key, so the joined body is built once here rather than by joining
    # the two cached halves on every request.
    # because: _body_cache is Handler's own cache, written by this helper for
    # the class that owns it; there is no public alias for it to use instead
    cached = Handler._body_cache  # noqa: SLF001
    if cached[0] == count:
        return cached[1]
    with _failure_lock:
        # because: _body_cache is Handler's own cache, written by this helper for
        # the class that owns it; there is no public alias for it to use instead
        cached = Handler._body_cache  # noqa: SLF001
        if cached[0] == count:
            return cached[1]
        body = _word_stream(count) + _stop_tail(count)
        # because: _body_cache is Handler's own cache, written by this helper for
        # the class that owns it; there is no public alias for it to use instead
        Handler._body_cache = (count, body)  # noqa: SLF001
        return body


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    frames = DEFAULT_FRAMES
    failures_left = 0
    # because: the frames every request answers are pure functions of their index,
    # so the shelled bytes are built once per count rather than per request
    _body_cache: tuple[int, bytes] = (-1, b"")

    def do_POST(self) -> None:
        length_header = self.headers.get("content-length", "0")
        try:
            length = int(length_header)
        except (ValueError, OverflowError):
            length = -1
        if length < 0 or length > MAX_BODY_BYTES:
            body = json.dumps({"error": "invalid content-length"}).encode()
            self.send_response(400)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.send_header("connection", "close")
            self.close_connection = True
            self.end_headers()
            self.wfile.write(body)
            return
        self.rfile.read(length)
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
        # One write for the whole body: the word frames, the stop frame, and
        # [DONE] are all fixed once the count is, so the shelled body is
        # written whole rather than frame by frame. The count is read once
        # into a local: Handler.frames is class state read here on a request
        # thread, so two reads can straddle a reassignment and pair one
        # count's frames with another's stop tail.
        frames = self.frames
        self.wfile.write(_body_for(frames))
        self.wfile.flush()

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
    if not 0 <= args.port <= 65535:
        parser.error("port must be between 0 and 65535")
    Handler.frames = args.frames
    Handler.failures_left = args.fail_first
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
