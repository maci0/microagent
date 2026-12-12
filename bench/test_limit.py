"""Check benchmark statuses, deadlines and descendant cleanup through POSIX sh."""

from __future__ import annotations

import os
import signal
import subprocess
import sys
import tempfile
import time
from contextlib import suppress
from pathlib import Path


def expect(condition: object, detail: object) -> None:
    if not condition:
        raise AssertionError(detail)


def cleanup_process_group(pid: int) -> None:
    # Kill the process group `pid` leads: the supervisor bench/limit.py
    # forks and setsid's, whose group holds the leader and its descendant.
    # cleanup_descendant reaches the same group through the descendant's
    # marker pid, but a failure before the descendant writes that marker
    # (a slow start under load reaching the ready timeout in
    # check_interrupt) left the supervisor -- pause()ing forever, its
    # helper killed by the finally below -- leaked (reproduced with a
    # leader stalled before its descendant; the helper pid leads no
    # group of its own, so the child is found first). Killing the group
    # through the supervisor this test's own helper spawned needs no
    # marker. A pid that does not lead its group, or leads this test's
    # own, is not that supervisor and is left alone, and a leader
    # already gone between getpgid and killpg is suppressed. So is a
    # pid past the C int a pid_t fits (2147483648 passed the sys.maxsize
    # guard above): getpgid raises OverflowError converting it, which
    # would otherwise mask the failure cleanup ran on.
    if pid <= 0 or pid > sys.maxsize:
        return
    with suppress(ProcessLookupError, PermissionError, OverflowError):
        if os.getpgid(pid) == pid and pid != os.getpgrp():
            os.killpg(pid, signal.SIGKILL)


def cleanup_child_groups(pid: int) -> None:
    # cleanup_process_group on every direct child of `pid`: the supervisor
    # is limit.py's forked child, and the helper this test spawned leads
    # no group itself. `ps` spells pid/ppid the same on Linux and macOS;
    # this runs only on a failure path, so one listing is not a hot cost.
    # A ps that fails or spells nothing leaves nothing found, which is
    # the pre-fix behaviour on that path, never a kill at a guessed pid.
    try:
        listing = subprocess.run(
            # because: the system ps, fixed argv, no shell
            ["ps", "-eo", "pid=,ppid="],  # noqa: S607
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return
    for line in listing.splitlines():
        fields = line.split()
        if len(fields) != 2:
            continue
        try:
            child, parent = int(fields[0]), int(fields[1])
        except ValueError:
            continue
        if parent == pid:
            cleanup_process_group(child)


def cleanup_descendant(marker: Path) -> None:
    # Read the marker once, by opening it: a exists() check then a second
    # open to read is a check-then-act the marker's own removal (check_deadline's
    # finally, a concurrent run on a shared directory) can interleave, leaving
    # the read to raise FileNotFoundError on the way out of a failed check.
    try:
        text = marker.read_text(encoding="utf-8")
    except FileNotFoundError:
        return
    except (UnicodeDecodeError, ValueError, OSError):
        # Suppress ValueError as well as ProcessLookupError below: this runs on the
        # way out of a failed check, and a marker read mid-write (empty or
        # partial) would otherwise raise here, masking the failure that sent
        # cleanup and leaving the descendant alive. The fixture writes the
        # marker atomically (see write_leader), so this is the backstop for a
        # marker left by anything else, not the mechanism.
        return
    # The marker holds an ASCII pid the script wrote itself. The encoding
    # is named rather than left to the locale: a run under a locale whose
    # default codec is not UTF-8 would raise UnicodeDecodeError here and
    # skip the kill, leaving the process this is cleaning up alive.
    try:
        pid = int(text)
    except ValueError:
        return
    # A stale or torn marker spelling 0, a negative, or a number past the
    # C long a pid fits in is no descendant: 0 asks getpgid about this
    # process's own group (killpg on it would SIGKILL the test), a negative
    # addresses a group rather than a descendant. A pid between the C int
    # a pid_t fits and that long still passes this guard and raises
    # OverflowError from getpgid's narrower conversion, so the suppress
    # below takes it for the same reason, never masking the failure
    # cleanup ran on.
    if pid <= 0 or pid > sys.maxsize:
        return
    # A pid whose process is gone, or whose number was recycled, is a stale
    # marker: the descendant this run wrote it for has exited, so killing by
    # the bare number (or its group) would SIGKILL a process this test never
    # started. The descendant this fixture writes is a child of the leader
    # the supervisor ran, and the supervisor called setsid, so the whole
    # chain shares one session that is not this test's, and the descendant
    # is in that session's group -- the supervisor's pid, which is its own
    # group leader and never the descendant itself. A recycled pid that
    # happens to lead its own group fails that last test and is left alone,
    # as is any pid in this test's own group.
    with suppress(ProcessLookupError, PermissionError, OverflowError):
        group = os.getpgid(pid)
        if group != pid and group != os.getpgrp() and os.getpgid(group) == group:
            os.killpg(group, signal.SIGKILL)


def invoke(directory: Path, argv: list[str], *, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    root = Path(__file__).resolve().parent.parent
    # because: source the actual local shell wrapper and run only fixture commands
    return subprocess.run(  # noqa: S603
        ["/bin/sh", "-c", 'root=$1; shift; . "$root/bench/portable.sh"; run_limited "$@"', "fixture", str(root), *argv],
        cwd=directory,
        env=env,
        capture_output=True,
        text=True,
        timeout=9,
        check=False,
    )


def write_leader(directory: Path) -> Path:
    leader = directory / "leader.py"
    leader.write_text(
        "import os, pathlib, signal, subprocess, sys, time\n"
        "child = subprocess.Popen([sys.executable, '-c', "
        "'import os, pathlib, signal; signal.signal(signal.SIGTERM, signal.SIG_IGN); "
        # The marker is staged and renamed into place, never written in place:
        # cleanup_descendant can read it on a failure path at any moment, and
        # an in-place write_text truncates first, so a reader landing between
        # the truncate and the write sees an empty or partial pid.
        'pathlib.Path("descendant.pid.tmp").write_text(str(os.getpid())); '
        'os.replace("descendant.pid.tmp", "descendant.pid"); signal.pause()' + "'])\n"
        "while not pathlib.Path('descendant.pid').exists(): time.sleep(0.01)\n"
        "if sys.argv[1] == 'normal': sys.exit(0)\n"
        "if sys.argv[1] == 'ignore': signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
        "if sys.argv[1] == 'flush':\n"
        " def stop(signum, frame):\n"
        "  time.sleep(0.1)\n"
        "  pathlib.Path('flushed').write_text(str(signum))\n"
        "  sys.exit(0)\n"
        " for signum in (signal.SIGINT, signal.SIGTERM): signal.signal(signum, stop)\n"
        "pathlib.Path('leader.ready').touch()\n"
        "signal.pause()\n",
        encoding="utf-8",
    )
    return leader


def check_argv(directory: Path, temp: str) -> None:
    unexpected = directory / "unexpected"
    result = invoke(directory, ["1", temp, "/bin/touch", str(unexpected)], env=dict(os.environ, PATH=""))
    expect(result.returncode == 2 and "python3 is required" in result.stderr, result.stderr)
    expect(not unexpected.exists(), "a measurement ran without its deadline runner")
    for seconds in ("0", "-1", "1.5", "\uff11", str(sys.maxsize + 1)):
        result = invoke(directory, [seconds, temp, "true"])
        expect(result.returncode == 2, result.stderr)
    result = invoke(directory, [str(sys.maxsize), temp, "true"])
    expect(result.returncode == 0, result.stderr)
    # A stale marker past the C int a pid_t fits (2147483648) but under
    # sys.maxsize is no descendant: getpgid's OverflowError converting
    # it must not escape cleanup, masking the failure it ran on, and
    # the same spelling handed straight to cleanup_process_group.
    marker = directory / "descendant.pid"
    marker.write_text("2147483648", encoding="utf-8")
    cleanup_descendant(marker)
    cleanup_process_group(2147483648)
    for command, expected in (
        (["/bin/sh", "-c", "exit 7"], 7),
        ([str(directory / "missing")], 127),
        (["/bin/sh", "-c", "kill -TERM $$"], 143),
    ):
        result = invoke(directory, ["1", temp, *command])
        expect(result.returncode == expected, result.stderr)


def check_deadline(directory: Path, temp: str, leader: Path) -> None:
    marker = directory / "descendant.pid"
    for mode, expected in (("normal", 0), ("term", 124), ("ignore", 124)):
        try:
            started = time.monotonic()
            result = invoke(directory, ["1", temp, sys.executable, str(leader), mode])
            # The 1-second deadline decides these cases, so the run must
            # end near it: a runner that honored the deadline but then
            # burned seconds in cleanup would pass every exit code here
            # while inflating every benchmark wall time it bounds. The
            # invoke timeout (9s) is only the hang backstop, not this.
            # "term" dies on the deadline signal, so its run ends near
            # 1s; "ignore" spends the runner's 5-second flush grace by
            # design, so its bound is the deadline plus that grace.
            if mode == "term":
                expect(time.monotonic() - started < 5, "the 1-second deadline was not enforced promptly")
            elif mode == "ignore":
                expect(time.monotonic() - started < 8, "the flush grace after the deadline ran unbounded")
            else:
                # "normal" exits at once, before any deadline: the same
                # promptness bound as "term", because a runner that
                # returned the right status seconds late would pass
                # every code here while inflating every benchmark wall
                # time it bounds. The invoke timeout (9s) is only the
                # hang backstop, not this.
                expect(time.monotonic() - started < 5, "a command that exited at once was not returned promptly")
            expect(marker.exists(), result.stderr)
            expect(result.returncode == expected, result.stderr)
            # The descendant holds stdout open while paused. communicate
            # returning proves it was killed, even if the OS has a zombie.
        except BaseException:
            cleanup_descendant(marker)
            raise
        finally:
            marker.unlink(missing_ok=True)


def check_interrupt(directory: Path, temp: str, leader: Path) -> None:
    helper = Path(__file__).with_name("limit.py")
    ready = directory / "leader.ready"
    flushed = directory / "flushed"
    marker = directory / "descendant.pid"
    for mode, signum in (("ignore", signal.SIGTERM), ("flush", signal.SIGTERM), ("flush", signal.SIGINT)):
        marker.unlink(missing_ok=True)
        ready.unlink(missing_ok=True)
        flushed.unlink(missing_ok=True)
        # because: the local runner and a synthetic Python fixture
        with subprocess.Popen(  # noqa: S603
            [sys.executable, str(helper), "30", temp, sys.executable, str(leader), mode],
            cwd=directory,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        ) as process:
            try:
                deadline = time.monotonic() + 3
                while not ready.exists() and time.monotonic() < deadline:
                    time.sleep(0.01)
                expect(ready.exists(), "the interrupt fixture did not start")
                process.send_signal(signum)
                _, errors = process.communicate(timeout=9)
                expect(process.returncode == 128 + signum, errors)

                # Read once, by opening: exists() then read_text() is check-then-act
                # a concurrent unlink/flush-write on this marker can interleave,
                # raising FileNotFoundError or reading a torn signum after the
                # flush handler's in-place write. One open maps missing/torn to
                # a failed expectation, not an exception masking the verdict.
                def flushed_text() -> str:
                    try:
                        return flushed.read_text()
                    except (FileNotFoundError, UnicodeDecodeError, ValueError, OSError):
                        return ""

                expect(
                    mode != "flush" or flushed_text() == str(signum),
                    "the command could not flush on interruption",
                )
            except BaseException:
                cleanup_descendant(marker)
                raise
            finally:
                # The supervisor is limit.py's setsid'd child, not the
                # helper: killing only the helper orphans it in pause()
                # with the leader and descendant in its group (see
                # cleanup_process_group). Kill the group first, through
                # the helper pid read before the helper is reaped, then
                # the helper itself; the with-block waits for it.
                cleanup_child_groups(process.pid)
                if process.poll() is None:
                    process.kill()


def check() -> None:
    # A `check_*` added here and never called below would sit defined and
    # unrun while the suite printed the same pass, so the defined set must
    # equal the wired set, as bench/test_maxrss.py already holds: adding a
    # check means wiring it into this function and listing it, and a drift
    # between the two is a verdict over work never done.
    wired = {"check_argv", "check_deadline", "check_interrupt"}
    defined = {name for name, fn in globals().items() if name.startswith("check_") and callable(fn)}
    expect(
        defined == wired,
        f"checks defined but not wired (or wired but gone): defined={sorted(defined)} wired={sorted(wired)}",
    )
    # Defined-and-listed is not run: deleting a `check_*` call below left
    # the set equality above green while that check never executed, so the
    # suite printed the same pass over work it no longer did. Count
    # executions through the globals every internal call resolves by name,
    # and require each wired check to have run exactly once by the time
    # the calls below return, as bench/test_maxrss.py already holds.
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
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            check_argv(directory, temp)
            leader = write_leader(directory)
            check_deadline(directory, temp, leader)
            check_interrupt(directory, temp, leader)
    finally:
        globals().update(originals)
    expect(
        sorted(ran) == sorted(wired), f"checks wired but not run exactly once: ran={sorted(ran)} wired={sorted(wired)}"
    )


if __name__ == "__main__":
    check()
    print("Benchmark deadline and descendant cleanup checks passed")
