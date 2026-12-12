"""Exercise successful measurement, child failure and tracer cleanup."""

from __future__ import annotations

import os
import signal
import sys
import threading
from unittest.mock import patch

import maxrss

# `check` swaps the check_* globals for counting wrappers and restores them
# afterwards, and `check_refusals` installs a SIGINT sentinel: two runs at
# once would save each other's wrappers as the "originals" (leaving a
# wrapper installed for good) and read the other run's handler as its own.
# One run at a time makes both sequences atomic. Ceiling: this serializes
# only callers in this process that take it; a runner driving threads must
# still not expect parallel proof, and SIGINT install stays main-thread
# only (signal.signal raises off it, whatever the lock).
_check_lock = threading.Lock()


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
    check_threaded(big)
    check_descendant(big)
    check_peak_not_final(big)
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


def check_threaded(big: int) -> None:
    # Threads share their group's VmHWM, so summing per thread charged one
    # resident set once per thread: a 4-thread run read several times a
    # single-threaded one's peak, worst exactly where work moved onto
    # threads. The documented figure is one peak per thread group (the
    # maximum over its threads' stops), so a threaded child allocating what
    # `big` allocated in one thread stays in that band, not multiplied.
    threaded = maxrss.peak_rss_kb(
        [
            sys.executable,
            "-c",
            (
                "import threading, time\n"
                "blob = bytearray(32 * 1024 * 1024); blob[0] = 1; blob[-1] = 1\n"
                "threads = [threading.Thread(target=time.sleep, args=(0.05,)) for _ in range(4)]\n"
                "[t.start() for t in threads]; [t.join() for t in threads]; print(len(blob))"
            ),
        ]
    )
    if threaded <= 0 or threaded > big + 8 * 1024:
        raise AssertionError(
            f"a 4-thread child was measured above its single-thread peak: threaded={threaded} big={big}"
        )
    # The other direction: the threaded child allocates the same 32 MiB on
    # its main thread before any worker starts, so a reading far below the
    # single-thread peak measured some other process or line, not this
    # child's group -- and a group figure that low would let a threaded
    # candidate's real peak pass a gate beside a small invented number.
    if threaded < big - 8 * 1024:
        raise AssertionError(
            f"a 4-thread child was measured below its single-thread peak: threaded={threaded} big={big}"
        )


def check_descendant(big: int) -> None:
    # The figure sums one peak per thread group over the whole tree, so work
    # handed to a child is charged: a root that spawns a 32 MiB child reads
    # above the child's own peak by the root group's mark, and a sum that
    # dropped descendants read as the small root alone, letting a candidate
    # move its allocation into a child and pass an overhead gate on the
    # wrapper's small number.
    descendant = maxrss.peak_rss_kb(
        [
            sys.executable,
            "-c",
            (
                "import subprocess, sys\n"
                "subprocess.run([sys.executable, '-c', "
                "'blob = bytearray(32 * 1024 * 1024); blob[0] = 1; blob[-1] = 1; print(len(blob))'], check=True)\n"
                "print('done')"
            ),
        ]
    )
    if descendant <= big:
        raise AssertionError(f"a child allocating 32MiB was not charged to its root: descendant={descendant} big={big}")


def check_refusals() -> None:
    # A planted fault the gate must refuse: a command that does not exist
    # names no process to measure, so the reading is a refusal, never a
    # number a reader could file beside measured peaks. The lock is the
    # other half: a refusal raised before measurement must not leave the
    # measure lock held for the next caller, or every later reading in
    # this process inherits the failure.
    missing = "microagent-no-such-command-maxrss-test"
    try:
        maxrss.peak_rss_kb([missing])
    except SystemExit as refusal:
        if missing not in str(refusal) or "not found" not in str(refusal):
            raise AssertionError(refusal) from None
    else:
        raise AssertionError(f"{missing!r} measured a peak instead of refusing")

    # The reading below is the lock's proof: a refusal that left the
    # measure lock held would refuse it instead of measuring.
    # The measurement installs its signal handlers on the calling process
    # and restores the previous ones on the way out; a handler left behind
    # would keep raising through the host's own tests after a reading.
    def sentinel(_signum: int, _frame: object) -> None:
        raise AssertionError("sentinel handler ran")

    previous = signal.signal(signal.SIGINT, sentinel)
    try:
        maxrss.peak_rss_kb(["/bin/true"])
        if signal.getsignal(signal.SIGINT) is not sentinel:
            raise AssertionError("a reading left its signal handler installed")
    finally:
        signal.signal(signal.SIGINT, previous)


def check_peak_not_final(big: int) -> None:
    # Every child above holds its allocation to exit, where a peak and a
    # final resident set are the same number: a measurement reading the
    # final set (VmRSS at the exit stop, or a getrusage figure for a later
    # moment) passes them all while missing every peak a run frees before
    # it ends -- exactly the spike an overhead gate exists to catch, read
    # as the small settled size beside it. This child peaks at the same
    # 32 MiB, frees it, and idles, so its final set is the small band while
    # its VmHWM stays at `big`: only a high-water read stays in `big`'s band.
    freed = maxrss.peak_rss_kb(
        [
            sys.executable,
            "-c",
            (
                "import gc, time\n"
                "blob = bytearray(32 * 1024 * 1024); blob[0] = 1; blob[-1] = 1\n"
                "del blob; gc.collect(); time.sleep(0.05); print('done')"
            ),
        ]
    )
    if freed < big - 8 * 1024:
        raise AssertionError(
            f"a child that freed its 32MiB peak before exiting was measured at its final size: freed={freed} big={big}"
        )


def check() -> None:
    with _check_lock:
        _check_locked()


def _check_locked() -> None:
    # Every check this file holds, not only `measured`'s: the tracing-failure
    # and libc checks below were called only from `__main__`, so a caller
    # importing `check()` -- the file's own entry point, and the one a
    # runner that imports rather than executes would use -- ran a suite
    # silently missing them and reported the same pass line. The count
    # below is the other half: a `check_*` added here and never called from
    # `measured` or this function would otherwise sit defined and unrun
    # while the suite printed the same pass, so the defined set must equal
    # the wired set, and adding a check means wiring it and listing it.
    wired = {
        "check_exec",
        "check_threaded",
        "check_descendant",
        "check_peak_not_final",
        "check_refusals",
        "check_failed_children",
        "check_unreadable_hwm",
        "check_tracing_failure",
        "check_libc_without_ptrace",
    }
    defined = {name for name, fn in globals().items() if name.startswith("check_") and callable(fn)}
    if defined != wired:
        raise AssertionError(
            f"checks defined but not wired (or wired but gone): defined={sorted(defined)} wired={sorted(wired)}"
        )
    # Defined-and-listed is not run: deleting a `check_*` call from
    # `measured` (or from here) left the set equality above green while
    # that check never executed, so the suite printed the same pass over
    # work it no longer did. Count executions through the globals every
    # internal call resolves by name, and require each wired check to
    # have run exactly once by the time the calls below return.
    ran: list[str] = []
    originals: dict[str, object] = {}
    for name in wired:
        original = globals()[name]
        originals[name] = original

        def counting(fn: object = original, label: str = name) -> object:
            def wrapper(*args: object, **kwargs: object) -> object:
                ran.append(label)
                # because: each wrapped check takes its own declared arguments, forwarded unchanged
                return fn(*args, **kwargs)  # type: ignore[operator,arg-type]

            return wrapper

        globals()[name] = counting()
    try:
        measured()
        check_tracing_failure()
        check_libc_without_ptrace()
        check_refusals()
    finally:
        globals().update(originals)
    # The lock wraps the whole swap-and-run above; the count assert reads
    # `ran` only after the restore, still inside it, so a second run can
    # neither append to this list nor restore over these originals.
    if sorted(ran) != sorted(wired):
        raise AssertionError(f"checks wired but not run exactly once: ran={sorted(ran)} wired={sorted(wired)}")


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
        # `skipped: ` first, as every other skip in this harness spells it,
        # so a log reader counting skips counts this one too: the sentence
        # form named the skip only to a reader already looking for it,
        # while the run still went green and could be read as these checks
        # having run on a host that measured nothing. The line goes to
        # stderr as well as stdout, because this file runs bare under
        # `make test-cli`, outside scripts/run-test.sh's skip counter --
        # there its exit 0 is the whole verdict a log reader keeps, so a
        # non-Linux run must say, where failures are read, that it decided
        # nothing about any peak, not merely that it skipped. The exit
        # stays 0: maxrss is Linux-only by design (bench/maxrss.py refuses
        # elsewhere), the Linux runner gates merges with the real checks,
        # and refusing here would fail every macOS run over a counter
        # that host never had.
        print("skipped: Memory benchmark checks, Linux only")
        print(
            "skipped: Memory benchmark checks decide nothing on this host (Linux only, no ptrace/VmHWM "
            "counter here), so no peak measured in this run may be read as checked",
            file=sys.stderr,
        )
