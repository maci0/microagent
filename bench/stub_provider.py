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
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEFAULT_FRAMES = 5000
# A chat-completions body this stub discards needs no more room than this;
# a larger stated length would only park a handler thread in rfile.read.
MAX_BODY_BYTES = 16 * 1024 * 1024
# The largest frame count whose shelled body still fits in roughly that much
# room: each chunked frame is at most 66 bytes (the `word<i>` payload plus
# its hex-length header, widest at a six-digit index), so 250000 frames cache
# under 16 MiB beside the stop tail. Past this, a typo'd `--frames` with
# extra zeros was accepted at startup and the first request wedged building
# the body -- under the cache lock, so every other cache miss wedged with it --
# instead of being refused as the argument error it is. The port gets the
# same refusal in `main` for the same reason: a count outside its field is
# named there rather than discovered by the first caller.
MAX_FRAMES = 250_000

# ThreadingHTTPServer serves every request on its own thread, so the two
# pieces of shared mutable state here each guard their read-modify-writes
# with a lock: the failure counter with `_failure_lock`, and the body cache
# build below with `_cache_lock`. Separate locks, because the cache build is
# the slow step (a 250k-frame body takes long enough to measure) and holding
# the counter's lock across it wedged every other request's failure spend
# behind the build -- the very wedge the `MAX_FRAMES` bound was added to
# keep from being unbounded, now removed by construction instead. Neither
# path ever holds both locks, so no acquisition order exists to invert.
# CPython's GIL happens not to switch inside the counter's sequence, so no
# run was observed going short there; the lock is here because the flag
# promises the first K requests are refused and that promise should hold by
# construction rather than by accident of a language implementation. The
# cache needs its lock for a different reason: two threads racing to build
# the same frames are merely wasteful, but a thread that reads the cache
# count, switches, and then reads the body after another thread replaced it
# can serve bytes for the wrong count. Readers take the whole cached tuple
# in one load (see `_body_for`), so the per-request hit path takes no lock
# at all.
_failure_lock = threading.Lock()
_cache_lock = threading.Lock()


def _word_stream(count: int) -> bytearray:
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
    # Extended into one bytearray rather than shelled into a list and joined:
    # the list held every frame (and the joined copy) at once at the join,
    # where the bytearray holds the single growing body -- measured ~1.3x
    # faster builds and about half the peak on the 250k-frame cap.
    # Invariants of the loop, hoisted verbatim: the frame prefix and suffix
    # are the same bytes on every element, and a payload's length is the
    # fixed prefix+suffix width plus the index's digit count, so the chunk
    # header takes one of at most six values (a count at the cap has at
    # most six digits) and is prebuilt per digit width instead of formatting
    # `len(payload)` per frame. The bytes written are the same ones the
    # payload form wrote, in the same order.
    prefix = b'data: {"choices": [{"delta": {"content": "word'
    suffix = b' "}}]}\n\n\r\n'
    fixed = len(prefix) + len(suffix) - 2  # payload excludes the trailing CRLF
    body = bytearray()
    extend = body.extend
    # Runs of one digit width share one chunk header, so the header is
    # picked once per run rather than indexed per frame, and `%d` spells
    # the index without a str-then-encode round trip. Measured ~15% off
    # the 250k-frame build (43 ms -> 37 ms); frames are cached after the
    # first build, so this is startup the first request to a fresh count
    # pays, not per-request work. The whole frame -- header, prefix, index
    # and suffix -- is one template per run, formatted and extended once
    # per frame rather than three extends per frame: measured ~25% off
    # the 250k-frame build interleaved (~33 ms -> ~25 ms), same bytes in
    # the same order. The caller owns the final `bytes()` copy:
    # `_body_for` extends the tail onto this bytearray and copies once,
    # rather than this copy plus the-concat copy the `+` spelling paid
    # for the whole body.
    for digits in range(1, len(str(count)) + 1):
        frame = b"%x\r\n" % (fixed + digits) + prefix + b"%d" + suffix
        lo = 0 if digits == 1 else 10 ** (digits - 1)
        for i in range(lo, min(count, 10**digits)):
            extend(frame % i)
    return body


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
    with _cache_lock:
        # because: _body_cache is Handler's own cache, written by this helper for
        # the class that owns it; there is no public alias for it to use instead
        cached = Handler._body_cache  # noqa: SLF001
        if cached[0] == count:
            return cached[1]
        frames = _word_stream(count)
        frames.extend(_stop_tail(count))
        body = bytes(frames)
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

    def _send_json_error(self, status: int, payload: dict[str, str]) -> None:
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        # The client drops the socket after an error answer, so a kept-alive
        # read for the next request would only fail.
        self.send_header("connection", "close")
        self.close_connection = True
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self) -> None:
        try:
            self._serve_post()
        except (BrokenPipeError, ConnectionResetError):
            # The measured client went away mid-answer (its deadline, or a
            # probe that read the head and closed). That is the client's
            # verdict, not a stub fault: without this, socketserver prints
            # a traceback per disconnect onto the operator's stderr beside
            # the run being profiled, and the handler thread's formatting
            # work lands in the same seconds the client timed. Headers are
            # written as well as bodies (wbufsize is 0), so the guard wraps
            # the whole answer rather than the body write alone.
            self.close_connection = True

    def _serve_post(self) -> None:
        length_header = self.headers.get("content-length", "0")
        # Digits only, accumulated under the cap: `int()` also reads `1_0`
        # as 10, `+5` as 5 and surrounding whitespace away, none of which a
        # Content-Length may spell (RFC 9110: 1*DIGIT). A strict peer in
        # front of this stub would refuse or forward a different length
        # than the body actually framed here, so refusing the spelling
        # here keeps the two readings from disagreeing about where this
        # request ends. The accumulation also never reaches `int()`'s
        # digit limit, however long the header is.
        length = 0
        valid_length = len(length_header) > 0
        ordinal_zero = ord("0")
        for char in length_header:
            if not "0" <= char <= "9":
                valid_length = False
                break
            length = length * 10 + (ord(char) - ordinal_zero)
            if length > MAX_BODY_BYTES:
                break
        if not valid_length:
            length = -1
        if length < 0 or length > MAX_BODY_BYTES:
            self._send_json_error(400, {"error": "invalid content-length"})
            return
        # Read exactly the stated body: `rfile.read` stops short at EOF, and
        # serving (or spending a `--fail-first` refusal) on a body the client
        # never finished would answer a request that was never made in full,
        # while the unread tail on this kept-alive connection would be read
        # as the next request's head. A short body is the client's verdict,
        # not a request to answer, so close as a disconnect is handled below.
        remaining = length
        while remaining > 0:
            chunk = self.rfile.read(remaining)
            if not chunk:
                self.close_connection = True
                return
            remaining -= len(chunk)
        # Spend a failure under the lock and carry the answer out of it, so the
        # check and the decrement are one step: a request is refused exactly
        # while a failure is still owed, no matter how many arrive at once.
        with _failure_lock:
            refuse = Handler.failures_left > 0
            if refuse:
                Handler.failures_left -= 1
        if refuse:
            # The client drops the socket after an error answer, so the
            # connection is closed in `_send_json_error` rather than kept alive.
            self._send_json_error(503, {"error": "busy"})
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


def _decimal_count(text: str, cap: int) -> int:
    # Digits only: argparse's `type=int` also reads `1_0` as 10 and `+5` as
    # 5, so `--frames 1_0` silently served ten frames where the token
    # spelled one number with an underscore in it. A count on this command
    # line is unsigned decimal digits and nothing else, the same reading
    # the Content-Length above and `check-macos-floor.py` give a
    # machine-read number. A digit string past `int()`'s own digit limit
    # is refused here as an argument error rather than a traceback there.
    # One accumulating pass proves digits-only and yields the value, so a
    # digit string is not scanned twice. A string past `int()`'s own digit
    # limit (4300 digits by default) was refused here as an argument error
    # rather than a traceback there, and stays refused: leading zeros are
    # digits the limit counts too, so the same spelling length is refused.
    if not text:
        raise argparse.ArgumentTypeError(f"invalid decimal count: {text!r}")
    try:
        int_max_digits = sys.get_int_max_str_digits()
    except AttributeError:  # no limit to mirror on this interpreter
        int_max_digits = 0
    if int_max_digits and len(text) > int_max_digits:
        raise argparse.ArgumentTypeError(f"invalid decimal count: {text!r}")
    value = 0
    saturated = False
    ordinal_zero = ord("0")
    for char in text:
        if not "0" <= char <= "9":
            raise argparse.ArgumentTypeError(f"invalid decimal count: {text!r}")
        if not saturated:
            value = value * 10 + (ord(char) - ordinal_zero)
            # Past the bound `main` refuses on, the exact value no longer
            # reaches any decision; growing it further only costs digits.
            # The bound differs per argument: `--frames` and the port are
            # refused past their caps, so saturating there is exact where
            # a decision is made, while `--fail-first` is spent one
            # refusal per request with no cap refusing it, so its exact
            # value decides how many refusals are owed.
            saturated = value > cap
    return cap + 1 if saturated else value


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("port", type=lambda text: _decimal_count(text, 65535))
    parser.add_argument(
        "--frames", type=lambda text: _decimal_count(text, MAX_FRAMES), default=DEFAULT_FRAMES
    )
    # No cap refuses `--fail-first`, and every refusal it owes is spent,
    # so it saturates only past 2**63 -- a count no run can spend -- far
    # beyond the frames and port caps the shared reading above uses.
    parser.add_argument("--fail-first", type=lambda text: _decimal_count(text, 1 << 63), default=0)
    args = parser.parse_args()
    # `_decimal_count` spells digits only, so no count here can be negative;
    # the one bound still owed is the frames' memory bound above, checked
    # the way the port is checked below rather than by the first request.
    if args.frames > MAX_FRAMES:
        parser.error(f"--frames must be at most {MAX_FRAMES}")
    # Zero frames serves the stop tail alone: a completion with no content
    # deltas is a stream that never reached the work a profiler is timing,
    # so it is refused here as the argument error it is, like the cap above.
    if args.frames == 0:
        parser.error("--frames must be at least 1")
    # Port 0 binds an ephemeral port this process never prints, so no caller
    # can reach the stub it started: refused for the same reason.
    if not 1 <= args.port <= 65535:
        parser.error("port must be between 1 and 65535")
    Handler.frames = args.frames
    Handler.failures_left = args.fail_first
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
