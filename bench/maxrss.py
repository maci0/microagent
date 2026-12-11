#!/usr/bin/env python3
"""Peak resident memory of one command, in kB.

    bench/maxrss.py COMMAND [ARGS ...]

Runs the command with its output discarded and prints the highest `VmHWM` its process reached.

The number is read at the last moment the process exists: it is started under ptrace with
PTRACE_O_TRACEEXIT, which stops it just before it exits, while /proc still holds its final
high-water mark. Polling /proc instead misses a command that lives a few hundred microseconds, and
the kernel's counter for waited-for children (`getrusage`) includes this interpreter's memory from
before the exec, which is larger than the whole of a small harness. Only exec and exit are traced.

A command that starts other processes is measured over the whole tree it starts: fork, vfork and
clone are traced as well, each started process contributes its own `VmHWM` read at its exit stop,
and the figure printed is the sum over the tree. Summing, rather than taking the largest, is what
keeps work handed to a child, a helper or a pool from reading as free: a wrapper that spawns its
work measured the wrapper alone before, and a candidate that moved its allocation into a child
passed the overhead gate on the wrapper's small number. Processes in the tree that were still
running when the root exited are waited for -- the root exited only when its own work was done,
so a descendant it left behind is not undone work this measurement may drop -- and a descendant
still running after that wait is killed and the measurement refused rather than reported short.
Threads are traced like any clone, but their peaks are not summed per thread: a thread shares
its process's `VmHWM`, so every thread of one process reads the one shared mark at its exit
stop, and summing those reads charged that mark once per thread -- a threaded command read
several times its resident set, worst exactly where work moved onto threads. The figure
therefore sums one peak per thread group (the maximum over its threads' stops), over the
groups in the tree. Linux only; it needs permission to ptrace its own descendants, which the
default `kernel.yama.ptrace_scope` gives.
"""

from __future__ import annotations

import ctypes
import os
import shutil
import signal
import sys
import threading
import time
from contextlib import suppress
from pathlib import Path
from typing import NoReturn

PTRACE_TRACEME = 0
PTRACE_CONT = 7
PTRACE_SETOPTIONS = 0x4200
PTRACE_GETEVENTMSG = 0x4201
PTRACE_O_TRACEFORK = 0x2
PTRACE_O_TRACEVFORK = 0x4
PTRACE_O_TRACECLONE = 0x8
PTRACE_O_TRACEEXEC = 0x10
PTRACE_O_TRACEEXIT = 0x40
PTRACE_EVENT_FORK = 1
PTRACE_EVENT_VFORK = 2
PTRACE_EVENT_CLONE = 3
PTRACE_EVENT_EXEC = 4
PTRACE_EVENT_EXIT = 6
PTRACE_EVENT_GROUP_STOP = 7
EXEC_FAILED = 127

# What `PTRACE_SETOPTIONS` is handed for every process in the tree. The
# inherit flag is not in it: a cloned thread inherits the options, and a
# forked child inherits them only through the call below on the child's
# initial stop, which is also where a failure to trace it is a refusal
# rather than a process the sum silently lacks.
TRACE_OPTIONS = PTRACE_O_TRACEEXIT | PTRACE_O_TRACEEXEC | PTRACE_O_TRACEFORK | PTRACE_O_TRACEVFORK | PTRACE_O_TRACECLONE

# `waitpid(..., __WALL)`: without it a traced descendant that is not this
# process's child is not reported at all, and a root that exits while a
# descendant is still running ends the wait with that descendant untraced
# and its memory uncounted.
WALL = 0x40000000

# How long a root that has exited may leave descendants running before the
# measurement is refused. A command that daemonizes writes its number into
# a grandchild the root never waits for; waiting for it has no bound at
# all, and the bench would hang on a recorder meant to take microseconds
# beside it. The bound refuses the measurement instead, naming the reason,
# so a daemon left behind reads as no measurement rather than a short one.
DESCENDANT_WAIT_S = 30.0

libc = ctypes.CDLL(None, use_errno=True)

# One measurement at a time per process. The reaps below are `waitpid(-1)`,
# which returns whichever traced child any thread's wait reaches first: two
# measurements running together hand one thread the other's stops, so its
# root never reaches its exec stop while the other waits forever for stops
# already consumed -- a deadlock, not a wrong number. Serializing here is
# the whole fix for that interleaving; what the number costs is waiting for
# the measurement ahead of it, which is microseconds-to-seconds beside a
# bench that already waits for the command itself.
_measure_lock = threading.Lock()


# No `@cache`: `functools.cache` holds its lock across the first (miss)
# call, and `os.fork()` in `_peak_rss_kb` copies only the forking thread.
# A fork landing while another thread is inside that first call leaves
# the child waiting on a lock whose holder does not exist there, so it
# hangs before it can exec or exit. Warming at the fork site does not
# close it: a first `ptrace()` on any other thread (not only a
# measurement) can still be inside the miss when the fork lands.
# Resolve once under a plain lock the fork site also takes, publish to a
# plain holder, and let later calls read the holder lock-free: a fork
# after publication needs no lock, and a fork during resolution is
# serialized by the same lock the resolver holds.
_ptrace_unset = object()
_ptrace_holder: list = [_ptrace_unset]
_ptrace_lock = threading.Lock()


def _libc_ptrace() -> object:
    cached = _ptrace_holder[0]
    if cached is not _ptrace_unset:
        return cached
    with _ptrace_lock:
        cached = _ptrace_holder[0]
        if cached is not _ptrace_unset:
            return cached
        resolved = _resolve_libc_ptrace()
        _ptrace_holder[0] = resolved
        return resolved


def _resolve_libc_ptrace() -> object:
    """libc's `ptrace`, or False where libc has no such symbol.

    The lookup is the first call rather than three module-level lines because a
    host whose libc carries no `ptrace` raises `AttributeError` the moment the
    attribute is read, and reading it while the module loads put that traceback
    ahead of the refusal `main` gives on this platform, ahead of the argument
    check, and ahead of `main` itself. macOS is such a host, and `main` is
    written to send a macOS contributor one line saying the measurement is
    Linux's rather than a missing-symbol traceback ending in a name they then
    have to look up. Cached, so libc is asked once.
    """
    try:
        symbol = libc.ptrace
    except AttributeError:
        return False
    symbol.argtypes = [ctypes.c_long, ctypes.c_long, ctypes.c_void_p, ctypes.c_void_p]
    symbol.restype = ctypes.c_long
    return symbol


# The last `(pid, tgid, VmHWM)` read, kept one deep in a holder mutated in
# place: `_on_stop` asks for a stopped process's group and then its mark
# back to back, so the second question is answered from the one read that
# answered the first -- two opens of `/proc/<pid>/status` per exit stop
# were two syscalls and two walks to the same lines, measured at 27us
# against 14us for one. One entry only, so the cache holds no per-process
# state past the stop it served; a different pid simply reads again.
# `_marks_lock` guards it: the public `tgid_kb`/`hwm_kb` may be called
# from threads other than the one under `_measure_lock`, and without it
# the check-then-read below can return another pid's marks (or raise
# IndexError) when a second caller replaces the entry between the check
# and the fetch.
# `_marks_generation` is bumped by the exit-stop clear in `_on_stop`: a
# reader whose `/proc` read began before that clear captured the old
# process's lines, and refilling the cache after it would answer a later
# read for a reused pid with the dead process's marks. The generation is
# checked under the lock on refill, so that reader still returns what it
# read (its own call asked for that pid at that moment) but does not
# repopulate the cache. The lock is held only for the list access, never
# across the `/proc` read, so a slow read does not serialize callers.
_last_marks: list[tuple[int, int, int]] = []
_marks_lock = threading.Lock()
_marks_generation = 0


def _int_field(line: str) -> int | None:
    """The integer second field of a status line, or None where it has none.

    Only the plain decimal spelling `/proc` writes is read: `int()` also
    accepts a sign, digit grouping and non-ASCII digits, so `-5` would
    read as a negative mark and `1_0` as ten. Both fields read here (the
    thread group and the high-water mark) are unsigned counts the kernel
    spells in ASCII digits, so any other spelling is no mark at all and
    stays absent for the caller to refuse.
    """
    parts = line.split()
    if len(parts) < 2:
        return None
    field = parts[1]
    if not field.isascii() or not field.isdigit():
        return None
    try:
        return int(field)
    except ValueError:
        return None


def _status_marks(pid: int) -> tuple[int, int]:
    """One streamed read of `/proc/<pid>/status` for its group and its mark.

    Streamed line by line and stopped at the later of the two: reading the
    whole file and splitting it built a list of every line only to throw
    away all but two, once per traced process at its exit stop. `Tgid`
    precedes `VmHWM` in the file, so stopping at the mark has both.
    """
    with _marks_lock:
        cached = _last_marks[0] if _last_marks else None
        generation = _marks_generation
    if cached is not None and cached[0] == pid:
        return cached[1], cached[2]
    tgid: int | None = None
    hwm: int | None = None
    with Path(f"/proc/{pid}/status").open(encoding="utf-8") as status:
        for line in status:
            # The field names are matched before any split: most lines are
            # neither, and splitting every line to learn that paid a list
            # allocation per line to throw it away. Only the matching lines
            # split, and only once each.
            if line.startswith("Tgid:"):
                if tgid is None:
                    tgid = _int_field(line)
            elif line.startswith("VmHWM:"):
                # The value is the second field and its unit the third, where
                # the line carries one: a mark line with no value, or in a unit
                # other than the kB the caller reports, is no mark at all, so
                # it stays absent and is refused below rather than read as a
                # number in the wrong unit or crashing the read with an
                # index error past the refusal the measurement exists to give.
                parts = line.split()
                if len(parts) >= 3 and parts[2] == "kB":
                    # The split just made already holds the value as its
                    # second field, so read it there rather than splitting
                    # the line a second time inside `_int_field`; the
                    # spelling checks are the same ones that helper makes.
                    field = parts[1]
                    if field.isascii() and field.isdigit():
                        try:
                            hwm = int(field)
                        except ValueError:
                            hwm = None
                break
    if tgid is None:
        raise RuntimeError(f"no Tgid for traced process {pid}")
    if hwm is None:
        raise RuntimeError(f"no VmHWM for traced process {pid}")
    with _marks_lock:
        # A clear since the read began (the exit stop for this pid, after
        # which the kernel may reuse it) means these lines may name the
        # dead process: return them to this caller, which asked now, but
        # do not let them answer a later caller for the reused pid.
        if generation == _marks_generation:
            _last_marks[:] = [(pid, tgid, hwm)]
    return tgid, hwm


def hwm_kb(pid: int) -> int:
    return _status_marks(pid)[1]


def tgid_kb(pid: int) -> int:
    """The thread group `pid` belongs to, from the same `/proc` read.

    A clone event announces threads as readily as processes, and a thread's
    `VmHWM` is its whole group's mark, so peaks are keyed by this group
    rather than by the thread's own id: summing per thread charged one
    process's resident set once per thread.
    """
    return _status_marks(pid)[0]


def ptrace(request: int, pid: int = 0, data: int = 0) -> None:
    call = _libc_ptrace()
    if call is False:
        raise RuntimeError("this host's libc has no ptrace; the measurement is Linux's")
    if call(request, pid, None, ctypes.c_void_p(data)) == -1:
        raise OSError(ctypes.get_errno(), "ptrace")


def event_pid(pid: int) -> int:
    """The pid a fork/vfork/clone event announces, read off this stop."""
    call = _libc_ptrace()
    if call is False:
        raise RuntimeError("this host's libc has no ptrace; the measurement is Linux's")
    message = ctypes.c_ulong(0)
    if call(PTRACE_GETEVENTMSG, pid, None, ctypes.byref(message)) == -1:
        raise OSError(ctypes.get_errno(), "ptrace PTRACE_GETEVENTMSG")
    return int(message.value)


def exec_traced(exe: str, argv: list[str]) -> NoReturn:
    try:
        ptrace(PTRACE_TRACEME)
        devnull = os.open(os.devnull, os.O_RDWR)
        os.dup2(devnull, 1)
        os.dup2(devnull, 2)
        os.close(devnull)
        # because: running the command under measurement is the whole job of this script
        os.execv(exe, [exe, *argv[1:]])  # noqa: S606
    finally:
        os._exit(EXEC_FAILED)


def _reap_traced_pass(pids: set[int]) -> None:
    """One ``WNOHANG`` pass over ``pids``, discarding each pid it reaps."""
    for pid in list(pids):
        try:
            seen, status = os.waitpid(pid, os.WNOHANG | WALL)
        except ChildProcessError:
            # Reaped elsewhere -- by a stop racing the kill above -- so
            # there is nothing left for this pid. Raising here escaped
            # the cleanup in _peak_rss_kb and masked the failure being
            # cleaned up after, leaving the caller to report a reap
            # error for a child that is, in fact, gone.
            pids.discard(pid)
            continue
        if seen == 0:
            continue
        if os.WIFSTOPPED(status):
            with suppress(OSError):
                ptrace(PTRACE_CONT, seen, signal.SIGKILL)
        elif os.WIFEXITED(status) or os.WIFSIGNALED(status):
            pids.discard(seen)


def _drop_cached_marks() -> None:
    """Forget the cached marks and bump the generation, as an exit stop does.

    Cleanup kills tracees without delivering their exit stops through
    `_on_stop` (the reap pass below continues them and discards their
    pids), so without this the cache outlives the measurement that filled
    it: a later process reusing the pid would be answered with the dead
    process's marks, and the peak read from that answer would pass a
    regression or fail an unchanged build. Clearing here is safe in every
    direction: the cache is one deep and only ever served the back-to-back
    pair at an exit stop, which cleanup never performs.
    """
    global _marks_generation
    with _marks_lock:
        _last_marks.clear()
        _marks_generation += 1


def kill_traced(pids: set[int]) -> None:
    _drop_cached_marks()
    # Every process known to still be running, root first. Killing one at a
    # time and letting the tracer resume it is what keeps a stopped child
    # from holding the signal until it is continued; the wait below ends
    # when nothing traced is left to report, which is also the case where
    # every one of them was already reaped.
    #
    # The wait is bounded, and a pid still unreaped past the bound is
    # dropped rather than waited on forever: cleanup runs in `_peak_rss_kb`'s
    # `finally` under `_measure_lock`, so a traced process that never dies
    # on SIGKILL -- stopped in uninterruptible sleep, or a stop the resume
    # below cannot deliver -- held that lock and spun here for the life of
    # the process, deadlocking every later measurement behind a cleanup
    # meant to take milliseconds. Dropping is the same answer the
    # `ChildProcessError` path below gives a pid already gone: the caller
    # is already failing the measurement, and a descendant the kernel will
    # not reap is not this function's to wait out. The bound is well past
    # a SIGKILLed process's exit stop by orders of magnitude.
    deadline = time.monotonic() + 30.0
    # Kill order alone needs no sort: the signal reaches every pid either
    # way, and sorting the set was O(n log n) work per cleanup for a
    # root-first order nothing reads.
    for pid in pids:
        with suppress(ProcessLookupError):
            os.kill(pid, signal.SIGKILL)
    while pids:
        if time.monotonic() > deadline:
            pids.clear()
            break
        _reap_traced_pass(pids)
        if pids:
            # A process stopped at its exit stop does not die on SIGKILL
            # until the tracer resumes it, so a wait that reports nothing
            # ready is answered by resuming every survivor with the kill
            # signal, not by waiting again: the wait alone never ends. The
            # wait is per-pid now: `waitpid(-1)` reaped whichever child of
            # this process reached it first, including children this
            # measurement does not own, whose owners then waited on a pid
            # already gone.
            for survivor in list(pids):
                with suppress(OSError):
                    ptrace(PTRACE_CONT, survivor, signal.SIGKILL)
            time.sleep(0.001)


def _raise(signum: int, _frame: object) -> NoReturn:
    raise OSError(signum, signal.Signals(signum).name)


def peak_rss_kb(argv: list[str]) -> int:
    exe = shutil.which(argv[0])
    if exe is None:
        raise SystemExit(f"maxrss.py: {argv[0]}: not found")
    # A signal the default action would end this process on (SIGTERM above all:
    # a timeout or an orchestrator stopping the bench) must still reach the
    # `finally` below, or the traced child is orphaned stopped-or-running with
    # nothing left to reap it. Raising turns the signal into the exception the
    # cleanup already handles; SIGINT needs no handler, as the KeyboardInterrupt
    # it raises by default reaches the same `finally`. The previous handlers are
    # restored as the measurement ends, so a caller measuring many commands
    # keeps the dispositions it had.
    # Handlers install only on the main thread, the one place signal.signal
    # works; a caller measuring from a worker thread keeps the plain path and
    # its own signal handling, as it had before.
    previous: dict[int, object] = {}
    # Held under `_measure_lock` (see its definition): signal-handler
    # install and restore below run inside the same serialization, so two
    # measurements cannot interleave a restore over the other's handler.
    _measure_lock.acquire()
    try:
        # Inside the try, not before it: a signal arriving between the two
        # installs raised through _raise with SIGTERM already pointing at it
        # and nothing restoring it, so the disposition leaked into every
        # later measurement in this process — and arrived at an arbitrary
        # bytecode in whoever called next.
        if threading.current_thread() is threading.main_thread():
            for signum in (signal.SIGTERM, signal.SIGHUP):
                previous[signum] = signal.signal(signum, _raise)
        return _peak_rss_kb(exe, argv)
    finally:
        for signum, handler in previous.items():
            # A second signal can land while restoring: _raise is still the
            # disposition until its own signum is restored, and raising out
            # of the loop left the remaining signum pointing at _raise for
            # good. Restore is best-effort per signum for the same reason.
            with suppress(OSError):
                signal.signal(signum, handler)
        _measure_lock.release()


def _continue_traced(pid: int, pending: set[int], deliver: int = 0, *, arm: bool = False) -> None:
    """Resume one stopped process, arming its trace options first if asked.

    `arm` is for a process at its first stop: the options go on while it is
    stopped, where the call cannot be refused for a child already running
    away untraced.
    """
    if arm:
        pending.discard(pid)
        ptrace(PTRACE_SETOPTIONS, pid, TRACE_OPTIONS)
    ptrace(PTRACE_CONT, pid, deliver)


class _TraceState:
    """The sets `_on_stop` reads and writes for one measurement."""

    def __init__(self) -> None:
        self.live: set[int] = set()
        self.pending: set[int] = set()
        self.peaks: dict[int, int] = {}


def _on_stop(state: _TraceState, seen: int, status: int, argv0: str) -> None:
    """Handle one ptrace stop: read a mark, arm a new process, or deliver a signal."""
    live, pending, peaks = state.live, state.pending, state.peaks
    event = status >> 16
    stopsig = os.WSTOPSIG(status)
    if event == PTRACE_EVENT_EXIT:
        # The last moment the process exists, /proc still holding its final
        # mark. A descendant that fails this read has no number to
        # contribute, and a sum that skipped it would read short rather
        # than failed, so the refusal is the measurement's, here as for
        # the root.
        group = tgid_kb(seen)
        peaks[group] = max(peaks.get(group, 0), hwm_kb(seen))
        # The one-deep cache served this stop: drop it here, so a pid the
        # kernel hands to the next process is read fresh rather than
        # answered with this process's marks. The generation bump is what
        # stops a concurrent reader whose read began before this clear
        # from refilling the cache with the dead process's lines.
        global _marks_generation
        with _marks_lock:
            _last_marks.clear()
            _marks_generation += 1
        _continue_traced(seen, pending)
    elif event in (PTRACE_EVENT_FORK, PTRACE_EVENT_VFORK, PTRACE_EVENT_CLONE):
        child = event_pid(seen)
        if child <= 0:
            raise RuntimeError(f"{argv0}: a trace event named no child process")
        live.add(child)
        pending.add(child)
        _continue_traced(seen, pending)
    elif event == PTRACE_EVENT_EXEC:
        # A clone that execs before its delivery stop was reported is still
        # a new process to trace: the options go on at this stop, the first
        # one the tracer is guaranteed to see for it.
        _continue_traced(seen, pending, arm=seen in pending)
    elif event == PTRACE_EVENT_GROUP_STOP:
        # Continue without the stopping signal: delivering SIGSTOP would
        # stop it again at once, and the group stop is the kernel telling
        # the tracer the whole group is stopped, not a signal for it.
        _continue_traced(seen, pending)
    elif stopsig == signal.SIGSTOP and seen in pending:
        # The delivery stop a forked child arrives at: arm it now, while
        # it is stopped, or it runs away untraced and its memory is lost.
        _continue_traced(seen, pending, arm=True)
    elif stopsig == signal.SIGTRAP and seen in pending:
        # A first stop with no event asked for: a cloned thread stopped by
        # SIGTRAP where the delivery stop usually spells SIGSTOP. A trap
        # with no pending process is a genuine signal and is delivered
        # below, which is what ends a process stopped that way.
        _continue_traced(seen, pending, arm=True)
    else:
        # A genuine signal stop, SIGCHLD above all: the process is waiting
        # on it (`wait` sits in sigsuspend until SIGCHLD arrives), so
        # delivering it is what lets a shell that started work in the
        # background finish. Suppressing it here hung such a command
        # until the descendant bound refused a finished measurement.
        _continue_traced(seen, pending, stopsig)


def _poll_traced(state: _TraceState, seen: int, root: int, argv0: str) -> tuple[bool, int | None, float | None]:
    """One wait on `seen`: whether it progressed, and the root's exit if it reaped it."""
    live, pending = state.live, state.pending
    try:
        pid_got, status = os.waitpid(seen, os.WNOHANG | WALL)
    except ChildProcessError:
        live.discard(seen)
        pending.discard(seen)
        return True, None, None
    if pid_got == 0:
        return False, None, None
    if os.WIFSTOPPED(status):
        _on_stop(state, pid_got, status, argv0)
    elif os.WIFEXITED(status) or os.WIFSIGNALED(status):
        live.discard(pid_got)
        pending.discard(pid_got)
        if pid_got == root:
            return True, os.waitstatus_to_exitcode(status), time.monotonic() + DESCENDANT_WAIT_S
    else:  # pragma: no cover - no other shape
        _continue_traced(pid_got, pending)
    return True, None, None


def _trace_tree(root: int, argv0: str, state: _TraceState) -> tuple[int, dict[int, int]]:
    """Trace the root and every descendant it starts, until none is left.

    Returns the root's exit code and each process's peak. A descendant the
    root leaves running is waited for up to `DESCENDANT_WAIT_S`; past that
    the measurement is refused rather than reported short.
    """
    peaks = state.peaks
    live = state.live
    root_exit: int | None = None
    deadline: float | None = None
    while live:
        # One wait per owned pid, never `waitpid(-1)`: the any-child wait
        # reaped whichever child of this process reached it first,
        # including children this measurement does not own (a sibling
        # measurement's root, a caller's own fork), and the owner then
        # waited forever on stops already consumed. `_measure_lock` keeps
        # two measurements from interleaving here at all; the per-pid wait
        # keeps an unrelated child of the same process out of these reaps.
        progressed = False
        # Iterate a snapshot: `_poll_traced` discards reaped pids from
        # `live` as it goes, and walking the set itself would raise.
        for seen in tuple(live):
            made_progress, reaped_root, reaped_deadline = _poll_traced(state, seen, root, argv0)
            progressed = progressed or made_progress
            if reaped_root is not None:
                root_exit, deadline = reaped_root, reaped_deadline
        if not live:
            break
        if root_exit is not None and not live:
            break
        # The deadline is checked on every pass, not only a quiet one: a
        # descendant left running that keeps producing stops (a busy loop
        # stopped and continued by this tracer) is progress on every pass,
        # and gating the refusal on a pass with none let such a descendant
        # hold the measurement past the bound the refusal exists to keep.
        _refuse_unfinished(argv0, root_exit, live, deadline)
        # Pace every pass, not only a quiet one: a pass that handled a stop
        # still ends with no stop ready to handle (`WNOHANG` reported the
        # one it handled and nothing behind it), and a child generating
        # stops continuously -- a shell forking in a loop -- made every
        # pass "progress" and spun this tracer between them, measuring
        # stops at 100% of a core beside the command it measures. The
        # millisecond is the quiet pass's own pace; a stop that lands in
        # it is handled one pass later, which is why the number is
        # unchanged: `VmHWM` is read at the exit stop, not on a poll.
        time.sleep(0.001)
    if root_exit is None:
        raise RuntimeError(f"{argv0} did not reach its exec stop; tracing or exec failed")
    if live:
        raise RuntimeError(f"{argv0} exited {root_exit} with descendants unreaped; no complete measurement")
    return root_exit, peaks


def _refuse_unfinished(argv0: str, root_exit: int | None, live: set[int], deadline: float | None) -> None:
    """Refuse a root that exited leaving descendants past the wait bound."""
    if root_exit is not None and live and time.monotonic() > (deadline or 0):
        raise RuntimeError(
            f"{argv0} exited {root_exit} leaving {len(live)} descendant(s) "
            f"running past {DESCENDANT_WAIT_S:g}s; no complete measurement"
        )


def _peak_rss_kb(exe: str, argv: list[str]) -> int:
    # Resolve (or read back) the ptrace symbol here, under
    # `_measure_lock`, before the fork: the child reaches `ptrace`
    # (through `exec_traced`) before it execs, and after publication
    # that is a lock-free holder read, safe in the child. Resolving
    # here also serializes the fork against a concurrent first
    # resolution on another thread (see `_ptrace_lock`).
    _libc_ptrace()
    pid = os.fork()
    if pid == 0:
        exec_traced(exe, argv)
    # Every process this measurement still owes: the root until it is reaped
    # and each announced descendant until it is. A descendant's options go
    # on at its first stop, in `_on_stop`.
    state = _TraceState()
    state.live.add(pid)
    live = state.live
    try:
        _, status = os.waitpid(pid, 0)  # the stop the exec delivers
        if os.WIFEXITED(status) or os.WIFSIGNALED(status) or os.WSTOPSIG(status) != signal.SIGTRAP:
            raise RuntimeError(f"{argv[0]} did not reach its exec stop; tracing or exec failed")
        ptrace(PTRACE_SETOPTIONS, pid, TRACE_OPTIONS)
        ptrace(PTRACE_CONT, pid)
        root_exit, peaks = _trace_tree(pid, argv[0], state)
        if root_exit != 0:
            raise RuntimeError(f"{argv[0]} exited {root_exit}; no successful measurement")
        total = sum(peaks.values())
        # Peaks are keyed by thread group, and the root is its group's
        # leader, so the root's own mark is present under the root's pid.
        if total <= 0 or pid not in peaks:
            raise RuntimeError(f"{argv[0]} exited {root_exit}; no successful measurement")
        return total
    finally:
        if live:
            kill_traced(live)


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    # Refused before the fork, not after it. `/proc` and the ptrace constants
    # this measures with are Linux's, and on a host without them the read at
    # the exit stop raises, so the traced child is never continued and is left
    # stopped in the process table holding whatever it was launched with. The
    # caller turns a nonzero exit into a `-` for the column; it cannot reap a
    # process this script no longer knows about.
    if not sys.platform.startswith("linux"):
        print("maxrss.py: /proc is Linux only; no number to report", file=sys.stderr)
        return 1
    try:
        peak = peak_rss_kb(sys.argv[1:])
    except (OSError, RuntimeError) as err:
        print(f"maxrss.py: {err}", file=sys.stderr)
        return 1
    print(peak)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
