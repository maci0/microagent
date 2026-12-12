"""Run one benchmark command with a deadline and clean up its process group."""

from __future__ import annotations

import os
import select
import signal
import subprocess
import sys
import time
from contextlib import suppress


def ignore_interrupts() -> None:
    for signum in (signal.SIGINT, signal.SIGTERM):
        # A second signal racing the first handler can leave CPython's
        # recorded disposition stale, which it reports as this OSError;
        # SIG_IGN is then already the effective disposition.
        with suppress(OSError):
            signal.signal(signum, signal.SIG_IGN)


def supervise(directory: str, argv: list[str], status_fd: int) -> None:
    """Keep the group leader alive after the command reports its exit status."""
    os.setsid()
    for signum in (signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, signal.SIG_DFL)
    signal.pthread_sigmask(signal.SIG_SETMASK, [])
    try:
        # because: the benchmark caller supplies the command being measured
        child = subprocess.Popen(argv, cwd=directory)  # noqa: S603
    except OSError as error:
        print(f"run_limited: {error}", file=sys.stderr)
        result = 127 if isinstance(error, FileNotFoundError) else 126
    else:
        ignore_interrupts()
        result = child.wait()
    ignore_interrupts()
    os.write(status_fd, str(result).encode("ascii"))
    os.close(status_fd)
    while True:
        signal.pause()


def signal_group(pid: int, signum: int) -> None:
    try:
        os.killpg(pid, signum)
    except ProcessLookupError:
        # An interrupt may arrive before the supervisor has called setsid.
        with suppress(ProcessLookupError):
            os.kill(pid, signum)


def wait_status(fd: int, seconds: int, interrupted: object = None) -> bool:
    # With a checker, the wait is woken by the signal through a self-pipe
    # (`set_wakeup_fd` writes the signum there when the handler runs)
    # instead of polling every 50 ms for the whole wait: a benchmark run
    # waits minutes, and a 20 Hz wakeup in the process measuring it is
    # overhead in the figure being reported. The checker is then asked
    # once per wake, not per slice.
    if interrupted is None:
        return bool(select.select([fd], [], [], min(seconds, 86400))[0])
    wake_r, wake_w = os.pipe()
    os.set_blocking(wake_r, False)
    os.set_blocking(wake_w, False)
    previous_fd = signal.set_wakeup_fd(wake_w)
    deadline = time.monotonic() + seconds
    try:
        # Asked once before blocking too: a signal recorded before the
        # pipe was installed queued no byte in it, so only this entry
        # check sees it instead of the wait running to its deadline.
        # because: `interrupted` is the zero-argument checker `run` passes when
        # it is not None (the None case returned above); typed `object` so
        # callers may pass None, so the parameter stays narrow here
        if interrupted():  # type: ignore[operator]
            return False
        while True:
            if (remaining := deadline - time.monotonic()) <= 0:
                return False
            # Keep each native select timeout within its timestamp range.
            if select.select([fd, wake_r], [], [], min(remaining, 86400))[0]:
                if select.select([fd], [], [], 0)[0]:
                    return True
                os.read(wake_r, 4096)
                # because: `interrupted` is the zero-argument checker `run` passes when
                # it is not None (the None case returned above); typed `object` so
                # callers may pass None, so the parameter stays narrow here
                if interrupted():  # type: ignore[operator]
                    return False
    finally:
        signal.set_wakeup_fd(previous_fd)
        os.close(wake_r)
        os.close(wake_w)


def _stop_for_interrupt(pid: int, status_fd: int, interrupted: int) -> None:
    """Stop the supervisor's group for `interrupted` and wait out its status."""
    signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
    ignore_interrupts()
    signal_group(pid, interrupted)
    wait_status(status_fd, 5)


def _run_result(interrupted: int, *, expired: bool, result: bytes) -> int:
    """The exit code `run` returns for an interrupt, a deadline, or a status."""
    if interrupted:
        return 128 + interrupted
    if expired:
        return 124
    if not result:
        print("run_limited: supervisor exited without a command status", file=sys.stderr)
        return 1
    return _status_code(result)


def _status_code(result: bytes) -> int:
    """The exit code for the non-empty status `result` the supervisor wrote."""
    # The status the supervisor answers with is a signed decimal it wrote
    # itself; anything else in the pipe is a torn or foreign write, and
    # `int()` on it raised out of `run` after the finally had already
    # killed the group, so the caller saw a traceback where it reads an
    # exit code. Garbage decides nothing: name it and refuse as the empty
    # case does, never as an invented status a gate could read as the
    # command's own. The spelling is checked before `int()` as in `main`:
    # a status past `int()`'s digit limit raises there too, so the check
    # stays on the bytes: ASCII digits with one leading minus.
    body = result[1:] if result[:1] == b"-" else result
    if not body or not body.isdigit() or not result.isascii():
        print("run_limited: supervisor answered a status that is not a decimal exit code", file=sys.stderr)
        return 1
    # The range check stays on the spelling, stripped of leading zeros
    # as in `main`: `int()` on a status padded past its digit limit
    # (4300 digits by default) raises `ValueError` out of here after the
    # group was already killed, where a padded spelling of a small
    # status is still that status and a long nonzero one is still
    # outside the range below. Three digits bound the magnitude at
    # 999, past 255 either way, so the conversion that remains is
    # short whatever the padding was.
    magnitude = body.lstrip(b"0")
    if len(magnitude) > 3:
        print("run_limited: supervisor answered a status outside the exit-code range", file=sys.stderr)
        return 127
    code = int(magnitude or b"0")
    if result[:1] == b"-":
        code = -code
    # The supervisor spells only a wait status it observed: exits in
    # 0..255, or a signal as its negative. Anything outside that range
    # cannot be spelled the same way -- 256 returned to a shell is exit
    # 0, so a torn or foreign status read as the success it was not.
    if code > 255 or code < -255:
        print("run_limited: supervisor answered a status outside the exit-code range", file=sys.stderr)
        return 127
    return code if code >= 0 else 128 - code


def run(seconds: int, directory: str, argv: list[str]) -> int:
    """Retain the supervisor PID until the command's entire group is killed."""
    # ponytail: new sessions escape group cleanup; use a sandbox or cgroup for daemonizing commands.
    status_fd, child_fd = os.pipe()
    previous_mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
    try:
        pid = os.fork()
    except OSError:
        os.close(status_fd)
        os.close(child_fd)
        signal.pthread_sigmask(signal.SIG_SETMASK, previous_mask)
        raise
    if pid == 0:
        os.close(status_fd)
        try:
            supervise(directory, argv, child_fd)
        finally:
            os._exit(1)
    os.close(child_fd)
    expired, interrupted, result = False, 0, b""

    def on_signal(signum: int, _frame: object) -> None:
        # Record only, never raise or touch dispositions: a handler that
        # raises can be re-entered by a second signal before the first raise
        # is handled, and the nested raise escapes as a traceback (the
        # finally still cleans up but the 128+signum result is lost). A
        # re-entered call here only rewrites the same value, so the first
        # signum wins. The caller blocks and ignores once wait_status
        # notices; until then a repeat signal just re-records.
        nonlocal interrupted
        if not interrupted:
            interrupted = signum

    try:
        signal.signal(signal.SIGINT, on_signal)
        signal.signal(signal.SIGTERM, on_signal)
        signal.pthread_sigmask(signal.SIG_SETMASK, previous_mask)
        ready = wait_status(status_fd, seconds, lambda: interrupted)
        if interrupted:
            _stop_for_interrupt(pid, status_fd, interrupted)
        elif not ready:
            expired = True
            signal_group(pid, signal.SIGTERM)
            ready = wait_status(status_fd, 5, lambda: interrupted)
            if interrupted:
                _stop_for_interrupt(pid, status_fd, interrupted)
            elif ready:
                result = os.read(status_fd, 16)
        elif ready:
            result = os.read(status_fd, 16)
    finally:
        ignore_interrupts()
        signal.pthread_sigmask(signal.SIG_SETMASK, previous_mask)
        # The supervisor's PID cannot be recycled until this final wait.
        # Kill the group before reaping, even when its command exited early.
        signal_group(pid, signal.SIGKILL)
        os.close(status_fd)
        os.waitpid(pid, 0)
    return _run_result(interrupted, expired=expired, result=result)


def main() -> int:
    if len(sys.argv) < 4 or not sys.argv[1].isascii() or not sys.argv[1].isdecimal():
        print("run_limited: expected positive seconds, directory and command", file=sys.stderr)
        return 2
    # The bound is checked on the spelling before `int()`, leading zeros
    # aside: a digit string longer than `int()`'s conversion limit (4300
    # digits by default) raises `ValueError` there, and reading that as 0
    # refused a padded spelling of a small deadline (`...0001` over 4300
    # zeros) beside the oversized ones it meant to refuse. Equal-length
    # digit strings compare lexically as they compare numerically, so no
    # length of padding reaches the conversion.
    digits = sys.argv[1].lstrip("0") or "0"
    limit = str(sys.maxsize)
    oversized = len(digits) > len(limit) or (len(digits) == len(limit) and digits > limit)
    seconds = 0 if oversized else int(digits)
    if not 1 <= seconds <= sys.maxsize:
        print("run_limited: seconds must be between 1 and the platform integer limit", file=sys.stderr)
        return 2
    return run(seconds, sys.argv[2], sys.argv[3:])


if __name__ == "__main__":
    sys.exit(main())
