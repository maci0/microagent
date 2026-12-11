"""Exercise successful measurement, child failure and tracer cleanup."""

from __future__ import annotations

import os
import sys
from unittest.mock import patch

import maxrss


def refused(command: list[str], error: type[Exception], message: str) -> None:
    try:
        maxrss.peak_rss_kb(command)
    except error:
        return
    raise AssertionError(message)


def expect_no_child_left(message: str) -> None:
    try:
        os.waitpid(-1, os.WNOHANG)
    except ChildProcessError:
        return
    raise AssertionError(message)


def measured() -> None:
    # `> 0` alone passes a VmHWM read of the wrong line or a stale value
    # (e.g. always 1, or the tracer's own interpreter): order a 32 MiB
    # allocation against an empty run, which only the child's own HWM can do.
    small = maxrss.peak_rss_kb(["/bin/true"])
    if small <= 0:
        raise AssertionError("a successful child was not measured")
    big = maxrss.peak_rss_kb(
        [sys.executable, "-c", "blob = bytearray(32 * 1024 * 1024); blob[0] = 1; blob[-1] = 1; print(len(blob))"]
    )
    if big <= small + 8 * 1024:
        raise AssertionError(f"a 32MiB child was measured like an empty one: big={big} small={small}")
    check_exec(big)
    check_failed_children()
    check_unreadable_hwm()


def check_exec(big: int) -> None:
    execed = maxrss.peak_rss_kb(["/bin/sh", "-c", "exec /bin/true"])
    if execed <= 0:
        raise AssertionError("an exec in the measured command was not measured")
    # An exec under the tracer must not invent a second measurement: the
    # exec'd true is the same tiny program as the direct one, so its peak
    # stays in the same small band rather than the shell's-plus-interpreter's.
    if execed > big:
        raise AssertionError(f"exec /bin/true measured {execed} KiB, above a 32MiB allocation ({big})")


def check() -> None:
    # Every check this file holds, not only `measured`'s: the tracing-failure
    # and libc checks below were called only from `__main__`, so a caller
    # importing `check()` -- the file's own entry point, and the one a
    # runner that imports rather than executes would use -- ran a suite
    # silently missing them and reported the same pass line.
    measured()
    check_tracing_failure()
    check_libc_without_ptrace()


def check_failed_children() -> None:
    for command in (
        ["/bin/false"],
        ["/bin/sh", "-c", "kill -TERM $$"],
        ["/bin/sh", "-c", "ulimit -c 0; kill -TRAP $$"],
    ):
        refused(command, RuntimeError, "a failed child was reported as a valid measurement")


def check_unreadable_hwm() -> None:
    with patch.object(maxrss, "hwm_kb", side_effect=OSError("unreadable /proc")):
        refused(["/bin/true"], OSError, "an unreadable high-water mark was accepted")
    expect_no_child_left("a traced child was left behind")


def check_tracing_failure() -> None:
    original = maxrss.ptrace
    failed = False

    def fail_once(request: int, pid: int = 0, data: int = 0) -> None:
        nonlocal failed
        if request == maxrss.PTRACE_CONT and not failed:
            failed = True
            raise OSError("cannot resume trace")
        original(request, pid, data)

    with patch.object(maxrss, "ptrace", side_effect=fail_once):
        try:
            maxrss.peak_rss_kb(["/bin/true"])
        except OSError:
            pass
        else:
            raise AssertionError("a ptrace failure was ignored")
    try:
        os.waitpid(-1, os.WNOHANG)
    except ChildProcessError:
        pass
    else:
        raise AssertionError("a child survived a ptrace failure")


def check_libc_without_ptrace() -> None:
    """A libc with no ptrace is refused, not a traceback.

    macOS is such a libc, and `main` is written to send a contributor there one
    line saying the measurement is Linux's. Asking libc for the symbol while
    the module loads put the missing-symbol AttributeError ahead of that
    refusal, so the run ended in a traceback ending in a name the reader then
    had to look up.
    """
    asked: list[int] = []

    def no_ptrace() -> object:
        asked.append(1)
        return False

    with patch.object(maxrss, "_libc_ptrace", no_ptrace):
        try:
            maxrss.ptrace(maxrss.PTRACE_TRACEME)
        except RuntimeError:
            pass
        else:
            raise AssertionError("a libc without ptrace was called anyway")
    if not asked:
        raise AssertionError("the missing symbol was never asked about")


if __name__ == "__main__":
    if sys.platform.startswith("linux"):
        check()
        print("Memory benchmark checks passed")
    else:
        print("Memory benchmark checks skipped: Linux only")
