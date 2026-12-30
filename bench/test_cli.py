"""Check the built CLI against a loopback provider: python3 bench/test_cli.py BINARY."""

from __future__ import annotations

import base64
import gzip
import importlib.util
import json
import os
import pty
import re
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import time
import tomllib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from socketserver import BaseRequestHandler, ThreadingTCPServer
from threading import RLock, Thread
from types import ModuleType
from typing import IO, TYPE_CHECKING, Any, ClassVar
from unittest.mock import patch

if TYPE_CHECKING:
    import collections.abc


class Provider(BaseHTTPRequestHandler):
    """The loopback provider. Every switch is a class attribute a case sets
    before the `invoke` that reads it and clears again before the next one: a
    switch left on is shared mutable state the case after it silently inherits,
    so an added or reordered case is a different run with no diff saying so.
    `reset` runs once per check function, so a check starts from the ordinary
    response whatever the one before it left behind.
    """

    # Serializes recording a request and reading `len(seen)` back as the count
    # that decides the answer: ThreadingHTTPServer runs each request on its own
    # thread, so append and the count read must be one atomic step or two
    # concurrent requests both take the same count and both get the same refusal.
    lock: ClassVar[RLock] = RLock()
    seen: ClassVar[list[dict[str, Any]]] = []
    # The raw body of each POST, byte for byte and in arrival order. `seen`
    # answers what a run asked; this answers whether two runs asked with the
    # same bytes, which a parsed object cannot: key order and whitespace belong
    # to the client, and a reordered body is a different run.
    bodies: ClassVar[list[bytes]] = []
    paths: ClassVar[list[str]] = []
    # The request headers of each POST, lower-cased names, in arrival order.
    post_headers: ClassVar[list[dict[str, str]]] = []
    # The request headers of each GET, kept apart so a POST count stays one.
    get_headers: ClassVar[list[dict[str, str]]] = []
    # The `GET /models` answer; None answers 404.
    models_body: ClassVar[bytes | None] = None
    empty = False
    trailing_newline = True
    bad_call = False
    hang = False
    hang_body = False
    billed_error = False
    invalid_usage = False
    failure_usage = ""
    response_bytes = 0
    response_calls = False
    reasoning_content: ClassVar[str | None] = None
    # The one tool call the ordinary response makes, when it makes one at all.
    # "" is the ordinary response: a case sets it to the arguments of a call
    # it wants to see dispatched, and clears it again after its own assertions.
    tool_call_args = ""
    # Answer HTTP 400 to a top-level cache marker ("top") or to any ("any").
    refuse_cache = ""
    context_rejections = 0
    # Answer HTTP 429 to this many requests first, with this `retry-after`
    # ("" sends none), then HTTP 503 to the next `server_errors`.
    rate_limited = 0
    retry_after = "3"
    server_errors = 0

    @classmethod
    def reset(cls) -> None:
        """Put every switch back to the ordinary response, so a check starts
        from the one shape every case falls back to.
        """
        with cls.lock:
            cls.empty = False
            cls.trailing_newline = True
            cls.bad_call = False
            cls.hang = False
            cls.hang_body = False
            cls.billed_error = False
            cls.invalid_usage = False
            cls.failure_usage = ""
            cls.response_bytes = 0
            cls.response_calls = False
            cls.reasoning_content = None
            cls.tool_call_args = ""
            cls.refuse_cache = ""
            cls.context_rejections = 0
            cls.rate_limited = 0
            cls.retry_after = "3"
            cls.server_errors = 0
            cls.get_headers = []
            cls.models_body = None

    def do_GET(self) -> None:
        expect(len(self.headers.get_all("user-agent", [])) == 1, self.headers)
        with Provider.lock:
            Provider.paths.append(self.path)
            Provider.get_headers.append({k.lower(): v for k, v in self.headers.items()})
            body = Provider.models_body
        if body is None or not self.path.endswith("/models"):
            self.send_response(404)
            self.send_header("content-length", "0")
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    @staticmethod
    def _has_cache_control(value: object) -> bool:
        """Whether any dict at any depth in `value` carries the marker key.

        A walk short-circuiting at the first hit, over the already-parsed
        body: the dump it replaces serialized the whole conversation (the
        largest payload the client sends) once per turn to answer this one
        membership question, and matched the marker inside string values
        too, so prose naming the key refused a request carrying no marker.
        """
        if isinstance(value, dict):
            return "cache_control" in value or any(Provider._has_cache_control(v) for v in value.values())
        if isinstance(value, list):
            return any(Provider._has_cache_control(item) for item in value)
        return False

    @staticmethod
    def refusal_status(body: dict[str, Any], count: int) -> int:
        """The status refusing the request `body` recorded as request `count`,
        or 0 to answer it: 400 to the cache marker `refuse_cache` names, 429
        for each of the first `rate_limited` requests, then 503 for the next
        `server_errors`. Its own method because `do_POST` is at the lint limit.
        `body` and `count` are this request's, taken under the lock at record
        time, so a handler thread arriving later cannot change which request
        this decision was about.
        """
        # Snapshot the switches under the lock, so the count compared below
        # is the one in force for this request even if the next case has
        # changed them by the time the comparison runs.
        with Provider.lock:
            mode = Provider.refuse_cache
            context_rejections = Provider.context_rejections
            rate_limited, server_errors = Provider.rate_limited, Provider.server_errors
        # Only the mode in force is asked about, and "any" walks the parsed
        # body to the first marker instead of dumping the whole conversation
        # to test for one key: see `_has_cache_control`.
        refused = Provider._has_cache_control(body) if mode == "any" else mode == "top" and "cache_control" in body
        if refused or count <= context_rejections:
            return 400
        if count <= rate_limited:
            return 429
        if count <= rate_limited + server_errors:
            return 503
        return 0

    def bulk_response(self) -> None:
        """`response_bytes` of content or tool-call arguments: past the client's
        16 MB ceiling with no terminator, else ending in `[DONE]`. Its own method for the reason
        `tool_call_frame` is one: `do_POST` is at the lint limit.
        """
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()
        cap = 16 * 1024 * 1024
        with Provider.lock:
            response_bytes, response_calls = Provider.response_bytes, Provider.response_calls
        try:
            if response_bytes > cap:
                call = {
                    "index": 0,
                    "id": "pending",
                    "function": {"name": "bash", "arguments": '{"command":"touch ceiling-marker"}'},
                }
                self.wfile.write(
                    ("data: " + json.dumps({"choices": [{"delta": {"tool_calls": [call]}}]}) + "\n\n").encode()
                )
            delta = (
                {"tool_calls": [{"index": 64, "function": {"arguments": "x" * 65536}}]}
                if response_calls
                else {"content": "x" * 65536}
            )
            chunk = ("data: " + json.dumps({"choices": [{"delta": delta}]}) + "\n\n").encode()
            for _ in range(response_bytes // 65536):
                self.wfile.write(chunk)
            if response_bytes > cap:
                self.rfile.read(1)  # No terminator: the byte ceiling must close the stream.
            else:
                self.wfile.write(b'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n')
        except (BrokenPipeError, ConnectionResetError):
            pass  # The client has enforced its ceiling.

    @staticmethod
    def tool_call_frame() -> dict[str, Any]:
        """The one tool call a case asks for, as the choice that carries it.

        Its own method because the switch it reads is one more thing `do_POST`
        decides, and that method is already at the limit this project lints to.
        """
        with Provider.lock:
            args = Provider.tool_call_args
        call = {"index": 0, "id": "call", "function": {"name": "bash", "arguments": args}}
        return {"delta": {"content": "working", "tool_calls": [call]}, "finish_reason": "tool_calls"}

    def record(self, raw: bytes) -> tuple[dict[str, Any], int]:
        """Record one request body and return it with its 1-based count.

        The append and the count are one step under the lock, so the count a
        refusal or a drop decision is taken on is this request's own: without
        it two handler threads interleave append/count and both decide as
        request 1. Subclasses with their own drop counting claim their number
        the same way, by recording first and responding second.
        """
        parsed = json.loads(raw)
        with Provider.lock:
            Provider.paths.append(self.path)
            Provider.post_headers.append({k.lower(): v for k, v in self.headers.items()})
            Provider.bodies.append(raw)
            Provider.seen.append(parsed)
            return parsed, len(Provider.seen)

    def do_POST(self) -> None:
        expect(len(self.headers.get_all("user-agent", [])) == 1, self.headers)
        raw = self.rfile.read(int(self.headers["content-length"]))
        parsed, count = self.record(raw)
        with Provider.lock:
            response_bytes = Provider.response_bytes
            retry_after = Provider.retry_after
            context_rejections = Provider.context_rejections
        if response_bytes:
            self.bulk_response()
            return
        status = Provider.refusal_status(parsed, count)
        if status:
            self.send_response(status)
            if status == 429 and retry_after:
                self.send_header("retry-after", retry_after)
            body = (
                b'{"error":{"code":"context_length_exceeded"}}'
                if status == 400 and count <= context_rejections
                else b""
            )
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        self.stream_answer(parsed)

    def stream_answer(self, parsed: dict[str, Any]) -> None:
        """Stream the ordinary answer to a recorded request. Split from
        `do_POST` so `respond_recorded` can answer a counted request without
        recording it a second time.
        """
        with Provider.lock:
            hang, hang_body = Provider.hang, Provider.hang_body
            tool_call_args, reasoning_content = Provider.tool_call_args, Provider.reasoning_content
            empty, trailing_newline = Provider.empty, Provider.trailing_newline
            billed_error = Provider.billed_error
            failure_usage, invalid_usage = Provider.failure_usage, Provider.invalid_usage
            bad_call = Provider.bad_call
            if bad_call:
                Provider.bad_call = False
        if hang:
            if hang_body:
                self.send_response(200)
                self.send_header("content-type", "text/event-stream")
                self.send_header("content-length", "100")
                self.end_headers()
            self.rfile.read(1)  # Wait for the client to enforce its deadline and close.
            return
        choice = (
            self.tool_call_frame()
            if tool_call_args and (reasoning_content is None or parsed["messages"][-1]["role"] != "tool")
            else ({"delta": {"content": "" if empty else "answer"}, "finish_reason": "stop"})
        )
        frame = {
            "choices": [choice],
            "usage": {"prompt_tokens": 10, "completion_tokens": 1, "total_tokens": 11},
        }
        if bad_call:
            frame["choices"] = [
                {
                    "delta": {
                        "content": "working",
                        "tool_calls": [
                            {"index": 0, "id": "bad", "function": {"name": "read", "arguments": '{"path":'}}
                        ],
                    },
                    "finish_reason": "tool_calls",
                }
            ]
        ending = "\n\n" if trailing_newline else ""
        reasoning_frames = (
            "".join(
                "data: " + json.dumps({"choices": [{"delta": {"reasoning_content": piece}}]}) + "\n\n"
                for piece in ("", reasoning_content[:3], reasoning_content[3:])
            )
            if reasoning_content is not None
            else ""
        )
        body = (reasoning_frames + "data: " + json.dumps(frame) + "\n\ndata: [DONE]" + ending).encode()
        if billed_error:
            plain_usage = (
                '{"total_tokens":"unknown"}'
                if invalid_usage
                else '{"prompt_tokens":10,"completion_tokens":1,"total_tokens":11}'
            )
            usage = failure_usage or plain_usage
            body = (
                reasoning_frames
                + 'data: {"usage":'
                + usage
                + '}\n\ndata: {"error":{"message":"generation failed"}}\n\ndata: [DONE]\n\n'
            ).encode()
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def respond_recorded(self, parsed: dict[str, Any], count: int) -> None:
        """Answer a request `record` already logged, without logging it again.

        `parsed` and `count` are the two `record` returned for it, so the
        refusal this request gets is decided on its own body and number even
        if another handler thread has recorded since -- or the next `invoke`
        has cleared `seen` and re-indexed it, which a `seen[count - 1]` read
        here would silently answer the wrong request (or run off the end).
        Only the refusal half of `do_POST` runs here; the streamed answer is
        `stream_answer`'s.
        """
        status = Provider.refusal_status(parsed, count)
        if status:
            self.send_response(status)
            with Provider.lock:
                retry_after = Provider.retry_after
            if status == 429 and retry_after:
                self.send_header("retry-after", retry_after)
            self.send_header("content-length", "0")
            self.end_headers()
            return
        self.stream_answer(parsed)

    # because: BaseHTTPRequestHandler declares this parameter name
    def log_message(self, format: str, *args: object) -> None:  # noqa: A002
        """Keep the check's output free of access logs."""


def expect(condition: object, detail: object) -> None:
    if not condition:
        raise AssertionError(detail)


# Set when `check_setup_terminal` could not open a pseudo-terminal and so
# exercised no terminal at all. The closing line reads it, so a run that
# passed over a host with no terminal does not claim the terminal checks
# passed -- it names the one case that decided nothing, as the skip itself
# already does at the point it happens.
TERMINAL_SKIPPED: list[bool] = []


# The parts of a tool's outcome line and a run's summary line that come off a
# clock: how long the call took and how long the run took. Measurements rather
# than behavior, so the replay check holds them to a placeholder and compares
# the rest of the lines, which is what pins the tool's name, its outcome and
# the order the calls ran in.
MEASURED_OUTCOME = re.compile(r"^(  (?:ok|FAILED|not run) \S+ in )\d+(ms)$", re.MULTILINE)
# The terminal run summary elapsed ms, for the same reason: a wall-clock
# reading on stderr, not a decision the run made.
MEASURED_SUMMARY = re.compile(r"^(microagent: run \S+ in )\d+(ms)", re.MULTILINE)
# The elapsed time on an ACP prompt line, finished or failed, for the same
# reason. The session id beside it is kept: it is a decision the run made (the
# client's own bytes, spelled back), not a clock reading, and masking it would
# let two runs naming different sessions diff clean.
MEASURED_ACP_PROMPT = re.compile(r"(prompt (?:finished in|failed after) )\d+(ms)")
# The two fields of a session record that come off a clock: the stamp the record
# carries and the model time beside it. Every other byte of the line is what the
# run did, and a replay has to reproduce it.
MEASURED_RECORD = re.compile(r'"(ts|elapsed_ms)":\d+')
# The retry waits the two retry cases read out of a run's stderr. Compiled
# once beside the other patterns above rather than per call, so the check
# does not recompile the same pattern on every run it inspects.
RETRY_WAITS_3 = re.compile(r"HttpConnectionClosing\), retrying in (\d+)ms \(attempt ([23])/3\)")
RETRY_WAITS_4 = re.compile(r"retrying in (\d+)ms \(attempt ([234])/4\)")
# The request-write retry line the write-retry case reads out of stderr,
# compiled once for the same reason as the retry waits above.
REQUEST_WRITE_RETRY = re.compile(r"sending the request body.*(ConnectionResetByPeer|SocketUnconnected).*attempt 2/2")


def without_measurements(text: str) -> str:
    """`text` with the readings a run takes off a clock held to a placeholder.

    Four kinds, and only four: the duration on a tool's outcome line, the
    elapsed time on the terminal run summary line, the elapsed time on an ACP
    prompt line, and the stamp and model time of a session record. All are how
    long something took, which no run reproduces
    twice; everything around them is a decision the run made and has to come
    back as the same bytes.
    """
    return MEASURED_RECORD.sub(
        r'"\1":N',
        MEASURED_ACP_PROMPT.sub(r"\1N\2", MEASURED_OUTCOME.sub(r"\1N\2", MEASURED_SUMMARY.sub(r"\1N\2", text))),
    )


def cli_env(root: Path, url: str, **extra_env: str) -> dict[str, str]:
    """A wholly synthetic environment, keeping user credentials and settings out."""
    return {
        "PATH": os.environ.get("PATH", ""),
        "MICROAGENT_API_KEY": "test",
        "MICROAGENT_BASE_URL": url,
        "MICROAGENT_CONFIG": "",
        "MICROAGENT_SKILLS": "",
        "MICROAGENT_SESSION_DIR": str(root / "sessions"),
        **extra_env,
    }


def invoke(
    binary: Path, root: Path, url: str, args: list[str], prompts: str, **extra_env: str
) -> subprocess.CompletedProcess[str]:
    # Clear under the lock: a handler thread from the previous server must
    # not append into the fresh lists after the clear missed it.
    with Provider.lock:
        Provider.seen.clear()
        Provider.bodies.clear()
        Provider.paths.clear()
        Provider.post_headers.clear()
        Provider.get_headers.clear()
    env = cli_env(root, url, **extra_env)
    # because: the explicitly supplied local binary is the program under test
    result = subprocess.run(  # noqa: S603
        [str(binary), *args],
        input=prompts,
        capture_output=True,
        text=True,
        encoding="utf-8",
        env=env,
        cwd=root,
        timeout=10,
        check=False,
    )
    expect("error(gpa)" not in result.stderr, result.stderr)
    return result


def check_replay(binary: Path, root: Path, url: str) -> None:
    """The same scenario twice is the same run, byte for byte.

    Determinism has one piece of evidence: two runs of one scenario diffed.
    The provider answers the same frames every run, and `invoke` fixes the
    working directory, the store and the environment, so what is left that can
    differ is this program's own nondeterminism: a value drawn off OS entropy,
    a hash map's order reaching a request body, a wall-clock reading that found
    its way onto stdout. Both runs share the one directory, so the system
    prompt names one working directory too and a diff is a leak rather than a
    different scenario. The bodies are compared as bytes rather than as parsed
    objects, because the two runs must send one request, not two that happen to
    agree once parsed. Stderr goes through `without_measurements`: its run
    summary carries the elapsed reading, which is the stopwatch, not a leak.
    """
    # A directory of its own, because the store under it collects one log per
    # run and the checks that follow count the logs in theirs.
    work = root / "replay"
    work.mkdir(exist_ok=True, parents=True)
    Provider.reset()
    first = invoke(binary, work, url, ["say hi"], "")
    first_bodies = list(Provider.bodies)
    second = invoke(binary, work, url, ["say hi"], "")
    second_bodies = list(Provider.bodies)
    expect(first.returncode == 0 and second.returncode == 0, (first.stderr, second.stderr))
    expect(first.stdout == second.stdout, (first.stdout, second.stdout))
    expect(without_measurements(first.stderr) == without_measurements(second.stderr), (first.stderr, second.stderr))
    expect(len(first_bodies) == 1 and len(second_bodies) == 1, (first_bodies, second_bodies))
    expect(first_bodies == second_bodies, (first_bodies, second_bodies))


def session_logs(store: Path) -> set[Path]:
    """The session records under `store`, or nothing when the run made none."""
    if not store.exists():
        return set()
    return {entry for entry in store.iterdir() if entry.name.endswith(".jsonl")}


def check_replay_tool(binary: Path, root: Path, url: str) -> None:
    """A run that dispatches tools is the same run twice, down to the requests it
    sends and the records it leaves behind.

    `check_replay` covers a turn that only answers: stdout, stderr and the one
    request a prompt builds. It cannot cover what only a tool call reaches --
    the gutter and outcome lines, the next request carrying the tool result back
    to the provider, and the records the session log holds -- and those are
    where a value this program did not read from the provider could leak into a
    run: an order taken from a hash map, a name off the clock, a draw off OS
    entropy. Two turns, so the second request is the one that carries the first
    turn's result. The readings a run takes off a clock -- how long a call took,
    the stamp a record carries -- are held to a placeholder; every other byte
    has to match, so a diff names the leak rather than the stopwatch.
    """
    work = root / "replay-tool"
    store = work / "sessions"
    store.mkdir(parents=True, exist_ok=True)
    Provider.reset()
    Provider.tool_call_args = json.dumps({"command": "echo tool-ok"})
    try:
        runs = []
        for _ in range(2):
            written = session_logs(store)
            result = invoke(binary, work, url, ["--max-turns", "2", "use a tool"], "")
            opened = sorted(session_logs(store) - written)
            # One log per run, named off the clock: the two runs must write
            # beside each other rather than over one another, or the record
            # compared below is the second run's twice.
            expect(len(opened) == 1, (opened, result.stderr))
            record = opened[0]
            runs.append((result, list(Provider.bodies), record.read_text(encoding="utf-8")))
    finally:
        Provider.tool_call_args = ""
    (first, first_bodies, first_log), (second, second_bodies, second_log) = runs
    expect(first.returncode == 3 and second.returncode == 3, (first.stderr, second.stderr))
    expect(len(first_bodies) == 2 and len(second_bodies) == 2, (first_bodies, second_bodies))
    expect(first_bodies == second_bodies, (first_bodies, second_bodies))
    expect(without_measurements(first.stdout) == without_measurements(second.stdout), (first.stdout, second.stdout))
    expect(without_measurements(first.stderr) == without_measurements(second.stderr), (first.stderr, second.stderr))
    expect(without_measurements(first_log) == without_measurements(second_log), (first_log, second_log))


def check_refs(root: Path) -> None:
    fixture = root / "refs"
    (fixture / "scripts").mkdir(parents=True)
    (fixture / "src").mkdir()
    script = fixture / "scripts" / "check-refs.sh"
    shutil.copyfile(Path(__file__).resolve().parent.parent / "scripts" / "check-refs.sh", script)
    (fixture / "src" / "example.zig").write_text("pub fn first() void {}\npub fn second() void {}\n", encoding="utf-8")
    doc = fixture / "references.md"
    for text, status in (
        ("`first`, `src/example.zig:1`", 0),
        ("at `src/example.zig:2`", 0),
        ("`src/example.zig:1-2`", 0),
        ("at `src/example.zig:99`", 1),
        ("`src/example.zig:1-99`", 1),
        ("`src/example.zig:2-1`", 1),
        ("`src/example.zig:0`", 1),
        ("`src/example.zig:" + "9" * 50 + "`", 1),
        ("`first`, `src/example.zig:1-99`", 1),
        ("`second`, `src/example.zig:1`", 1),
    ):
        doc.write_text(text + "\n", encoding="utf-8")
        # because: the repository's own validation script, copied into an isolated fixture
        result = subprocess.run(["/bin/sh", str(script), str(doc)], capture_output=True, text=True, check=False)  # noqa: S603
        expect(result.returncode == status, (text, result.stderr))
    # A fix must report references it cannot repair, and missing input cannot pass.
    for text, status in (("`second`, `src/example.zig:1`", 0), ("at `src/example.zig:99`", 1)):
        doc.write_text(text + "\n", encoding="utf-8")
        # because: the same local script with its documented repair switch
        result = subprocess.run(["/bin/sh", str(script), "-f", str(doc)], capture_output=True, text=True, check=False)  # noqa: S603
        expect(result.returncode == status, result.stderr)
        if status == 0:
            expect(doc.read_text(encoding="utf-8") == "`second`, `src/example.zig:2`\n", result.stderr)
    doc.unlink()
    # because: a missing file is deliberately passed to the validator
    result = subprocess.run(["/bin/sh", str(script), str(doc)], capture_output=True, text=True, check=False)  # noqa: S603
    expect(result.returncode != 0, result.stderr)


BUILTIN_COUNT = 21  # One setup prompt per entry in chat.tools().


def check_setup(binary: Path, root: Path, url: str) -> None:
    home = root / "setup-home"
    path = home / ".microagent" / "config.toml"
    # No config or provider is needed to print either spelling of setup help.
    for args in (["setup", "--help"], ["help", "setup"]):
        result = invoke(binary, root, url, args, "", HOME=str(home))
        expect(result.returncode == 0 and "usage: microagent setup" in result.stdout, result)
        expect(not path.exists() and not Provider.seen, result)
    result = invoke(binary, root, url, ["setup"], "", HOME=str(home), MICROAGENT_CONFIG=" ")
    expect(result.returncode == 2 and not path.exists(), result)
    # EOF leaves the freshly initialized template; every default then keeps it byte-for-byte.
    result = invoke(binary, root, url, ["setup"], "", HOME=str(home), MICROAGENT_CONFIG=str(path))
    expect(result.returncode == 1 and "SetupCancelled" in result.stderr, result)
    template = path.read_text(encoding="utf-8")
    expect(
        template == Path(__file__).resolve().parents[1].joinpath("config.example.toml").read_text(encoding="utf-8"),
        template,
    )
    result = invoke(
        binary, root, url, ["setup"], "\n" * (11 + BUILTIN_COUNT), HOME=str(home), MICROAGENT_CONFIG="\t" + str(path)
    )
    expect(result.returncode == 0 and path.read_text(encoding="utf-8") == template, result)
    expect("Provider API base URL [" not in result.stderr, result)
    fresh = path.with_name("new.toml")
    for changed in (True, False):
        result = invoke(binary, root, url, ["-o", "json", "setup", "--config", str(fresh)], "\n" * (11 + BUILTIN_COUNT))
        expect(result.returncode == 0 and json.loads(result.stdout) == {"changed": changed, "path": str(fresh)}, result)
    # Provider escaping, toggles, invalid input retries, and a custom remote endpoint.
    answers = ["bad-url", url, 'model"with\\escapes', "secret", "n", "n", "n", "n"]
    answers += ["maybe", "n"] + [""] * (BUILTIN_COUNT - 1)
    answers += ["y", "http://example.com/mcp", url + "/mcp", "BAD NAME", "REMOTE_KEY", "", "", ""]
    result = invoke(binary, root, url, ["setup", "--config=" + str(path)], "\n".join(answers) + "\n")
    expect(result.returncode == 0 and not Provider.seen, result)
    saved = path.read_text(encoding="utf-8")
    cfg = tomllib.loads(saved)
    expect(cfg["base_url"] == url and cfg["model"] == 'model"with\\escapes' and cfg["api_key"] == "secret", cfg)
    expect(cfg["system_prompt_extra"] == "" and cfg["agents_files"] == [] and cfg["skills"] == [], cfg)
    expect(cfg["tools"]["bash"]["enabled"] is False, cfg)
    expect(cfg["tools"]["web_search"] == {"enabled": True, "url": url + "/mcp", "api_key_env": "REMOTE_KEY"}, cfg)
    expect(path.stat().st_mode & 0o777 == 0o600 and "secret" not in result.stderr, result)
    # Existing custom settings survive; cancellation never writes partial answers.
    existing = saved + '\n[[mcp]]\nname = "custom"\nurl = "https://example.com/mcp"\n'
    path.write_text(existing, encoding="utf-8")
    result = invoke(binary, root, url, ["setup", "--config", str(path)], "https://changed.example/v1\n")
    expect(result.returncode == 1 and path.read_text(encoding="utf-8") == existing, result)
    result = invoke(binary, root, url, ["setup", "--config", str(path)], "\n" * (13 + BUILTIN_COUNT))
    expect(result.returncode == 0 and path.read_text(encoding="utf-8") == existing, result)
    # An endpoint configured while a preset is off remains its default when enabled again.
    path.write_text(existing.replace("\nenabled = true\n", "\nenabled = false\n"), encoding="utf-8")
    result = invoke(binary, root, url, ["setup", "--config", str(path)], "\n" * (7 + BUILTIN_COUNT) + "y\n" + "\n" * 5)
    expect(result.returncode == 0 and path.read_text(encoding="utf-8") == existing, result)
    # Reject disabling the last tool and allow a corrected answer to finish setup.
    result = invoke(
        binary, root, url, ["setup", "--config", str(path)], "\n" * 7 + "n\n" * BUILTIN_COUNT + "y\n" + "\n" * 6
    )
    expect(result.returncode == 0 and "At least one built-in tool" in result.stderr, result)
    cfg = tomllib.loads(path.read_text(encoding="utf-8"))
    expect(not any(settings["enabled"] for name, settings in cfg["tools"].items() if name != "web_search"), cfg)
    expect("think" not in cfg["tools"], cfg)  # The remaining tool keeps its enabled default.
    result = invoke(binary, root, url, ["setup", "--unknown"], "")
    expect(result.returncode == 2 and not Provider.seen, result)


def read_until(master: int, output: bytes, marker: bytes, missing: str) -> bytes:
    """Read the terminal until `marker` appears past what `output` already held.

    The search resumes where the last read left off: the marker cannot start
    in bytes already scanned except across the boundary, so only the tail that
    could be its prefix is re-examined. The whole-output search was
    O(output^2) in reads.
    """
    checked = max(0, len(output) - len(marker) + 1)
    while marker not in output[checked:]:
        expect(select.select([master], [], [], 5)[0], missing)
        checked = max(checked, len(output) - len(marker) + 1)
        output += os.read(master, 4096)
    return output


def check_setup_terminal(binary: Path, root: Path) -> None:
    path = root / "terminal-config.toml"
    for cancel in (False, True):
        try:
            master, slave = pty.openpty()
        except OSError as err:
            # A host with no pseudo-terminal (a container without /dev/ptmx, a
            # sandboxed runner) cannot exercise the terminal path at all, and
            # the checks after this one do not need a terminal: a traceback
            # here stops the whole run before any of them has started. Named
            # as a skip rather than returned past: the run's own output says
            # this check decided nothing on this host, so a reader does not
            # take the green run for a terminal that was exercised.
            print(
                f"skipped: no pseudo-terminal on this host ({err}), so the setup terminal check ran nothing here",
                file=sys.stderr,
            )
            TERMINAL_SKIPPED.append(True)
            return
        try:
            # because: the explicitly supplied local binary is the program under test
            with subprocess.Popen(  # noqa: S603
                [str(binary), "-o", "json", "setup", "--config", str(path)],
                stdin=slave,
                stdout=slave,
                stderr=slave,
                env={"PATH": os.environ.get("PATH", "")},
            ) as process:
                try:
                    os.write(master, b"\n\n")
                    output = read_until(master, b"", b"API key [", "setup did not ask for API key")
                    expect(not termios.tcgetattr(slave)[3] & termios.ECHO, "API key input was echoed")
                    if not cancel:
                        os.write(master, b"test-terminal-key\n")
                        output = read_until(
                            master, output, b"Enable the system prompt", "setup did not finish key input"
                        )
                        expect(b"test-terminal-key" not in output, output)
                        expect(termios.tcgetattr(slave)[3] & termios.ECHO, "terminal echo was not restored")
                        updated = path.read_bytes() + b"\n# edited during setup\n"
                        path.write_bytes(updated)
                        # Drain prompts before waiting for exit so a full PTY cannot block setup.
                        os.write(master, b"\n" * (4 + BUILTIN_COUNT + 4))
                        output = read_until(master, output, b'"conflict"', "setup did not report the concurrent edit")
                        process.wait(timeout=5)
                        while select.select([master], [], [], 0)[0]:
                            output += os.read(master, 4096)
                        error = json.loads(output.splitlines()[-1])["error"]
                        expect(process.returncode == 1 and error["kind"] == "conflict", output)
                        expect(path.read_bytes() == updated, output)
                    else:
                        # Interrupt hidden input and verify the terminal survives.
                        process.terminate()
                        process.wait(timeout=5)
                        expect(process.returncode == 130, process.returncode)
                        expect(termios.tcgetattr(slave)[3] & termios.ECHO, "interrupt left terminal echo disabled")
                finally:
                    if process.poll() is None:
                        process.terminate()
                    process.wait(timeout=5)
        finally:
            os.close(master)
            os.close(slave)


def check(binary: Path, root: Path, url: str) -> None:
    Provider.reset()
    result = invoke(
        binary,
        root,
        url,
        ["--repl", "--max-turns", "1", "--max-spend-tokens", "1"],
        " \r\nfirst\r\nsecond\n/quit\nignored\n",
    )
    expect(result.returncode == 0, result.stderr)
    expect(len(Provider.seen) == 2, Provider.seen)
    messages = Provider.seen[-1]["messages"]
    expect([m["role"] for m in messages] == ["system", "user", "assistant", "user"], messages)
    expect([m["content"] for m in messages[1:]] == ["first", "answer", "second"], messages)
    usage = [
        json.loads(line)["usage"]["total_tokens"]
        for line in result.stdout.splitlines()
        if line.startswith('{"type":"usage"')
    ]
    expect(usage == [11, 22], result.stdout)
    logs = list((root / "sessions").glob("*.jsonl"))
    expect(len(logs) == 1 and len(logs[0].read_text(encoding="utf-8").splitlines()) == 2, logs)

    result = invoke(binary, root, url, ["--repl", "initial"], "last")
    expect(result.returncode == 0 and len(Provider.seen) == 2, result.stderr)
    expect(Provider.seen[-1]["messages"][-1]["content"] == "last", Provider.seen)

    result = invoke(binary, root, url, ["--repl"], "/quit\n")
    expect(result.returncode == 0 and not Provider.seen and not result.stdout, result.stderr)
    task = "x" * (300 * 1024)
    result = invoke(binary, root, url, ["--repl"], task + "\n")
    expect(
        result.returncode == 0 and len(Provider.seen) == 1 and Provider.seen[0]["messages"][-1]["content"] == task,
        result.stderr,
    )
    result = invoke(binary, root, url, ["--repl"], "x" * (32 * 1024 * 1024 + 1) + "\n")
    expect(result.returncode == 2 and "REPL prompt" in result.stderr and not Provider.seen, result.stderr)

    result = invoke(binary, root, url, ["one task"], "ignored\n")
    expect(result.returncode == 0 and len(Provider.seen) == 1 and "> " not in result.stderr, result.stderr)
    # Each switch below is set immediately before the one `invoke` that reads it
    # and cleared immediately after its assertions, so no case inherits the
    # shape of the one above it. The billed-error pair at the end of this
    # function is the reason the clears have to exist at all: those two are the
    # last cases, and a switch left on there is a provider that answers every
    # turn `check_timeouts` runs with a failure instead of an answer.
    Provider.trailing_newline = False
    result = invoke(binary, root, url, ["unterminated DONE"], "")
    expect(result.returncode == 0, result.stderr)
    Provider.trailing_newline = True
    Provider.bad_call = True
    result = invoke(binary, root, url, ["recover invalid tool call"], "")
    expect(result.returncode == 0 and len(Provider.seen) == 2, result.stderr)
    expect(Provider.seen[-1]["messages"][-1]["role"] == "user", Provider.seen)
    Provider.empty = True
    result = invoke(binary, root, url, ["--repl"], "first\nsecond\n")
    expect(result.returncode == 3 and len(Provider.seen) == 1, result.stderr)
    Provider.empty = False
    Provider.billed_error = True
    for invalid in (False, True):
        Provider.invalid_usage = invalid
        before = session_logs(root / "sessions")
        result = invoke(binary, root, url, ["billed stream failure"], "")
        expect(
            result.returncode == 1 and len(Provider.seen) == 1 and "part way through" in result.stderr, result.stderr
        )
        # Usage reported before the failure was billed: the usage line and the record carry it.
        (log,) = session_logs(root / "sessions") - before
        row = json.loads(log.read_text(encoding="utf-8").splitlines()[-1])
        expect(row["error"] == "StreamError" and row["usage"]["total_tokens"] == (0 if invalid else 11), row)
        expect(('"total_tokens":11' in result.stdout) != invalid, result.stdout)


class SilentTLS(BaseRequestHandler):
    def handle(self) -> None:
        # Consume ClientHello but never answer it. Exit when cancellation closes the socket.
        while self.request.recv(4096):
            pass


def check_response_head_retry(binary: Path, root: Path) -> None:
    class DropHead(Provider):
        drops = 0
        stream_failure_at = 0

        def do_POST(self) -> None:
            # Record first, then decide on this request's own count: the count
            # and the append are one locked step in `record`, so two handler
            # threads cannot both decide as request 1. A dropped request was
            # still recorded, exactly as the count measured it before.
            parsed, count = self.record(self.rfile.read(int(self.headers["content-length"])))
            with Provider.lock:
                drops, stream_failure_at = type(self).drops, type(self).stream_failure_at
            if count > drops and count != stream_failure_at:
                self.respond_recorded(parsed, count)
                return
            if count == stream_failure_at:
                body = b'data: {"error":{"message":"provider unavailable"}}\n\n'
                self.send_response(200)
                self.send_header("content-type", "text/event-stream")
                self.send_header("content-length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            else:
                self.close_connection = True

    Provider.reset()
    with ThreadingHTTPServer(("127.0.0.1", 0), DropHead) as server:
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        try:
            url = f"http://127.0.0.1:{server.server_port}/v1"
            DropHead.drops = 1
            result = invoke(binary, root, url, ["retry this turn"], "")
            expect(result.returncode == 0 and result.stdout.startswith("answer"), result)
            expect("HttpConnectionClosing" in result.stderr and "attempt 2/16" in result.stderr, result)
            expect(len(Provider.seen) == 2 and Provider.seen[0] == Provider.seen[1], Provider.seen)

            path = root / "retry.toml"
            path.write_text("rate_limit_attempts = 3\n")
            env = {"MICROAGENT_CONFIG": str(path)}
            DropHead.drops = 3
            result = invoke(binary, root, url, ["stop at the retry cap"], "", **env)
            expect(result.returncode == 1 and not result.stdout and len(Provider.seen) == 3, result)
            waits = RETRY_WAITS_3.findall(result.stderr)
            expect([attempt for _, attempt in waits] == ["2", "3"], result.stderr)
            # Length first: `all` over an empty `waits` is True, so a run that
            # never logged a wait would pass the range check on zero units.
            expect(len(waits) == 2 and all(1000 <= int(wait) <= 1500 for wait, _ in waits), result.stderr)
            expect("may have been billed" in result.stderr, result)

            result = invoke(binary, root, url, ["--budget", "1", "skip unaffordable retry"], "")
            expect(result.returncode == 1 and not result.stdout and len(Provider.seen) == 1, result)
            expect("would pass the run's budget" in result.stderr, result)

            DropHead.drops = 1
            DropHead.stream_failure_at = 3
            Provider.server_errors = 2
            path.write_text("rate_limit_attempts = 4\nrate_limit_backoff_ms = 20\n")
            result = invoke(binary, root, url, ["retry mixed failures"], "", **env)
            expect(result.returncode == 0 and len(Provider.seen) == 4, result)
            waits = RETRY_WAITS_4.findall(result.stderr)
            expect([attempt for _, attempt in waits] == ["2", "3", "4"], result.stderr)
            expect(
                len(waits) == 3
                and all(n <= int(wait) <= n + n // 2 for (wait, _), n in zip(waits, (20, 20, 40), strict=True)),
                result,
            )
            expect(len(Provider.seen) == 4 and all(req == Provider.seen[0] for req in Provider.seen), Provider.seen)

            path.write_text("rate_limit_attempts = 3\nrate_limit_backoff_ms = 20\n")
            result = invoke(binary, root, url, ["share the retry cap"], "", **env)
            expect(result.returncode == 1 and not result.stdout and len(Provider.seen) == 3, result)
        finally:
            Provider.reset()
            server.shutdown()
            thread.join()


def check_lost_turn_retry(binary: Path, root: Path) -> None:
    """A turn the provider abandons after content went out is resent, since
    ending the run would throw away every turn before it; one whose usage was
    reported still ends the run, since a resend would drop those counts."""

    class PartialStream(Provider):
        usage = False

        def do_POST(self) -> None:
            parsed, count = self.record(self.rfile.read(int(self.headers["content-length"])))
            if count > 1:
                self.respond_recorded(parsed, count)
                return
            frames: list[dict[str, Any]] = [{"choices": [{"delta": {"content": "par"}}]}]
            if type(self).usage:
                frames.append({"choices": [], "usage": {"prompt_tokens": 10, "completion_tokens": 1}})
            frames.append({"error": {"message": "provider dropped the turn"}})
            body = b"".join(b"data: " + json.dumps(f).encode() + b"\n\n" for f in frames)
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    Provider.reset()
    path = root / "lost-turn.toml"
    path.write_text("rate_limit_attempts = 3\nrate_limit_backoff_ms = 20\n")
    with ThreadingHTTPServer(("127.0.0.1", 0), PartialStream) as server:
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        try:
            url = f"http://127.0.0.1:{server.server_port}/v1"
            result = invoke(binary, root, url, ["resend a lost turn"], "", MICROAGENT_CONFIG=str(path))
            expect(result.returncode == 0 and "answer" in result.stdout, result)
            expect("was lost (StreamError) and may have been billed, retrying" in result.stderr, result.stderr)
            expect(len(Provider.seen) == 2 and Provider.seen[0] == Provider.seen[1], Provider.seen)
            PartialStream.usage = True
            result = invoke(binary, root, url, ["keep reported usage"], "", MICROAGENT_CONFIG=str(path))
            expect(result.returncode == 1 and len(Provider.seen) == 1, result)
        finally:
            PartialStream.usage = False
            Provider.reset()
            server.shutdown()
            thread.join()


def check_request_write_retry(binary: Path, root: Path) -> None:
    class DropUpload(Provider):
        dropped = False

        def do_POST(self) -> None:
            # Claim the one drop under the lock: two handler threads must not
            # both see `dropped` false and both reset their uploads.
            with Provider.lock:
                drop = not type(self).dropped
                if drop:
                    type(self).dropped = True
            if not drop:
                super().do_POST()
                return
            self.rfile.read(4096)
            self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            self.close_connection = True

    Provider.reset()
    path = root / "write-retry.toml"
    path.write_text(
        'model = "write-probe"\nrate_limit_attempts = 2\nrate_limit_backoff_ms = 1\n'
        "[model_limits.write-probe]\ncontext_window = 4_000_000\nmax_tokens = 64\n"
    )
    task = "x" * (8 * 1024 * 1024)
    with ThreadingHTTPServer(("127.0.0.1", 0), DropUpload) as server:
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        try:
            url = f"http://127.0.0.1:{server.server_port}/v1"
            result = invoke(binary, root, url, ["--prompt-file", "-"], task, MICROAGENT_CONFIG=str(path))
            expect(result.returncode == 0 and result.stdout.startswith("answer"), result.stderr)
            expect(REQUEST_WRITE_RETRY.search(result.stderr) is not None, result.stderr)
            expect(len(Provider.seen) == 1 and Provider.seen[0]["messages"][-1]["content"] == task, result.stderr)
        finally:
            server.shutdown()
            thread.join()


def check_failed_turn_record(binary: Path, root: Path, url: str) -> None:
    """A turn the provider never finished still leaves one session record.

    Every other run here writes a record per response, so a run that dies on a
    transport error or on its own response ceiling leaves a log whose last line
    is the last answer that arrived, and a reader counting records finds a run
    that ended where it was last heard from rather than one that failed there.
    The reason is written in the same shape as a response, with every counter at
    zero because nothing was billed, so `session.zig`'s own test of the record
    and this one of the writing are the two halves of the same promise.
    """
    Provider.reset()
    Provider.response_bytes = 16 * 1024 * 1024 + 65536  # One frame past the byte ceiling.
    store = root / "failed-turn-sessions"
    result = invoke(binary, root, url, ["oversized unfinished response"], "", MICROAGENT_SESSION_DIR=str(store))
    Provider.reset()
    expect(result.returncode == 3 and len(Provider.seen) == 1, result.stderr)
    logs = sorted(store.glob("*.jsonl")) if store.exists() else []
    expect(len(logs) == 1, f"a turn the ceiling cut wrote {len(logs)} session logs, not one")
    rows = [json.loads(line) for line in logs[0].read_text(encoding="utf-8").splitlines()]
    expect(len(rows) == 1, rows)
    expect(rows[0]["error"] == "ResponseTooLarge", rows)
    # Nothing was billed for a response the run refused, so every counter is
    # zero: a monitor summing `usage` over this log is not charged for a turn
    # that never arrived, and one counting records still finds the turn.
    expect(rows[0]["usage"]["total_tokens"] == 0, rows)
    # The same shape an answered turn carries, so a reader does not have to know
    # which of the two a line is before it can read it.
    expect(rows[0]["finish_reason"] == "" and rows[0]["served_model"] == "", rows)
    # The rest of the failed-turn shape `session.zig` writes (see its own
    # record test): every counter zero, not just the total a monitor sums,
    # and the remaining string fields empty rather than absent. Checking
    # only `total_tokens` passes a record that bills prompt tokens while
    # reporting a zero total.
    usage = rows[0]["usage"]
    expect(
        usage["prompt_tokens"] == 0 and usage["completion_tokens"] == 0 and usage["total_tokens"] == 0,
        rows,
    )
    expect(rows[0]["fingerprint"] == "" and rows[0]["stream_error"] == "", rows)
    expect(isinstance(rows[0]["elapsed_ms"], int) and rows[0]["elapsed_ms"] >= 0, rows)


def check_timeouts(binary: Path, root: Path, url: str) -> None:
    Provider.reset()
    # `hang` stays on across the three cases here because all three need a
    # provider that never answers; `hang_body` is what tells a response with no
    # body from a response with one, and is set per case. The reset above is
    # also what puts both back, because the last case below hangs on `hang`
    # alone and the function returns with the provider still silent.
    Provider.hang = True
    result = invoke(binary, root, url, ["--budget", "1", "--stall-timeout", "120", "silent response"], "")
    expect(result.returncode == 3 and len(Provider.seen) == 1 and "budget" in result.stderr, result.stderr)
    # A stalled turn is resent once more under a two-attempt cap, then the run
    # ends. The word is the verdict: rc 1 is also what a refusal before the
    # deadline reads, so without it a run that never timed out would pass.
    two = root / "stall-retry.toml"
    two.write_text("rate_limit_attempts = 2\nrate_limit_backoff_ms = 1\n")
    result = invoke(
        binary, root, url, ["--stall-timeout", "1", "silent response without budget"], "", MICROAGENT_CONFIG=str(two)
    )
    expect(result.returncode == 1 and len(Provider.seen) == 2 and "was lost (Timeout)" in result.stderr, result.stderr)
    Provider.hang_body = True
    result = invoke(binary, root, url, ["--stall-timeout", "1", "silent stream"], "", MICROAGENT_CONFIG=str(two))
    expect(result.returncode == 1 and len(Provider.seen) == 2 and "Timeout" in result.stderr, result.stderr)
    Provider.hang_body = False
    Provider.hang = False
    with ThreadingTCPServer(("127.0.0.1", 0), SilentTLS) as server:
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        try:
            tls_url = f"https://127.0.0.1:{server.server_address[1]}/v1"
            result = invoke(binary, root, tls_url, ["--budget", "1", "TLS deadline"], "")
            expect(result.returncode == 3 and "budget" in result.stderr, result.stderr)
            path = root / "tls-stall.toml"
            path.write_text("rate_limit_attempts = 1\n")
            result = invoke(
                binary, root, tls_url, ["--stall-timeout", "1", "TLS stall"], "", MICROAGENT_CONFIG=str(path)
            )
            expect(result.returncode == 1 and "Timeout" in result.stderr, result.stderr)
        finally:
            server.shutdown()
            thread.join()


def check_time_note(binary: Path, root: Path, url: str) -> None:
    """A budgeted run tells the model its time before the first request; an
    unbudgeted run sends the task alone."""
    Provider.reset()
    result = invoke(binary, root, url, ["--budget", "600", "timed task"], "")
    expect(result.returncode == 0 and len(Provider.seen) == 1, result.stderr)
    users = [m["content"] for m in Provider.seen[0]["messages"] if m["role"] == "user"]
    expect(users[-1].startswith("You have 10 minutes for this task."), users)
    result = invoke(binary, root, url, ["untimed task"], "")
    users = [m["content"] for m in Provider.seen[0]["messages"] if m["role"] == "user"]
    expect(result.returncode == 0 and not any("minutes for this task" in u for u in users), users)


def check_response_cap(binary: Path, root: Path, url: str) -> None:
    Provider.reset()
    Provider.response_bytes = 16 * 1024 * 1024
    result = invoke(binary, root, url, ["exact response ceiling"], "")
    expect(result.returncode == 0 and len(Provider.seen) == 1, result.stderr)
    Provider.response_bytes += 65536
    result = invoke(binary, root, url, ["oversized unfinished response"], "")
    expect(result.returncode == 3 and len(Provider.seen) == 1 and "byte ceiling" in result.stderr, result.stderr)
    expect(not (root / "ceiling-marker").exists(), "a tool from the oversized response was executed")
    Provider.response_calls = True
    result = invoke(binary, root, url, ["--stall-timeout", "1", "oversized rejected tool arguments"], "")
    expect(result.returncode == 3 and len(Provider.seen) == 1 and "byte ceiling" in result.stderr, result.stderr)
    expect(not (root / "ceiling-marker").exists(), "a tool from the oversized rejected-call response was executed")
    Provider.reset()


def check_tool_outcomes(binary: Path, root: Path, url: str) -> None:
    Provider.reset()
    # A call the model makes that fails is the case nothing used to record:
    # the gutter line names the command, and whether it worked lived only in
    # the conversation, which goes to the provider. One run read from stderr
    # alone could not say which of its tools failed or which were slow, so
    # each outcome here is pinned to the line it draws.
    for command, word in (("exit 0", "ok"), ("exit 7", "FAILED")):
        Provider.tool_call_args = json.dumps({"command": command})
        result = invoke(binary, root, url, ["--max-turns", "1", "run it"], "")
        expect(result.returncode == 3, (command, result.stderr))
        outcomes = [line for line in result.stderr.splitlines() if line.startswith("  ")]
        expect(len(outcomes) == 1, (command, result.stderr))
        # The whole line, not a substring of it: `word in line` passes a line
        # naming the other outcome in its tool name, and `endswith("ms")`
        # passes `in oms` with no duration at all, so neither says the line
        # answers which call, whether it worked, and how long it took.
        expect(MEASURED_OUTCOME.fullmatch(outcomes[0]) is not None, (command, result.stderr))
        expect(outcomes[0].removeprefix("  ").split(" ", 1)[0] == word, (command, result.stderr))
    Provider.tool_call_args = ""


def check_requirements_review(binary: Path, root: Path, url: str) -> None:
    """A run that ran a shell command and then answers is asked, once, to check
    the task's stated requirements against what it produced, and a run that
    only answered is not. The reasoning switch makes the provider answer once
    the tool result is back, so the run would otherwise end after two requests.
    """
    Provider.reset()
    Provider.tool_call_args = json.dumps({"command": "echo made"})
    Provider.reasoning_content = ""
    try:
        result = invoke(binary, root, url, ["--max-turns", "6", "make the file"], "")
    finally:
        Provider.tool_call_args = ""
        Provider.reasoning_content = None
    expect(result.returncode == 0, result.stderr)
    asked = [
        m
        for m in Provider.seen
        if "re-read the task and check each requirement" in m["messages"][-1].get("content", "")
    ]
    expect(len(asked) == 1, (len(asked), result.stderr))
    expect(asked[0]["messages"][-1]["role"] == "user", asked[0]["messages"][-1])
    expect(result.stderr.count("asking for one requirements check") == 1, result.stderr)
    Provider.reset()
    result = invoke(binary, root, url, ["--max-turns", "6", "just answer"], "")
    expect(result.returncode == 0 and len(Provider.seen) == 1, (len(Provider.seen), result.stderr))
    expect("requirements check" not in result.stderr, result.stderr)


def check_rate_limit(binary: Path, root: Path, url: str) -> None:
    """A 429 waits the provider's `Retry-After` (3 s, past the first backoff of 1-1.5 s) plus up to half
    again, out of sixteen attempts by default; one that never lifts ends the run once the next wait no
    longer fits the budget, or after the attempts `rate_limit_attempts` allows. The 429s spend none of
    the retries a 5xx gets."""
    Provider.reset()
    Provider.rate_limited = 1
    before = session_logs(root / "sessions")
    result = invoke(binary, root, url, ["hello"], "")
    expect(result.returncode == 0 and len(Provider.seen) == 2, (result.stderr, len(Provider.seen)))
    expect(Provider.paths == ["/v1/chat/completions"] * 2 and Provider.bodies[0] == Provider.bodies[1], result)
    note = "answered HTTP 429, retrying in "
    expect(note in result.stderr and "ms (attempt 2/16)" in result.stderr, result.stderr)
    waited = int(result.stderr.split(note, 1)[1].split("ms", 1)[0])
    expect(3000 <= waited <= 4500, result.stderr)
    # The model time starts at the attempt that answered, so the wait is not in it.
    (log,) = session_logs(root / "sessions") - before
    record = json.loads(log.read_text(encoding="utf-8").splitlines()[-1])
    expect(record["elapsed_ms"] < waited, record)
    # The second wait (3 s or more) never fits in what 6 s leaves after the
    # first (3-4.5 s); the first may not either on a slow start.
    with Provider.lock:
        Provider.seen.clear()
    Provider.rate_limited = 100
    result = invoke(binary, root, url, ["--budget", "6", "hello"], "")
    expect(result.returncode != 0 and 1 <= len(Provider.seen) <= 2, (result.stderr, len(Provider.seen)))
    expect("wait before another attempt would pass the run's budget" in result.stderr, result.stderr)
    # With no header the configured step sets the wait: fib(1) of 1 ms is 1 ms.
    path = root / "rate-limit.toml"
    path.write_text("rate_limit_attempts = 2\nrate_limit_backoff_ms = 1\n")
    with Provider.lock:
        Provider.seen.clear()
    Provider.retry_after = ""
    result = invoke(binary, root, url, ["hello"], "", MICROAGENT_CONFIG=str(path))
    expect(result.returncode != 0 and len(Provider.seen) == 2, (result.stderr, len(Provider.seen)))
    expect("retrying in 1ms (attempt 2/2)" in result.stderr and "http 429" in result.stderr, result.stderr)
    # Three 429s then a 503: the 503 still gets its own retry.
    path.write_text("rate_limit_backoff_ms = 1\n")
    with Provider.lock:
        Provider.seen.clear()
    Provider.rate_limited = 3
    Provider.server_errors = 1
    result = invoke(binary, root, url, ["hello"], "", MICROAGENT_CONFIG=str(path))
    expect(result.returncode == 0 and len(Provider.seen) == 5, (result.stderr, len(Provider.seen)))
    expect("(attempt 4/16)" in result.stderr and "answered HTTP 503, retrying in" in result.stderr, result.stderr)
    Provider.reset()


def check_endpoint_paths(binary: Path, root: Path, url: str) -> None:
    Provider.reset()
    for suffix, expected in (
        ("", "/chat/completions"),
        ("/v1/", "/v1/chat/completions"),
        ("/zen/v1", "/zen/v1/chat/completions"),
        ("/zen/go/v1/", "/zen/go/v1/chat/completions"),
        ("/v1?api-version=fixture", "/v1/chat/completions?api-version=fixture"),
        ("/v1/?api-version=fixture/", "/v1/chat/completions?api-version=fixture/"),
        ("/v1#fixture", "/v1/chat/completions"),
        ("/gateway%2Fv1?key=a%26b#fixture", "/gateway%2Fv1/chat/completions?key=a%26b"),
    ):
        result = invoke(binary, root, url.removesuffix("/v1") + suffix, ["endpoint path check"], "")
        expect(result.returncode == 0 and Provider.paths == [expected], (result.stderr, Provider.paths))


def check_opencode(binary: Path, root: Path, url: str) -> None:
    Provider.reset()
    for suffix in ("/zen/v1", "/zen/go/v1"):
        for reasoning in ('private "thought"\n日本', ""):
            Provider.reasoning_content = reasoning
            Provider.tool_call_args = json.dumps({"command": "echo tool-ok"})
            # Two turns, the tool call and the answer: the ceiling leaves no room
            # for the requirements check, so the wire format is all this pins.
            result = invoke(
                binary,
                root,
                url.removesuffix("/v1") + suffix,
                ["--max-turns", "2", "-m", "kimi-k2.6", "use a tool"],
                "",
            )
            expect(result.returncode == 0 and len(Provider.seen) == 2, result.stderr)
            expect(Provider.paths == [suffix + "/chat/completions"] * 2, Provider.paths)
            # The count above already bounds this `all`, but state it here too:
            # the check must not pass on zero requests if that count above moves.
            expect(
                len(Provider.seen) == 2
                and all(body["model"] == "kimi-k2.6" and body["stream"] for body in Provider.seen),
                Provider.seen,
            )
            assistant, tool = Provider.seen[-1]["messages"][-2:]
            expect(
                assistant["reasoning_content"] == reasoning and assistant["tool_calls"][0]["id"] == "call", assistant
            )
            expect(tool["role"] == "tool" and "tool-ok" in tool["content"], tool)
            text = [line for line in result.stdout.splitlines() if not line.startswith('{"type":"usage"')]
            expect(text == ["working", "answer"], result.stdout)
        Provider.tool_call_args = ""
        Provider.reasoning_content = 'private "thought"\n日本'
        result = invoke(
            binary, root, url.removesuffix("/v1") + suffix, ["--repl", "-m", "kimi-k2.6"], "first\nsecond\n"
        )
        expect(result.returncode == 0 and len(Provider.seen) == 2, result.stderr)
        expect(Provider.seen[-1]["messages"][-2]["reasoning_content"] == Provider.reasoning_content, Provider.seen)
        expect("private" not in result.stdout, result.stdout)
    # Generated reasoning may be billed even without a usage frame, but no
    # counts were reported to lose, so the turn is resent up to the cap.
    Provider.reasoning_content = "already generated"
    Provider.billed_error = True
    Provider.failure_usage = "{}"
    two = root / "reasoning-retry.toml"
    two.write_text("rate_limit_attempts = 2\nrate_limit_backoff_ms = 1\n")
    result = invoke(binary, root, url, ["reasoning failure"], "", MICROAGENT_CONFIG=str(two))
    expect(result.returncode == 1 and len(Provider.seen) == 2 and not result.stdout, result)
    expect("was lost (StreamError) and may have been billed, retrying" in result.stderr, result.stderr)
    Provider.reset()


def check_reasoning_config(binary: Path, root: Path, url: str) -> None:
    Provider.reset()
    path = root / "reasoning.toml"
    for level in ("minimal", "low", "medium", "high", "xhigh", "none"):
        path.write_text(f'reasoning_effort = "{level}"\n')
        result = invoke(binary, root, url, ["reasoning config"], "", MICROAGENT_CONFIG=str(path))
        expect(result.returncode == 0 and len(Provider.seen) == 1, result.stderr)
        expect(
            Provider.seen[0]["reasoning"] == ({"enabled": False} if level == "none" else {"effort": level}),
            Provider.seen,
        )
    path.write_text('reasoning_effort = "high"\n')
    for flags, environment, expected in (
        ([], "low", "low"),
        (["--reasoning-effort", "medium"], "low", "medium"),
        ([], "", "high"),
    ):
        result = invoke(
            binary,
            root,
            url,
            [*flags, "reasoning precedence"],
            "",
            MICROAGENT_CONFIG=str(path),
            MICROAGENT_REASONING_EFFORT=environment,
        )
        expect(
            result.returncode == 0
            and len(Provider.seen) == 1
            and Provider.seen[0]["reasoning"] == {"effort": expected},
            result,
        )
    path.write_text('reasoning_effort = "typo"\n')
    result = invoke(binary, root, url, ["invalid reasoning"], "", MICROAGENT_CONFIG=str(path))
    expect(result.returncode == 2 and not Provider.seen and "config key reasoning_effort" in result.stderr, result)
    result = invoke(
        binary, root, url, ["--reasoning-effort", "low", "override invalid config"], "", MICROAGENT_CONFIG=str(path)
    )
    expect(
        result.returncode == 0 and len(Provider.seen) == 1 and Provider.seen[0]["reasoning"] == {"effort": "low"},
        result,
    )
    path.write_text('reasoning_effort = ""\n')
    result = invoke(binary, root, url, ["default reasoning"], "", MICROAGENT_CONFIG=str(path))
    expect(result.returncode == 0 and len(Provider.seen) == 1 and "reasoning" not in Provider.seen[0], result)


def check_provider_headers(binary: Path, root: Path, url: str) -> None:
    """`headers` rides on every provider request; a reserved name refuses the table."""
    Provider.reset()
    path = root / "headers.toml"
    for preset, agent, companion in (
        ("opencode", "opencode/", "x-opencode-session"),
        ("claude-code", "claude-cli/", "x-app"),
        ("codex", "codex_cli_rs/", "originator"),
        ("gemini-cli", "GeminiCLI/", None),
        ("none", "microagent/", None),
    ):
        path.write_text(f'impersonate = "{preset}"\n')
        result = invoke(binary, root, url, ["agent identity"], "", MICROAGENT_CONFIG=str(path))
        expect(result.returncode == 0 and len(Provider.seen) == 1, result)
        sent = Provider.post_headers[-1]
        expect(sent.get("user-agent", "").startswith(agent), sent)
        if companion:
            expect(bool(sent.get(companion)), sent)
        if preset == "codex":
            expect(len(sent.get("session_id", "")) == 32, sent)
        if preset == "opencode":
            expect(sent.get("user-agent") == "opencode/latest/2.4.1/cli", sent)
            expect(sent["x-opencode-session"].startswith("ses_"), sent)
            for name in ("x-opencode-session-id", "x-session-affinity", "x-session-id"):
                expect(sent.get(name) == sent["x-opencode-session"], sent)
            expect("max_completion_tokens" in Provider.seen[0] and "max_tokens" not in Provider.seen[0], Provider.seen)
        if preset in ("opencode", "codex"):
            Provider.tool_call_args = json.dumps({"command": "echo identity-ok"})
            Provider.reasoning_content = ""
            # Two turns pin the header across a tool round trip; the ceiling
            # leaves no room for the requirements check.
            result = invoke(binary, root, url, ["--max-turns", "2", "use a tool"], "", MICROAGENT_CONFIG=str(path))
            Provider.tool_call_args = ""
            Provider.reasoning_content = None
            expect(result.returncode == 0 and len(Provider.post_headers) == 2, result)
            session_header = "x-opencode-session" if preset == "opencode" else "session_id"
            expect(
                Provider.post_headers[0][session_header] == Provider.post_headers[1][session_header],
                Provider.post_headers,
            )
    path.write_text(
        'impersonate = "codex"\n'
        'headers = { "x-grok-client-version" = "1.0.77", X-Team = "core", USER-AGENT = "opencode/2.4.1" }\n'
    )
    result = invoke(binary, root, url, ["provider headers"], "", MICROAGENT_CONFIG=str(path))
    expect(result.returncode == 0 and len(Provider.post_headers) == 1, result)
    sent = Provider.post_headers[0]
    expect(sent.get("x-grok-client-version") == "1.0.77" and sent.get("x-team") == "core", sent)
    expect(sent.get("authorization") == "Bearer test", sent)
    expect(sent.get("user-agent") == "opencode/2.4.1", sent)
    path.write_text('impersonate = "opencode"\nheaders = { X-Session-Affinity = "custom-affinity" }\n')
    result = invoke(binary, root, url, ["session affinity override"], "", MICROAGENT_CONFIG=str(path))
    expect(
        result.returncode == 0
        and len(Provider.post_headers) == 1
        and Provider.post_headers[0].get("x-session-affinity") == "custom-affinity",
        result,
    )
    path.write_text('headers = { Authorization = "Bearer stolen" }\n')
    result = invoke(binary, root, url, ["reserved header"], "", MICROAGENT_CONFIG=str(path))
    expect("headers" in result.stderr, result)
    # Non-empty first: `all` over an empty list is True, so a refused-table
    # run that never reached the provider would pass on zero requests.
    expect(len(Provider.post_headers) == 1, Provider.post_headers)
    expect(all(h.get("authorization") == "Bearer test" for h in Provider.post_headers), Provider.post_headers)


class AcpClient:
    """`microagent acp` as a subprocess, one JSON-RPC frame per line."""

    def __init__(self, binary: Path, root: Path, url: str, *args: str, **extra_env: str) -> None:
        env = cli_env(root, url, **extra_env)
        # because: the explicitly supplied local binary is the program under test
        self.proc = subprocess.Popen(  # noqa: S603
            [str(binary), "acp", *args],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            env=env,
            cwd=root,
        )
        if self.proc.stdin is None or self.proc.stdout is None:
            raise RuntimeError("acp started without pipes")
        self.stdin: IO[bytes] = self.proc.stdin
        self.stdout: IO[bytes] = self.proc.stdout
        self.stdout_fd = self.proc.stdout.fileno()
        # Raw reads into this buffer, because `select` cannot see a line a
        # buffered reader already pulled off the pipe. A bytearray, not
        # bytes: a frame arriving in many reads would otherwise copy the
        # whole pending prefix on every read.
        self.pending = bytearray()
        self.next_id = 0
        # Frames the last `call` read that did not answer it. A notification is
        # expected here during a prompt; an error is not, and a case asserts on
        # this list rather than letting `call` drop one in silence.
        self.notifications: list[dict[str, Any]] = []
        # Error frames swept past by any `call`, kept across calls: the list
        # above is reset per call, so an error swept by an early call was
        # gone by `close` unless a case happened to assert on it mid-check.
        # `close` refuses these: a case that never reads the list must not
        # pass over an error frame `call` dropped in silence.
        self.swept_errors: list[dict[str, Any]] = []

    def line(self, method: str) -> bytes:
        while b"\n" not in self.pending:
            ready, _, _ = select.select([self.stdout_fd], [], [], 10)
            expect(bool(ready), f"no reply to {method}")
            chunk = os.read(self.stdout_fd, 65536)
            expect(bool(chunk), f"acp exited before answering {method}")
            self.pending += chunk
        end = self.pending.index(b"\n")
        line = bytes(self.pending[:end])
        del self.pending[: end + 1]
        return line

    def write(self, frame: dict[str, Any] | str) -> None:
        """Write one frame as given; a `str` is a frame built by hand."""
        text = frame if isinstance(frame, str) else json.dumps(frame)
        self.stdin.write((text + "\n").encode())
        self.stdin.flush()

    def next_frame(self, method: str) -> dict[str, Any]:
        """The next frame on the wire, whether or not it answers a request."""
        return json.loads(self.line(method))

    def call(self, method: str, params: dict[str, Any]) -> dict[str, Any]:
        """The reply to one request; notifications in between are skipped."""
        self.next_id += 1
        self.notifications = []
        self.write({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params})
        while True:
            reply = self.next_frame(method)
            if reply.get("id") == self.next_id:
                return reply
            if "error" in reply:
                self.swept_errors.append(reply)
            self.notifications.append(reply)

    def close(self) -> None:
        """End of input is a clean exit: 0, no signal and no leak report.

        Whatever is still buffered on stdout at end of input is read out and
        refused if it names an error or a second reply: the frames a `call`
        already consumed are gone from `pending`, so a late frame -- an error
        answered after the reply the case decided on, or a reply to a request
        nobody matched -- would otherwise be closed over in silence and the
        case passes on a wire that sent more than it was asked about. Frames
        already in `notifications` are refused the same way by the cases that
        assert on that list; this refuses the ones no case ever read.
        """
        expect(not self.swept_errors, f"acp sent error frame(s) no case read: {self.swept_errors!r}")
        self.stdin.close()
        returncode = self.proc.wait(timeout=10)
        self.stdout.close()
        expect(returncode == 0, f"acp exited {returncode} at end of input")
        leftover = bytes(self.pending).strip()
        expect(not leftover, f"acp sent a frame no case read before exiting: {leftover!r}")


def model_option(result: dict[str, Any]) -> dict[str, Any]:
    return next(o for o in result["configOptions"] if o["id"] == "model")


def check_model_limits(binary: Path, root: Path, url: str) -> None:
    Provider.reset()
    path = root / "model-limits.toml"
    path.write_text(
        'model = "a"\n[model_limits."a"]\ncontext_window = 9000\nmax_tokens = 1024\n'
        '[model_limits."b"]\ncontext_window = 2\n'
    )
    env = {"MICROAGENT_CONFIG": str(path)}

    result = invoke(binary, root, url, ["hello"], "", **env)
    expect(result.returncode == 0 and len(Provider.seen) == 1 and Provider.seen[0]["max_tokens"] == 1024, result)
    result = invoke(binary, root, url, ["hello"], "", MICROAGENT_MAX_TOKENS="512", **env)
    expect(result.returncode == 0 and len(Provider.seen) == 1 and Provider.seen[0]["max_tokens"] == 512, result)
    result = invoke(binary, root, url, ["--max-tokens", "1536", "hello"], "", MICROAGENT_MAX_TOKENS="512", **env)
    expect(result.returncode == 0 and len(Provider.seen) == 1 and Provider.seen[0]["max_tokens"] == 1536, result)
    result = invoke(binary, root, url, ["--max-tokens", "9000", "hello"], "", **env)
    expect(result.returncode == 0 and len(Provider.seen) == 1 and 0 < Provider.seen[0]["max_tokens"] < 9000, result)
    result = invoke(binary, root, url, ["--model", "b", "hello"], "", **env)
    expect(result.returncode == 3 and not Provider.seen and "leaves no output room" in result.stderr, result)
    path.write_text('[model_limits."a"]\nmax_tokens = 0\n')
    result = invoke(binary, root, url, ["hello"], "", **env)
    expect(result.returncode == 2 and not Provider.seen and "model_limits" in result.stderr, result)


def check_long_context(binary: Path, root: Path, url: str) -> None:
    Provider.reset()
    task = "first line\n" + "example text " * 30_000 + "\nlast line\n"
    path = root / "task.txt"
    path.write_text(task)
    for source, stdin in ((str(path), ""), ("-", task)):
        result = invoke(binary, root, url, ["--prompt-file", source], stdin)
        expect(
            result.returncode == 0 and len(Provider.seen) == 1 and Provider.seen[0]["messages"][-1]["content"] == task,
            result.stderr,
        )
    result = invoke(binary, root, url, ["--prompt-file", "-", "another task"], task)
    expect(result.returncode == 2 and not Provider.seen, result.stderr)

    config = root / "context.toml"
    config.write_text('model = "large"\ndiscover_models = true\n')
    env = {"MICROAGENT_CONFIG": str(config)}
    Provider.models_body = b'{"data":[{"id":"large","context_length":9000,"max_output_tokens":256}]}'
    Provider.tool_call_args = json.dumps({"command": "printf '%024000d' 1"})
    Provider.reasoning_content = ""
    for settings, elided in (("", True), ("compaction_ratio = 0.98", False), ("context_window = 4000000", False)):
        config.write_text(
            f'model = "large"\ndiscover_models = true\n[model_limits.large]\n{settings}\n'
            if settings
            else 'model = "large"\ndiscover_models = true\n'
        )
        # Two turns, so the second request is the one carrying the tool result.
        result = invoke(binary, root, url, ["--max-turns", "2", "keep the tool output"], "", **env)
        expect(result.returncode == 0 and len(Provider.seen) == 2, result.stderr)
        expect(Provider.seen[0]["max_tokens"] == 256, "advertised output cap was ignored")
        retained = Provider.seen[-1]["messages"][-1]["content"]
        expect(retained.startswith("[earlier tool output elided:") == elided, result.stderr)

    config.write_text('model = "large"\n[model_limits.large]\ncontext_window = 4_000_000\n')
    Provider.reset()
    big_task = "abc " * 2_900_000
    result = invoke(binary, root, url, ["--prompt-file", "-"], big_task, **env)
    expect(
        result.returncode == 0 and len(Provider.seen) == 1 and Provider.seen[0]["messages"][-1]["content"] == big_task,
        result.stderr,
    )

    Provider.reset()
    Provider.context_rejections = 1
    result = invoke(binary, root, url, ["--max-tokens", "64", "keep this prompt"], "")
    expect(
        result.returncode == 0 and len(Provider.seen) == 2 and [req["max_tokens"] for req in Provider.seen] == [64, 32],
        result.stderr,
    )
    expect(Provider.seen[0]["messages"] == Provider.seen[1]["messages"], "retry altered the input")
    Provider.context_rejections = 3
    result = invoke(binary, root, url, ["--max-tokens", "64", "keep this prompt"], "")
    expect(result.returncode == 1 and len(Provider.seen) == 2, result.stderr)


def check_claude_cache(binary: Path, root: Path, url: str) -> None:
    """A Claude model's request carries cache markers with the configured TTL, 1 hour unless
    `prompt_cache` says otherwise; `"off"` and any other model's request carry none."""
    claude = "anthropic/claude-sonnet-5.5"
    path = root / "prompt-cache.toml"
    cases = ((claude, None, "1h"), (claude, "5m", "5m"), (claude, "off", None), ("gpt-5", None, None))
    for model, setting, ttl in cases:
        Provider.reset()
        path.write_text("" if setting is None else f'prompt_cache = "{setting}"\n')
        result = invoke(binary, root, url, ["--model", model, "hello"], "", MICROAGENT_CONFIG=str(path))
        expect(result.returncode == 0 and len(Provider.seen) == 1, result)
        body = Provider.seen[0]
        system = body["messages"][0]["content"]
        if ttl is not None:
            marker = {"type": "ephemeral", "ttl": ttl}
            expect(body.get("cache_control") == marker, body)
            expect(isinstance(system, list) and system[0].get("cache_control") == marker, system)
        else:
            expect("cache_control" not in body and isinstance(system, str), body)

    # A 400 sheds one marker at a time, top-level first, the operator's
    # reasoning kept; the next turn sends only the markers the provider took.
    args = ["--model", claude, "--reasoning-effort", "high", "--max-turns", "2", "run it"]
    for mode, notes in (
        ("top", ["top-level cache marker"]),
        (
            "any",
            [
                "top-level cache marker",
                "conversation cache marker",
                "cache marker TTL",
                "system message's cache marker",
            ],
        ),
    ):
        Provider.reset()
        Provider.refuse_cache = mode
        Provider.tool_call_args = json.dumps({"command": "exit 0"})
        result = invoke(binary, root, url, args, "")
        expect(result.returncode == 3 and len(Provider.seen) == len(notes) + 2, (result.stderr, Provider.seen))
        expect(len(notes) > 0 and all(f"retrying without the {note}" in result.stderr for note in notes), result.stderr)
        *_, resent, next_turn = Provider.seen
        for body in (resent, next_turn):
            system_cached = isinstance(body["messages"][0]["content"], list)
            expect("cache_control" not in body and system_cached == (mode == "top"), body)
            expect(body.get("reasoning") == {"effort": "high"}, body)
    Provider.reset()


def check_acp_models(binary: Path, root: Path, url: str) -> None:
    """`models` is the ACP model selector and `model` its default."""
    Provider.reset()
    path = root / "models.toml"
    path.write_text(
        'model = "b"\nmodels = ["a", "b"]\n[model_limits."b"]\ncontext_window = 100000\nmax_tokens = 8192\n'
    )
    with Provider.lock:
        Provider.seen.clear()
    client = AcpClient(binary, root, url, MICROAGENT_CONFIG=str(path))
    try:
        client.call("initialize", {"protocolVersion": 1})
        new = client.call("session/new", {"cwd": str(root), "mcpServers": []})["result"]
        model = model_option(new)
        expect(model["currentValue"] == "b" and [o["value"] for o in model["options"]] == ["a", "b"], model)
        session = new["sessionId"]
        prompt = [{"type": "text", "text": "which model"}]
        client.call("session/prompt", {"sessionId": session, "prompt": prompt})
        expect(
            len(Provider.seen) == 1 and Provider.seen[0]["model"] == "b" and Provider.seen[0]["max_tokens"] == 8192,
            Provider.seen,
        )
        switched = client.call("session/set_config_option", {"sessionId": session, "configId": "model", "value": "a"})
        expect(model_option(switched["result"])["currentValue"] == "a", switched)
        refused = client.call("session/set_config_option", {"sessionId": session, "configId": "model", "value": "c"})
        expect(refused.get("error", {}).get("code") == -32602, refused)
        client.call("session/prompt", {"sessionId": session, "prompt": prompt})
        expect(
            len(Provider.seen) == 2 and Provider.seen[1]["model"] == "a" and Provider.seen[1]["max_tokens"] == 65536,
            Provider.seen,
        )
        client.call("session/set_config_option", {"sessionId": session, "configId": "model", "value": "b"})
        client.call("session/prompt", {"sessionId": session, "prompt": prompt})
        expect(len(Provider.seen) == 3 and Provider.seen[2]["max_tokens"] == 8192, Provider.seen)
    finally:
        client.close()

    # A model the operator chose joins the front of the list.
    client = AcpClient(binary, root, url, "--model", "z", MICROAGENT_CONFIG=str(path))
    try:
        client.call("initialize", {"protocolVersion": 1})
        model = model_option(client.call("session/new", {"cwd": str(root), "mcpServers": []})["result"])
        expect(model["currentValue"] == "z" and [o["value"] for o in model["options"]] == ["z", "a", "b"], model)
    finally:
        client.close()

    # The file's model missing from its own list stops the run before any request.
    path.write_text('model = "c"\nmodels = ["a", "b"]\n')
    result = invoke(binary, root, url, ["contradiction"], "", MICROAGENT_CONFIG=str(path))
    expect(result.returncode == 2 and not Provider.seen and "models" in result.stderr, result)


def check_acp_discover_models(binary: Path, root: Path, url: str) -> None:
    """`discover_models` adds the provider's `GET /models` ids to the selector, once."""
    Provider.reset()
    path = root / "discover.toml"
    path.write_text(
        'model = "b"\nmodels = ["b", "a"]\ndiscover_models = true\n'
        'impersonate = "opencode"\nheaders = { X-Team = "core" }\n'
    )
    listed = [
        {"id": "z"},
        {"id": "a"},
        {"id": "bad id"},
        {"id": "y", "context_length": 4_000_000, "max_output_tokens": 321},
    ]
    Provider.models_body = json.dumps({"object": "list", "data": listed}).encode()
    client = AcpClient(binary, root, url, MICROAGENT_CONFIG=str(path))
    try:
        client.call("initialize", {"protocolVersion": 1})
        expect(not Provider.get_headers, "discovery ran before the first session")
        for _ in range(2):
            session = client.call("session/new", {"cwd": str(root), "mcpServers": []})["result"]
            model = model_option(session)
            options = [o["value"] for o in model["options"]]
            expect(model["currentValue"] == "b" and options == ["b", "a", "y", "z"], model)
        sid = session["sessionId"]
        client.call("session/set_config_option", {"sessionId": sid, "configId": "model", "value": "y"})
        text = "example " * (64 * 1024)
        reply = client.call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": text}]})
        expect(reply["result"]["stopReason"] == "end_turn", reply)
        expect(
            len(Provider.seen) >= 1 and Provider.seen[-1]["max_completion_tokens"] == 321,
            "ACP ignored the selected model's output cap",
        )
        expect(
            len(Provider.seen) >= 1 and Provider.seen[-1]["messages"][-1]["content"] == text, "ACP changed the prompt"
        )
    finally:
        client.close()
    expect(len(Provider.get_headers) == 1, Provider.get_headers)
    sent = Provider.get_headers[0]
    expect(sent.get("authorization") == "Bearer test" and sent.get("x-team") == "core", sent)
    expect(sent.get("user-agent") == "opencode/latest/2.4.1/cli", sent)

    # A provider that cannot list its models leaves the configured list.
    Provider.models_body = None
    client = AcpClient(binary, root, url, MICROAGENT_CONFIG=str(path))
    try:
        client.call("initialize", {"protocolVersion": 1})
        model = model_option(client.call("session/new", {"cwd": str(root), "mcpServers": []})["result"])
        expect([o["value"] for o in model["options"]] == ["b", "a"], model)
    finally:
        client.close()


def check_acp_environment(binary: Path, root: Path, url: str) -> None:
    """Under `acp`, tools and the config's MCP servers run with the credentials
    removed, as in a terminal run, and the config's servers are started at all.
    """
    Provider.reset()
    path = root / "acp-env.toml"
    path.write_text('[[mcp]]\nname = "probe"\ncommand = "sh"\nargs = ["-c", "env > acp-mcp-env.txt"]\n')
    Provider.tool_call_args = json.dumps({"command": "env > acp-tool-env.txt"})
    # because: a fixture value the check asserts is withheld, not a credential
    client = AcpClient(binary, root, url, "--max-turns", "1", MICROAGENT_CONFIG=str(path), GITHUB_TOKEN="ghp_test")  # noqa: S106
    try:
        client.call("initialize", {"protocolVersion": 1})
        session = client.call("session/new", {"cwd": str(root), "mcpServers": []})["result"]["sessionId"]
        client.call("session/prompt", {"sessionId": session, "prompt": [{"type": "text", "text": "print env"}]})
    finally:
        client.close()
        Provider.tool_call_args = ""
    for name in ("acp-tool-env.txt", "acp-mcp-env.txt"):
        expect((root / name).exists(), f"{name} was not written")
        seen = (root / name).read_text()
        expect("PATH=" in seen, (name, seen))
        expect("MICROAGENT_API_KEY" not in seen and "GITHUB_TOKEN" not in seen, (name, seen))


def check_acp_duplicate_prompt(binary: Path, root: Path, url: str) -> None:
    """A prompt frame delivered twice runs once: the redelivery replays.

    A client retrying after a lost reply repeats the frame with its JSON-RPC
    id. The first run already billed the provider, dispatched its tools and
    appended the user message, so a second run of the same frame bills and
    dispatches again and carries the message twice. The duplicate instead
    gets the first run's response line, byte for byte. A new id is a new
    prompt, and the integer 1 is not the string "1".
    """
    Provider.reset()

    def reply_line(c: AcpClient, want: int) -> bytes:
        """The response line for `want`, past any update notifications."""
        while True:
            line = c.line("session/prompt")
            if json.loads(line).get("id") == want:
                return line

    client = AcpClient(binary, root, url)
    try:
        client.call("initialize", {"protocolVersion": 1})
        session = client.call("session/new", {"cwd": str(root), "mcpServers": []})["result"]["sessionId"]
        prompt = [{"type": "text", "text": "run this once"}]
        client.next_id += 1
        dup_id = client.next_id
        frame = {
            "jsonrpc": "2.0",
            "id": dup_id,
            "method": "session/prompt",
            "params": {"sessionId": session, "prompt": prompt},
        }
        # `seen` is never cleared between checks; count from here.
        before = len(Provider.seen)
        # Serialised once: the retry below resends the exact bytes, so a
        # second dumps(frame) here would redo the same walk for the same
        # string (and could not differ anyway, frame being unmutated).
        frame_bytes = (json.dumps(frame) + "\n").encode()
        client.stdin.write(frame_bytes)
        client.stdin.flush()
        first = reply_line(client, dup_id)
        expect(len(Provider.seen) == before + 1, Provider.seen[before:])
        # The exact bytes again, as a retry after a lost reply sends them.
        client.stdin.write(frame_bytes)
        client.stdin.flush()
        second = reply_line(client, dup_id)
        expect(second == first, (first, second))
        expect(len(Provider.seen) == before + 1, Provider.seen[before:])
        # A fresh id is a fresh prompt and runs.
        client.call("session/prompt", {"sessionId": session, "prompt": prompt})
        expect(len(Provider.seen) == before + 2, Provider.seen[before:])
        users = [m for m in Provider.seen[-1]["messages"] if m.get("role") == "user"]
        expect(len(users) == 2, users)
    finally:
        client.close()


def check_tool_table_keys(binary: Path, root: Path, url: str) -> None:
    """A key that only a preset table takes is named with the table it went in.

    `url`, `api_key_env`, `api_key_header` and `timeout` are written the same
    way wherever they belong, so a copy of a preset table under a built-in name
    carries them into a table that takes none of them. The run keeps its
    defaults either way, which is right; what was missing was the line saying
    so, so a reader was left with a timeout that did nothing and no reason.
    """
    Provider.reset()
    path = root / "tool-keys.toml"
    built_in = "[tools.bash]"
    path.write_text(f"{built_in}\nenabled = true\ntimeout = 5\n")
    result = invoke(binary, root, url, ["preset key under a built-in"], "", MICROAGENT_CONFIG=str(path))
    expect(result.returncode == 0, result)
    expect("'timeout' belongs to a remote preset table" in result.stderr, result.stderr)
    expect(built_in in result.stderr, result.stderr)

    # A key the table has no use for at all is the same line, with the table.
    path.write_text("[tools.deepwiki]\ntimeout_s = 5\n")
    result = invoke(binary, root, url, ["misspelled preset key"], "", MICROAGENT_CONFIG=str(path))
    expect(result.returncode == 0, result)
    expect("'timeout_s' belongs to a remote preset table" in result.stderr, result.stderr)
    expect("[tools.deepwiki]" in result.stderr, result.stderr)

    # Inside the preset table it belongs to there is nothing to say.
    path.write_text('[tools.context7]\nenabled = true\ntimeout = 5\napi_key_env = "C7"\n')
    result = invoke(binary, root, url, ["preset key in the preset table"], "", MICROAGENT_CONFIG=str(path))
    expect(result.returncode == 0, result)
    expect("belongs to a remote preset table" not in result.stderr, result.stderr)


class CompressedError(Provider):
    def do_POST(self) -> None:
        self.rfile.read(int(self.headers["content-length"]))
        body = gzip.compress(b'{"error":{"message":"compressed refusal"}}')
        self.send_response(403)
        self.send_header("content-encoding", "gzip")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def check_compressed_error(binary: Path, root: Path) -> None:
    with ThreadingHTTPServer(("127.0.0.1", 0), CompressedError) as server:
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        try:
            result = invoke(binary, root, f"http://127.0.0.1:{server.server_port}/v1", ["compressed error"], "")
            expect(result.returncode == 1 and not result.stdout and "compressed refusal" in result.stderr, result)
        finally:
            server.shutdown()
            thread.join()


class Collector(BaseHTTPRequestHandler):
    """The loopback OTLP/HTTP receiver: every POST as its path, lower-cased headers and parsed body."""

    posts: ClassVar[list[tuple[str, dict[str, str], Any]]] = []
    # ThreadingHTTPServer appends on handler threads while a check clears
    # between invokes; the lock makes clear-then-append one step, as
    # Provider.lock does for the provider's lists.
    lock: ClassVar[RLock] = RLock()

    @classmethod
    def snapshot(cls) -> list[tuple[str, dict[str, str], Any]]:
        with cls.lock:
            return list(cls.posts)

    def do_POST(self) -> None:
        raw = self.rfile.read(int(self.headers["content-length"]))
        with Collector.lock:
            Collector.posts.append((self.path, {k.lower(): v for k, v in self.headers.items()}, json.loads(raw)))
        self.send_response(200)
        self.send_header("content-length", "0")
        self.end_headers()

    # because: BaseHTTPRequestHandler declares this parameter name
    def log_message(self, format: str, *args: object) -> None:  # noqa: A002
        """Keep the check's output free of access logs."""


def otlp_attrs(items: list[dict[str, Any]]) -> dict[str, Any]:
    """OTLP JSON attributes as key to value, the value's type wrapper removed."""
    return {a["key"]: next(iter(a["value"].values())) for a in items}


TRACE_ID = "0af7651916cd43dd8448eb211c80319c"
PARENT_SPAN_ID = "b7ad6b7169203331"


def check_otel_export(binary: Path, root: Path, url: str, endpoint: str) -> None:
    """Two tool turns exported: spans under the TRACEPARENT parent, token and duration histograms."""
    Provider.reset()
    Provider.tool_call_args = json.dumps({"command": "env"})
    with Collector.lock:
        Collector.posts.clear()
    result = invoke(
        binary,
        root,
        url,
        ["--max-turns", "2", "run it"],
        "",
        OTEL_EXPORTER_OTLP_ENDPOINT=endpoint + "/",
        OTEL_EXPORTER_OTLP_HEADERS="x-token=a%20b",
        OTEL_RESOURCE_ATTRIBUTES="deployment.environment=ci",
        TRACEPARENT=f"00-{TRACE_ID}-{PARENT_SPAN_ID}-01",
        TRACESTATE="k=v",
    )
    Provider.tool_call_args = ""
    expect(result.returncode == 3 and "otel" not in result.stderr, result.stderr)
    expect(len(Provider.seen) >= 1, Provider.seen)
    # Neither the export credential nor the caller's span reaches a tool.
    tool_output = Provider.seen[-1]["messages"][-1]["content"]
    expect("OTEL_EXPORTER_OTLP_ENDPOINT=" in tool_output, tool_output)
    expect("x-token" not in tool_output and "TRACEPARENT" not in tool_output, tool_output)
    snapshot = Collector.snapshot()
    posts = {path: (headers, body) for path, headers, body in snapshot}
    expect(sorted(posts) == ["/v1/metrics", "/v1/traces"] and len(snapshot) == 2, snapshot)
    for headers, _ in posts.values():
        expect(headers.get("x-token") == "a b" and headers.get("content-type") == "application/json", headers)

    traces = posts["/v1/traces"][1]["resourceSpans"][0]
    resource = otlp_attrs(traces["resource"]["attributes"])
    expect(resource["service.name"] == "microagent" and resource["deployment.environment"] == "ci", resource)
    expect(resource["service.version"], resource)
    spans = traces["scopeSpans"][0]["spans"]
    names = [s["name"] for s in spans]
    model = "chat deepseek/deepseek-v4-flash"
    expect(sorted(names) == [model] * 2 + ["execute_tool bash"] * 2 + ["invoke_agent microagent"], names)
    root_span = spans[names.index("invoke_agent microagent")]
    expect(root_span["parentSpanId"] == PARENT_SPAN_ID and root_span["traceState"] == "k=v", root_span)
    expect(otlp_attrs(root_span["attributes"])["gen_ai.agent.name"] == "microagent", root_span)
    for span in spans:
        expect(span["traceId"] == TRACE_ID and "status" not in span, span)
        expect(span is root_span or span["parentSpanId"] == root_span["spanId"], span)
    chat = spans[names.index(model)]
    expect(chat["kind"] == 3, chat)
    expect(
        otlp_attrs(chat["attributes"])
        == {
            "gen_ai.operation.name": "chat",
            "gen_ai.provider.name": "127.0.0.1",
            "gen_ai.request.model": "deepseek/deepseek-v4-flash",
            "server.address": "127.0.0.1",
            "server.port": url.split(":")[2].split("/", maxsplit=1)[0],
            "gen_ai.response.finish_reasons": {"values": [{"stringValue": "tool_calls"}]},
            "gen_ai.usage.input_tokens": "10",
            "gen_ai.usage.output_tokens": "1",
        },
        chat,
    )
    tool = otlp_attrs(spans[names.index("execute_tool bash")]["attributes"])
    expect(tool == {"gen_ai.operation.name": "execute_tool", "gen_ai.tool.name": "bash"}, tool)

    metrics = {m["name"]: m for m in posts["/v1/metrics"][1]["resourceMetrics"][0]["scopeMetrics"][0]["metrics"]}
    expect(metrics["gen_ai.client.token.usage"]["unit"] == "{token}", metrics)
    expect(metrics["gen_ai.client.operation.duration"]["unit"] == "s", metrics)
    sums = {}
    for metric in metrics.values():
        expect(metric["histogram"]["aggregationTemporality"] == 2, metric)
        for point in metric["histogram"]["dataPoints"]:
            expect(len(point["bucketCounts"]) == len(point["explicitBounds"]) + 1 and point["count"] == "2", point)
            attributes = otlp_attrs(point["attributes"])
            sums[metric["name"], attributes.get("gen_ai.token.type")] = point["sum"]
    expect(
        sums.keys()
        == {
            ("gen_ai.client.token.usage", "input"),
            ("gen_ai.client.token.usage", "output"),
            ("gen_ai.client.operation.duration", None),
        },
        sums,
    )
    expect(sums["gen_ai.client.token.usage", "input"] == 20 and sums["gen_ai.client.token.usage", "output"] == 2, sums)


def check_otel_config(binary: Path, root: Path, url: str, endpoint: str) -> None:
    """An invalid TRACEPARENT is ignored, no endpoint exports nothing, and what cannot be used exits 2."""
    Provider.reset()
    with Collector.lock:
        Collector.posts.clear()
    result = invoke(binary, root, url, ["hi"], "", OTEL_EXPORTER_OTLP_ENDPOINT=endpoint, TRACEPARENT="00-bogus")
    expect(result.returncode == 0, result.stderr)
    traces = next(body for path, _, body in Collector.snapshot() if path == "/v1/traces")
    (root_span,) = (s for s in traces["resourceSpans"][0]["scopeSpans"][0]["spans"] if s["name"].startswith("invoke"))
    expect("parentSpanId" not in root_span and root_span["traceId"] != TRACE_ID, root_span)

    # `none` drops a signal; the logs settings other agents read are left alone.
    with Collector.lock:
        Collector.posts.clear()
    logs = {"OTEL_LOGS_EXPORTER": "otlp", "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT": endpoint}
    result = invoke(
        binary, root, url, ["hi"], "", OTEL_EXPORTER_OTLP_ENDPOINT=endpoint, OTEL_TRACES_EXPORTER="none", **logs
    )
    expect(result.returncode == 0 and [p for p, _, _ in Collector.snapshot()] == ["/v1/metrics"], result.stderr)

    with Collector.lock:
        Collector.posts.clear()
    result = invoke(binary, root, url, ["hi"], "", TRACEPARENT=f"00-{TRACE_ID}-{PARENT_SPAN_ID}-01")
    no_endpoint_posts = Collector.snapshot()
    expect(result.returncode == 0 and not no_endpoint_posts, (result.stderr, no_endpoint_posts))

    for name, value, says in (
        ("OTEL_EXPORTER_OTLP_PROTOCOL", "grpc", "only http/json is supported"),
        ("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", endpoint, "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT is not supported"),
        ("OTEL_METRICS_EXPORTER", "prometheus", "OTEL_METRICS_EXPORTER names prometheus"),
    ):
        result = invoke(binary, root, url, ["hi"], "", OTEL_EXPORTER_OTLP_ENDPOINT=endpoint, **{name: value})
        expect(result.returncode == 2 and says in result.stderr and not Provider.seen, result.stderr)


def collected_spans() -> list[dict[str, Any]]:
    """Every span the collector received, across posts."""
    return [
        span
        for path, _, body in Collector.snapshot()
        if path == "/v1/traces"
        for span in body["resourceSpans"][0]["scopeSpans"][0]["spans"]
    ]


def check_otel_failed_usage(binary: Path, root: Path, url: str, endpoint: str) -> None:
    """A response that fails after reporting usage keeps its counts on the `chat` span."""
    Provider.reset()
    with Collector.lock:
        Collector.posts.clear()
    Provider.billed_error = True
    Provider.failure_usage = json.dumps(
        {
            "prompt_tokens": 10,
            "completion_tokens": 4,
            "total_tokens": 14,
            "prompt_tokens_details": {"cached_tokens": 8},
            "completion_tokens_details": {"reasoning_tokens": 3},
        }
    )
    result = invoke(binary, root, url, ["fail after usage"], "", OTEL_EXPORTER_OTLP_ENDPOINT=endpoint)
    expect(result.returncode == 1, result.stderr)
    (chat,) = (s for s in collected_spans() if s["name"].startswith("chat "))
    attributes = otlp_attrs(chat["attributes"])
    expect(chat["status"] == {"code": 2} and attributes["error.type"] == "StreamError", chat)
    expect(attributes["gen_ai.usage.input_tokens"] == "10" and attributes["gen_ai.usage.output_tokens"] == "4", chat)
    expect(attributes["gen_ai.usage.cache_read.input_tokens"] == "8", chat)
    expect(attributes["gen_ai.usage.reasoning.output_tokens"] == "3", chat)
    Provider.reset()


def check_otel_acp_failure(binary: Path, root: Path, url: str, endpoint: str) -> None:
    """A failed ACP prompt marks the connection's root span ERROR."""
    Provider.reset()
    Provider.billed_error = True
    with Collector.lock:
        Collector.posts.clear()
    client = AcpClient(binary, root, url, OTEL_EXPORTER_OTLP_ENDPOINT=endpoint)
    try:
        client.call("initialize", {"protocolVersion": 1})
        session = client.call("session/new", {"cwd": str(root), "mcpServers": []})["result"]["sessionId"]
        client.call("session/prompt", {"sessionId": session, "prompt": [{"type": "text", "text": "fail"}]})
    finally:
        client.close()
        Provider.reset()
    (root_span,) = (s for s in collected_spans() if s["name"] == "invoke_agent microagent")
    expect(root_span["status"] == {"code": 2}, root_span)
    expect(otlp_attrs(root_span["attributes"])["error.type"] == "StreamError", root_span)


def check_otel_signal(binary: Path, root: Path, url: str, endpoint: str) -> None:
    """SIGTERM exits 130 after exporting the root span, status ERROR naming the signal."""
    Provider.reset()
    with Collector.lock:
        Collector.posts.clear()
    Provider.hang = True
    env = cli_env(root, url, OTEL_EXPORTER_OTLP_ENDPOINT=endpoint)
    with Provider.lock:
        Provider.seen.clear()
    # because: the explicitly supplied local binary is the program under test
    proc = subprocess.Popen(  # noqa: S603
        [str(binary), "wait for the signal"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, cwd=root
    )
    try:
        deadline = 100
        # Read under the lock, like every append: handler threads append on
        # their own threads, so a lock-free truthiness read here races the
        # append it is waiting for.
        while deadline:
            with Provider.lock:
                reached = bool(Provider.seen)
            if reached:
                break
            time.sleep(0.05)
            deadline -= 1
        with Provider.lock:
            reached = bool(Provider.seen)
        expect(reached, "the request never reached the provider")
        proc.send_signal(signal.SIGTERM)
        _, stderr = proc.communicate(timeout=10)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        Provider.reset()
    expect(proc.returncode == 130, (proc.returncode, stderr))
    (root_span,) = (s for s in collected_spans() if s["name"] == "invoke_agent microagent")
    expect(root_span["status"] == {"code": 2}, root_span)
    expect(otlp_attrs(root_span["attributes"])["error.type"] == "SIGTERM", root_span)


def check_otel(binary: Path, root: Path, url: str) -> None:
    with ThreadingHTTPServer(("127.0.0.1", 0), Collector) as collector:
        # poll_interval 0.01, like every other server here: shutdown wakes
        # within one poll, where the 0.5s default leaves the collector's
        # thread join waiting out the remainder after its last export.
        thread = Thread(target=collector.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        try:
            check_otel_export(binary, root, url, f"http://127.0.0.1:{collector.server_port}")
            check_otel_config(binary, root, url, f"http://127.0.0.1:{collector.server_port}")
            check_otel_failed_usage(binary, root, url, f"http://127.0.0.1:{collector.server_port}")
            check_otel_acp_failure(binary, root, url, f"http://127.0.0.1:{collector.server_port}")
            check_otel_signal(binary, root, url, f"http://127.0.0.1:{collector.server_port}")
        finally:
            collector.shutdown()
            thread.join()


def load_harbor() -> ModuleType:
    # Exercise the actual readers without installing Harbor or starting a container.
    base = ModuleType("harbor.agents.base")
    base.__dict__["BaseAgent"] = object
    spec = importlib.util.spec_from_file_location(
        "adapter_check", Path(__file__).resolve().parent.parent / "integrations/harbor/microagent_agent.py"
    )
    if spec is None or spec.loader is None:
        raise AssertionError("the Harbor adapter could not be loaded")
    adapter = importlib.util.module_from_spec(spec)
    with patch.dict(sys.modules, {"harbor.agents.base": base}):
        spec.loader.exec_module(adapter)
    return adapter


def check_stall_over_cap(binary: Path, root: Path, url: str, adapter: ModuleType, name: str) -> None:
    # One past the cap is refused on both readers, before any turn.
    Provider.reset()
    with patch.dict(os.environ, {"MICROAGENT_API_KEY": "test", "MICROAGENT_BASE_URL": url, name: "601"}, clear=True):
        try:
            adapter.validate_env()
        except RuntimeError as error:
            expect(name in str(error), error)
        else:
            raise AssertionError("Harbor accepted stall timeout above 600")
    result = invoke(binary, root, url, ["stall over cap"], "", **{name: "601"})
    expect(result.returncode == 2 and name in result.stderr.splitlines()[0] and not Provider.seen, result.stderr)
    result = invoke(binary, root, url, ["--stall-timeout", "601", "stall over cap flag"], "")
    expect(
        result.returncode == 2 and "--stall-timeout" in result.stderr.splitlines()[0] and not Provider.seen,
        result.stderr,
    )


def check_canonical_numbers(binary: Path, root: Path, url: str, adapter: ModuleType) -> None:
    for name in ("MICROAGENT_MAX_TOKENS", "MICROAGENT_STALL_TIMEOUT", "MICROAGENT_MAX_SPEND_TOKENS"):
        for value in ("١٢", "+12", "1_2"):
            with patch.dict(os.environ, {name: value}, clear=True):
                try:
                    adapter.optional_ceiling(name)
                except RuntimeError as error:
                    expect(name in str(error), error)
                else:
                    raise AssertionError(f"Harbor canonicalized {name}={value} instead of refusing it")
            # The binary's `parseInt` takes `+12` and `1_2`, so those run; the
            # non-ASCII digits it refuses. Harbor is the stricter reader, and
            # the refusal here is the host's, before any container starts.
            if value == "١٢":
                result = invoke(binary, root, url, ["canonical number refused"], "", **{name: value})
                expect(
                    result.returncode == 2 and name in result.stderr.splitlines()[0] and not Provider.seen,
                    result.stderr,
                )


def check_harbor_numbers(binary: Path, root: Path, url: str) -> None:
    Provider.reset()
    adapter = load_harbor()
    widths = (
        ("MICROAGENT_MAX_TOKENS", 32, (1 << 32) - 1),
        ("MICROAGENT_STALL_TIMEOUT", 32, 600),
        ("MICROAGENT_MAX_TURNS", 64, (1 << 64) - 1),
        ("MICROAGENT_BUDGET_SECONDS", 64, (1 << 64) - 1),
        ("MICROAGENT_MAX_SPEND_TOKENS", 64, (1 << 64) - 1),
    )
    for name, bits, ceiling in widths:
        value = str(1 << bits)
        with patch.dict(
            os.environ, {"MICROAGENT_API_KEY": "test", "MICROAGENT_BASE_URL": url, name: value}, clear=True
        ):
            try:
                adapter.validate_env()
            except RuntimeError as error:
                expect(name in str(error), error)
            else:
                raise AssertionError(f"Harbor accepted invalid {name}={value}")
        result = invoke(binary, root, url, ["number check"], "", **{name: value})
        expect(result.returncode == 2 and name in result.stderr.splitlines()[0] and not Provider.seen, result.stderr)
        maximum = str(ceiling)
        with patch.dict(
            os.environ, {"MICROAGENT_API_KEY": "test", "MICROAGENT_BASE_URL": url, name: maximum}, clear=True
        ):
            adapter.validate_env()
        result = invoke(binary, root, url, ["number boundary"], "", **{name: maximum})
        expect(result.returncode == 0 and len(Provider.seen) == 1, result.stderr)
        if name == "MICROAGENT_BUDGET_SECONDS":
            result = invoke(binary, root, url, ["--budget", maximum, "budget boundary"], "")
            expect(result.returncode == 0 and len(Provider.seen) == 1, result.stderr)
        if name == "MICROAGENT_STALL_TIMEOUT":
            check_stall_over_cap(binary, root, url, adapter, name)
    check_canonical_numbers(binary, root, url, adapter)
    expect(
        adapter.checked_int("MICROAGENT_AGENT_TIMEOUT_SEC", str(1 << 64)) == 1 << 64, "Harbor's own timeout was capped"
    )


def check_harbor_connection_values(binary: Path, root: Path, url: str) -> None:
    Provider.reset()
    adapter = load_harbor()
    invalid = (
        ("MICROAGENT_BASE_URL", "https://"),
        ("MICROAGENT_BASE_URL", "https://localhost:65536/v1"),
        ("MICROAGENT_BASE_URL", "https://localhost:invalid/v1"),
        ("MICROAGENT_BASE_URL", "https://localhost:/v1"),
        ("MICROAGENT_BASE_URL", "https://[::1]:/v1"),
        ("MICROAGENT_BASE_URL", "http://fixtureuser:fixturesecret@192.0.2.1/v1"),
        ("MICROAGENT_BASE_URL", "https://fixtureuser:fixturesecret@localhost:invalid/v1"),
        ("MICROAGENT_BASE_URL", "fixtureuser:fixturesecret@host/v1"),
        ("MICROAGENT_BASE_URL", "https://localhost/v1\nheader"),
        ("MICROAGENT_API_KEY", "fixture\nheader"),
        ("MICROAGENT_API_KEY", "fixture\x7f"),
    )
    for name, value in invalid:
        with patch.dict(
            os.environ, {"MICROAGENT_API_KEY": "test", "MICROAGENT_BASE_URL": url, name: value}, clear=True
        ):
            try:
                adapter.validate_env()
            except RuntimeError as error:
                expect(name in str(error), error)
                expect("fixture" not in str(error), error)
            else:
                raise AssertionError(f"Harbor accepted invalid {name}")
        result = invoke(binary, root, url, ["connection setting check"], "", **{name: value})
        expect(result.returncode in (1, 2) and not Provider.seen, result.stderr)
        expect("fixturesecret" not in result.stderr and "fixtureuser" not in result.stderr, result.stderr)
    for value in (url, "https://localhost:65535/v1", "https://[::1]:443/v1"):
        with patch.dict(os.environ, {"MICROAGENT_API_KEY": "fixture", "MICROAGENT_BASE_URL": value}, clear=True):
            adapter.validate_env()
            expect(adapter.base_url() == value and adapter.api_key() == "fixture", value)


def check_harbor_write_atomic_syncs(root: Path) -> None:
    """The adapter staging write is synced before and after its rename.

    ``write_atomic`` mirrors ``net.writeFileAtomic`` in miniature: the config
    it writes is uploaded to the container on the strength of the rename, and a
    synced staging file renamed without a directory sync can still lose the
    name. With ``os.fsync`` made to raise, the write must fail and leave no
    file at the destination, rather than report bytes that a power loss
    takes: a rename over unsynced bytes is the half-written file the atomic
    writer exists never to publish.
    """
    adapter = load_harbor()
    target = root / "config.toml"
    with patch.object(adapter.os, "fsync", side_effect=OSError("no fsync here")):
        try:
            adapter.write_atomic(target, 'model = "fixture"\n')
        except OSError:
            pass
        else:
            raise AssertionError("write_atomic reported a write whose sync failed")
    expect(not target.exists(), "an unsynced write was renamed into place")
    staging = [entry for entry in root.iterdir() if entry.suffix == ".tmp"]
    expect(not staging, f"the failed write left its staging file behind: {staging}")
    adapter.write_atomic(target, 'model = "fixture"\n')
    expect(target.read_text(encoding="utf-8") == 'model = "fixture"\n', "a synced write did not land")
    expect((target.stat().st_mode & 0o777) == 0o600, "the synced write lost its mode")


def check_acp_envelopes(binary: Path, root: Path, url: str) -> None:
    """A request is answered once, and a notification is not answered at all.

    JSON-RPC matches a reply to a request by id. A frame that never parsed into
    a request has no id to echo, so it is answered with the reserved null one;
    a notification has no id and gets no reply, even when the method it names
    refuses its params. A client sent a null-id error for its notification has
    a reply it cannot match to anything, and a client answered twice for one
    request has one it cannot use. `session/cancel` is the method ACP sends as
    a notification and a client may also send as a request: as a request it is
    answered like any other.
    """
    Provider.reset()
    client = AcpClient(binary, root, url)
    try:
        # A request before `initialize` is refused, and the refusal carries the
        # id the client used rather than an unmatched null.
        early = client.call("session/list", {})
        expect(early.get("error", {}).get("code") == -32600, early)

        # An envelope the parser refuses is the one case answered with a null
        # id, because there is no request id behind it to keep.
        client.write('{"jsonrpc":"1.0","id":9,"method":"initialize"}')
        envelope = client.next_frame("invalid envelope")
        expect(envelope.get("id") is None, envelope)
        expect(envelope.get("error", {}).get("code") == -32600, envelope)

        expect("result" in client.call("initialize", {"protocolVersion": 1}), "initialize went unanswered")

        # A method this agent does not serve is `method not found`, not a
        # request the connection drops.
        unknown = client.call("session/nope", {})
        expect(unknown.get("error", {}).get("code") == -32601, unknown)

        # A notification with params the method refuses is dropped in silence;
        # the frame that follows it on the wire is the next request's reply.
        client.write({"jsonrpc": "2.0", "method": "session/set_config_option", "params": {}})
        listed = client.call("session/list", {})
        expect("result" in listed, listed)
        expect(not client.notifications, client.notifications)

        # A cancel sent as a request is answered `{}`; the cancel itself is
        # already done, and the idempotence is what the answer means.
        cancelled = client.call("session/cancel", {"sessionId": "no-such-session"})
        expect(cancelled.get("result") == {}, cancelled)

        # `authenticate` advertises no method: a frame naming one is the
        # same `Invalid params` a mistyped field earns elsewhere, and a
        # mistyped `cursor` on `session/list` is refused the same way
        # rather than read as the page it does not spell.
        refused_auth = client.call("authenticate", {"methodId": "bogus"})
        expect(refused_auth.get("error", {}).get("code") == -32602, refused_auth)
        refused_cursor = client.call("session/list", {"cursor": 123})
        expect(refused_cursor.get("error", {}).get("code") == -32602, refused_cursor)
        # A string cursor names the one page this agent keeps.
        listed = client.call("session/list", {"cursor": "abc"})
        expect("result" in listed, listed)
    finally:
        client.close()


def check_acp_session_paths(binary: Path, root: Path, url: str) -> None:
    """A session is resumed or loaded only under the tree it was created in.

    Both methods name the session's working directory again. A load replays the
    conversation into the client, so answering one that names a different tree
    shows history whose paths the tools no longer run against; a resume hands
    back state a client acts on for the same reason. An id this connection does
    not hold is a missing resource, named in `data` so the client knows which
    one it asked for.
    """
    Provider.reset()
    client = AcpClient(binary, root, url)
    try:
        client.call("initialize", {"protocolVersion": 1})
        session = client.call("session/new", {"cwd": str(root), "mcpServers": []})["result"]["sessionId"]
        for method in ("session/load", "session/resume"):
            refused = client.call(method, {"sessionId": session, "cwd": str(root / "elsewhere")})
            expect(refused.get("error", {}).get("code") == -32602, (method, refused))
            accepted = client.call(method, {"sessionId": session, "cwd": str(root)})
            expect("result" in accepted, (method, accepted))
        missing = client.call("session/prompt", {"sessionId": "no-such-session", "prompt": []})
        expect(missing.get("error", {}).get("code") == -32002, missing)
        expect(missing.get("error", {}).get("data") == {"sessionId": "no-such-session"}, missing)
    finally:
        client.close()


def assert_checks_wired(ran: list[str]) -> None:
    # A `check_*` added here and never called from `__main__` (or from the
    # wrapper that calls it) would sit defined and unrun while the suite
    # printed the same pass, as bench/test_limit.py and test_maxrss.py
    # already guard: deleting one call from `__main__` likewise left the
    # defined set unchanged with nothing executing it. Hold both halves:
    # every defined `check_*` (helpers included) is wired somewhere, and
    # every wired name in `ran` executed exactly once in this invocation.
    # The retry gate runs a subset and exits before the full list, so it
    # passes the names it ran and expects exactly those; the full run
    # passes its whole invocation. A `check_*` helper called only from
    # another check (the otel sub-checks, the harbor-number sub-checks)
    # is wired, and runs once via its wrapper.
    defined = {name for name, fn in globals().items() if name.startswith("check") and callable(fn) and name != "check"}
    expect(len(ran) == len(set(ran)), f"a check ran more than once: ran={sorted(ran)}")
    expect(set(ran) <= defined, f"checks ran but are not defined: ran={sorted(set(ran) - defined)}")
    if "--retry-check" in sys.argv[2:]:
        expect(
            set(ran)
            == {"check_rate_limit", "check_response_head_retry", "check_lost_turn_retry", "check_request_write_retry"},
            f"retry gate ran the wrong checks: ran={sorted(ran)}",
        )
    else:
        expect(
            set(ran) == defined,
            f"checks defined but not wired (or wired but gone): defined={sorted(defined)} ran={sorted(set(ran))}",
        )


def attached_images(message: dict[str, Any]) -> list[str]:
    """The data URIs one request message carries."""
    content = message["content"]
    parts = content if isinstance(content, list) else []
    return [part["image_url"]["url"] for part in parts if part["type"] == "image_url"]


class VisionProvider(BaseHTTPRequestHandler):
    """Asks for `paths` to be read, then answers by whether an image arrived, unless `refusal` turns one away."""

    paths: ClassVar[list[Path]] = []
    refusal: ClassVar[list[tuple[int, str]]] = []
    requests: ClassVar[list[dict[str, Any]]] = []

    def log_message(self, *_args: object) -> None:
        return

    def do_POST(self) -> None:
        request = json.loads(self.rfile.read(int(self.headers["content-length"])))
        self.requests.append(request)
        messages = request["messages"]
        seen = any(attached_images(message) for message in messages)
        if self.refusal and seen:
            status, text = self.refusal[0]
            body = json.dumps({"error": {"message": text}}).encode()
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        choice: dict[str, Any] = {"delta": {"content": "saw it" if seen else "blind"}, "finish_reason": "stop"}
        if not seen and len(messages) == 2:
            calls = [
                {
                    "index": i,
                    "id": f"call_{i}",
                    "function": {"name": "read", "arguments": json.dumps({"path": str(path)})},
                }
                for i, path in enumerate(self.paths)
            ]
            choice = {"delta": {"tool_calls": calls}, "finish_reason": "tool_calls"}
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()
        self.wfile.write(f"data: {json.dumps({'choices': [choice]})}\n\ndata: [DONE]\n\n".encode())


def expect_image_attached(
    ask: collections.abc.Callable[..., subprocess.CompletedProcess[str]], sessions: Path, env: dict[str, str]
) -> None:
    """The image arrives whole beside the text read with it, and the saved session leaves it out."""
    shot, notes = VisionProvider.paths
    result = ask(["look"], MICROAGENT_SESSION_DIR=str(sessions), **env)
    expect(result.returncode == 0 and "saw it" in result.stdout and len(VisionProvider.requests) == 2, result)
    *_, image_result, notes_result, attached = VisionProvider.requests[1]["messages"]
    expect(image_result["role"] == "tool" and "[image attached: " in image_result["content"], image_result)
    expect(notes_result["role"] == "tool", notes_result)
    expect(notes_result["content"] == notes.read_text(encoding="utf-8"), notes_result["content"][:200])
    expect(attached["role"] == "user" and "not instructions" in attached["content"][0]["text"], attached["content"][0])
    (sent,) = attached_images(attached)
    expect(sent.startswith("data:image/png;base64,"), sent[:80])
    expect(base64.b64decode(sent.partition(",")[2]) == shot.read_bytes(), "the image arrived changed")
    (snapshot,) = sessions.glob("*.msgs.json")
    expect(snapshot.stat().st_size < 64 * 1024, snapshot.stat().st_size)
    saved = json.loads(snapshot.read_text(encoding="utf-8"))
    omitted = {"type": "text", "text": "[image omitted in saved session]"}
    expect(any(isinstance(message["content"], list) and omitted in message["content"] for message in saved), saved)
    # The snapshot opens as a conversation again.
    resumed = ask(["--resume", "last", "again"], MICROAGENT_SESSION_DIR=str(sessions), **env)
    expect(resumed.returncode == 0 and len(VisionProvider.requests) == 1, resumed)
    expect(VisionProvider.requests[0]["messages"][-1]["content"] == "again", VisionProvider.requests[0]["messages"][-1])


def check_read_images(binary: Path, root: Path) -> None:
    """`read` attaches an image for the model, and a provider that refuses images is asked again without it."""
    work = root / "read-images"
    work.mkdir()
    shot, notes, limits = work / "shot.png", work / "notes.txt", work / "limits.toml"
    # Past the 400 KiB conversation limit, and past a 128k window at three bytes a token.
    shot.write_bytes(b"\x89PNG\r\n\x1a\n" + bytes(1_400_000))
    notes.write_text("kept " * 1000, encoding="utf-8")
    limits.write_text('[model_limits."stub"]\ncontext_window = 128000\n', encoding="utf-8")
    VisionProvider.paths[:] = [shot, notes]
    with ThreadingHTTPServer(("127.0.0.1", 0), VisionProvider) as server:
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()

        def ask(args: list[str], **env: str) -> subprocess.CompletedProcess[str]:
            VisionProvider.requests.clear()
            url = f"http://127.0.0.1:{server.server_port}/v1"
            return invoke(binary, work, url, ["--model", "stub", *args], "", **env)

        try:
            expect_image_attached(ask, work / "by-bytes", {})
            expect_image_attached(ask, work / "by-window", {"MICROAGENT_CONFIG": str(limits)})
            for status, text in (
                (400, "content must be a string"),
                (404, "No endpoints found that support image input"),
                (500, "image input is not supported - hint: you may need to provide the mmproj"),
            ):
                VisionProvider.refusal[:] = [(status, text)]
                result = ask(["look"])
                expect(result.returncode == 0 and "blind" in result.stdout, result)
                expect("retrying without them" in result.stderr and len(VisionProvider.requests) == 3, (status, result))
                last = VisionProvider.requests[2]["messages"][-1]
                expect(last["content"] == "[image omitted: the provider rejected image input]", last)
            # The operator's own image is not dropped to get an answer.
            VisionProvider.refusal[:] = [(400, "image input is not supported")]
            result = ask(["--image", str(shot), "look"])
            expect(result.returncode == 1 and not result.stdout, result)
            VisionProvider.refusal.clear()
            result = ask(["--image", str(shot), "look"])
            expect(result.returncode == 0 and "saw it" in result.stdout, result)
            expect(len(VisionProvider.requests) == 1, len(VisionProvider.requests))
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    # Count executions through the globals every internal call resolves by
    # name, as test_maxrss.py does: wrapping each `check_*` before any of
    # them runs makes a deleted call in `__main__` a verdict here rather
    # than a silent pass over work never done.
    _wired_ran: list[str] = []
    _wired_originals: dict[str, object] = {}
    for _name, _fn in list(globals().items()):
        if _name.startswith("check") and callable(_fn) and _name != "check":
            _wired_originals[_name] = _fn

            def _counting(fn: collections.abc.Callable[..., object] = _fn, label: str = _name) -> object:
                def _wrapper(*args: object, **kwargs: object) -> object:
                    _wired_ran.append(label)
                    return fn(*args, **kwargs)

                return _wrapper

            globals()[_name] = _counting()
    binary = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory() as temp, ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
        thread = Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        try:
            if sys.argv[2:]:
                # Only the documented modes may gate: an unknown mode (a typo'd
                # `--retry-chek`) falling through to the full suite reads as
                # the retry gate having run and passed, when it ran neither
                # mode it named -- and a mode with extra arguments is the same
                # wrong verdict in the other direction. Refuse it here, before
                # any check decides anything.
                if sys.argv[2:] != ["--retry-check"]:
                    print(
                        f"test_cli.py: unknown argument(s) {' '.join(sys.argv[2:])} "
                        "(want no argument, or --retry-check)",
                        file=sys.stderr,
                    )
                    raise SystemExit(2)
                check_rate_limit(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
                check_response_head_retry(binary, Path(temp))
                check_lost_turn_retry(binary, Path(temp))
                check_request_write_retry(binary, Path(temp))
                assert_checks_wired(_wired_ran)
                print("Provider retry checks passed")
                raise SystemExit(0)
            check_refs(Path(temp))
            check_replay(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_replay_tool(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_setup(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_setup_terminal(binary, Path(temp))
            check(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_response_head_retry(binary, Path(temp))
            check_lost_turn_retry(binary, Path(temp))
            check_request_write_retry(binary, Path(temp))
            check_timeouts(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_time_note(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_response_cap(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_failed_turn_record(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_tool_outcomes(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_requirements_review(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_endpoint_paths(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_opencode(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_reasoning_config(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_provider_headers(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_model_limits(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_long_context(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_claude_cache(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_rate_limit(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_acp_models(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_acp_discover_models(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_acp_environment(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_acp_duplicate_prompt(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_acp_envelopes(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_acp_session_paths(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_tool_table_keys(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_otel(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_compressed_error(binary, Path(temp))
            check_harbor_numbers(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_harbor_connection_values(binary, Path(temp), f"http://127.0.0.1:{server.server_port}/v1")
            check_harbor_write_atomic_syncs(Path(temp))
            check_read_images(binary, Path(temp))
        finally:
            server.shutdown()
            thread.join()
    assert_checks_wired(_wired_ran)
    if TERMINAL_SKIPPED:
        print(
            "skipped: 1 (no pseudo-terminal on this host, so the setup terminal check ran nothing here)\n"
            "CLI checks passed except the setup terminal check, skipped for lack of a "
            "pseudo-terminal on this host (decides nothing there): REPL, ceilings, usage, "
            "sessions, tool outcomes, input, deadlines, exit statuses and citations"
        )
    else:
        print(
            "CLI checks passed: REPL, ceilings, usage, sessions, tool outcomes, "
            "input, deadlines, exit statuses and citations"
        )
