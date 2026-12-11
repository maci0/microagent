"""The failure counter is spent under a lock, so K failures means K refusals.

ThreadingHTTPServer answers each request on its own thread, and the flag's
promise is that the first K requests are refused. This pins that promise
under a burst of concurrent requests, so a future change that moves the
decrement back outside the lock is caught here.

It is a guard, not a reproducer: CPython's GIL does not schedule a switch
inside this particular read-modify-write, so the counter was not observed
going short even without the lock. The lock is there because the invariant
does not hold by accident of a language implementation, and the assertion
belongs to the flag's documented contract rather than to a timing quirk.
"""

from __future__ import annotations

import json
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path

# `Path(__file__).resolve().parent` rather than splitting `__file__` on a `/`:
# a path separator is spelled here rather than asked of the platform, and a
# script run as `python3 bench/test_stub_provider.py` from the checkout root
# carries no separator at all to split on, which left the module itself on
# sys.path instead of the directory holding `stub_provider`. Every other Python
# file in the tree resolves its own location this way.
sys.path.insert(0, str(Path(__file__).resolve().parent))

from stub_provider import Handler

BODY = json.dumps({"model": "stub", "messages": []}).encode()


def hammer(port: int, requests: int) -> dict[int, int]:
    """Fire `requests` POSTs at once and count how many answers there were."""
    counts: dict[int, int] = {}
    counts_lock = threading.Lock()
    start = threading.Barrier(requests)
    # Every successful answer is counted with its decoded shape: the docstring
    # above and `stub_provider` promise N content deltas then a stop frame
    # with usage, and a handler that returned 200 with an empty or garbled
    # body would pass a refusal-only count while the client under profile
    # measured a provider that never streamed anything. Guarded by
    # counts_lock: every writer and every snapshot below takes it, so a
    # record never snapshots a count a racing increment is mid-flight on.
    malformed = 0
    # A thread that escapes `one()` without counting (a non-`OSError`
    # transport error, say) must fail the run, not quietly shrink the
    # counts: each of the `requests` threads is accounted for below.
    escaped: list[str] = []

    # Built before any thread starts, so nothing between a thread starting
    # and its barrier wait can fail and leave the rest waiting forever: a
    # barrier with no timeout turns one dead thread into a test that hangs
    # instead of failing, and this wait is now bounded either way.
    requests_list = [
        urllib.request.Request(
            f"http://127.0.0.1:{port}/v1/chat/completions",
            data=BODY,
            headers={"content-type": "application/json"},
            method="POST",
        )
        for _ in range(requests)
    ]

    def record(status: int) -> None:
        with counts_lock:
            counts[status] = counts.get(status, 0) + 1
            # Monotonic: a later well-formed record must never overwrite a
            # higher malformed count an earlier thread already proved, and
            # the snapshot is taken under the same lock the increment uses,
            # so the stored value is the count so far, never a stale lower one
            # a racing record happened to read first.
            counts["malformed"] = max(counts.get("malformed", 0), malformed)

    # The shape every successful answer must have, spelled once before any
    # thread starts: recomputing the f-string needle (and its encode) per
    # request paid an allocation per thread for a constant.
    expected_frames = Handler.frames + 2  # word frames + stop + [DONE]
    last_word = f"word{Handler.frames - 1} ".encode()

    def one(req: urllib.request.Request) -> None:
        nonlocal malformed
        try:
            start.wait(timeout=30)
        except threading.BrokenBarrierError:
            record(-1)
            return
        # The listen backlog is small, so a thread can be turned away before it
        # is answered. That is this test's own load rather than the counter's
        # behavior, so it waits for a real answer rather than counting a refused
        # connection as one.
        for _ in range(200):
            try:
                # because: the URL is this test's own ThreadingHTTPServer on the
                # loopback address, a literal built two lines above and never
                # read from a request body or a header
                with urllib.request.urlopen(req, timeout=10) as response:  # noqa: S310
                    status = response.status
                    body = response.read()
                shapes_ok = (
                    body.count(b"data: ") == expected_frames
                    and b"word0 " in body
                    and last_word in body
                    and b'"finish_reason": "stop"' in body
                    and b"data: [DONE]" in body
                    and b'"total_tokens": 12' in body  # frames(2) + prompt(10)
                )
                if not shapes_ok:
                    with counts_lock:
                        malformed += 1
                        # Snapshot under the same lock as the increment: a
                        # record() that raced this increment could only save
                        # a stale lower count, and a later record of a
                        # well-formed answer would then overwrite it.
                        counts["malformed"] = max(counts.get("malformed", 0), malformed)
                break
            except urllib.error.HTTPError as err:
                status = err.code
                err.read()
                break
            except OSError:
                time.sleep(0.01)
        else:
            status = -1
        record(status)

    def guarded(req: urllib.request.Request) -> None:
        try:
            one(req)
        # because: escapes from `one` are recorded here and judged in `check_hammer_accounted`
        except BaseException as error:  # noqa: BLE001 - recorded, then judged in `hammer`
            with counts_lock:
                escaped.append(repr(error))
                # `one` escaped before `record`, so without this the thread
                # is nowhere in the counts: `escaped` alone already fails
                # the check, and the count stays honest too.
                counts[-2] = counts.get(-2, 0) + 1
                counts["malformed"] = max(counts.get("malformed", 0), malformed)

    # Daemon, so the stuck-thread RuntimeError `run_threads` raises can
    # actually end the process: a non-daemon thread would hold interpreter
    # exit until it finished (its retry bound), delaying the named failure
    # behind the threads it names. The success path joins every thread.
    threads = [threading.Thread(target=guarded, args=(req,), daemon=True) for req in requests_list]
    run_threads(threads, start)
    check_hammer_accounted(counts, escaped, requests)
    return counts


def check_hammer_accounted(counts: dict[int, int], escaped: list[str], requests: int) -> None:
    """Every thread must be counted: none escaped, none quietly shrank the counts."""
    if escaped:
        raise AssertionError(f"escaped errors: {escaped}")
    accounted = sum(count for key, count in counts.items() if key != "malformed")
    if accounted != requests:
        raise AssertionError(f"{accounted} answers counted for {requests} requests: {counts}")


def run_threads(threads: list[threading.Thread], start: threading.Barrier) -> None:
    try:
        for thread in threads:
            thread.start()
    except RuntimeError:
        # A thread that never started never reaches the barrier; breaking it
        # releases the rest into the counted failure in `one` rather than
        # leaving them, and the joins below, waiting without bound.
        start.abort()
        raise
    for thread in threads:
        thread.join(timeout=60)
    stuck = [thread for thread in threads if thread.is_alive()]
    if stuck:
        raise RuntimeError(f"{len(stuck)} hammer thread(s) did not finish")


def main() -> int:
    Handler.frames = 2
    Handler.failures_left = 3
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        counts = hammer(port, 24)
    finally:
        server.shutdown()
        server.server_close()

    refused = counts.get(503, 0)
    ok = counts.get(200, 0)
    malformed = counts.get("malformed", 0)
    # The flag promises 3; a lost update shows up as 1 or 2 under contention.
    print(f"statuses: {dict(sorted(counts.items(), key=lambda kv: str(kv[0])))}")
    if refused != 3:
        print(f"FAIL: {refused} refusals, expected exactly 3")
        return 1
    if ok != 21:
        print(f"FAIL: {ok} successes, expected 21 (24 requests - 3 refusals)")
        return 1
    if malformed != 0:
        print(f"FAIL: {malformed} successful answers with wrong stream shape")
        return 1
    print("ok: exactly the 3 owed failures were refused, 21 well-formed streams served")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
