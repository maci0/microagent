"""Check benchmark and release gate failures with local command stand-ins."""

from __future__ import annotations

import collections
import fcntl
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def last_json_line(path: Path, *, encoding: str = "utf-8") -> dict[str, object]:
    # Streamed backwards in blocks: the results files are append-only and grow
    # without bound over a bench campaign, so reading the whole file (and
    # splitting it into a list of every line) to take its last line costs
    # O(total bytes) and O(total bytes) memory per read. Backward blocks find
    # the last line in O(last-line) whenever the final block already holds two
    # newlines. Blocks are accumulated and newline-counted as they are read,
    # then joined once: rejoining (and recounting/splitting) the whole buffer
    # per block copied O(buffer) per step, quadratic in a last line spanning
    # blocks. The joined suffix holds the last line plus at most the two
    # blocks that bracket it, so the walk stays O(last-line). This is the
    # only definition: a second whole-file one below it used to shadow this
    # body for every caller.
    block = 65536
    try:
        with path.open("rb") as handle:
            handle.seek(0, 2)
            end = handle.tell()
            chunks: list[bytes] = []
            newlines = 0
            while end > 0 and newlines < 2:
                take = min(block, end)
                end -= take
                handle.seek(end)
                chunk = handle.read(take)
                chunks.append(chunk)
                newlines += chunk.count(b"\n")
            buf = b"".join(reversed(chunks))
            # A trailing newline terminates the last line rather than
            # starting an empty one after it, as the split this replaces
            # spelled it (lines[-2] over lines[-1] == ""). Strip only that
            # one terminator, and its CR in a CRLF ending: stripping every
            # trailing CR/LF would make a blank final line read as the row
            # before it.
            stripped = buf[:-1] if buf.endswith(b"\n") else buf
            if stripped.endswith(b"\r"):
                stripped = stripped[:-1]
            last = stripped[stripped.rfind(b"\n") + 1 :]
            return json.loads(last.decode(encoding)) if last.strip() else {}
    except FileNotFoundError:
        return {}


def _selftest_last_json_line() -> None:
    # Pin the backward walk byte-for-byte against the naive whole-file read
    # over shapes the suite's own files never take: a last line spanning
    # blocks, blank last lines, no trailing newline. The naive form is the
    # reference here only (not a shipped loop), so it may read whole files.
    shapes = (
        b"",
        b"\n",
        b"\n\n",
        b'{"a":1}',
        b'{"a":1}\n',
        b'{"a":1}\n{"b":2}',
        b'{"a":1}\n{"b":2}\n',
        b'{"a":1}\n\n',
        b'\n{"a":1}\n',
        b"  \n",
        b'{"a":1}\n   ',
        b'{"a":1}\n   \n',
        b"x" * 65537 + b'\n{"x":1}\n',
        b'{"z":9}\n' + b'{"a":"' + b"x" * 200000 + b'"}\n',
        b'{"z":9}\n' + b'{"a":"' + b"x" * 200000 + b'"}',
    )
    for data in shapes:
        with tempfile.NamedTemporaryFile(delete=False) as handle:
            handle.write(data)
            name = handle.name
        try:
            lines = data.decode("utf-8").split("\n")
            last = lines[-2] if lines[-1] == "" and len(lines) > 1 else lines[-1]
            want = json.loads(last) if last.strip() else {}
            expect(last_json_line(Path(name)) == want, (len(data), want))
        finally:
            Path(name).unlink(missing_ok=True)


def count_lines(path: Path) -> int:
    # O(1)-memory line count for the 10ms polls below: splitlines() would
    # materialize a list of every line per trip just to count them. The
    # trailing chunk settles whether a final line lacks its newline, which
    # splitlines counts and a bare newline count would miss.
    try:
        seen = 0
        tail = b""
        with path.open("rb") as handle:
            for chunk in iter(lambda: handle.read(65536), b""):
                seen += chunk.count(b"\n")
                tail = chunk
        return seen + (1 if tail and not tail.endswith(b"\n") else 0)
    except FileNotFoundError:
        return 0


def expect(condition: object, detail: object) -> None:
    if not condition:
        raise AssertionError(detail)


def executable(path: Path, body: str) -> None:
    path.write_text(f"#!{sys.executable}\n{body}", encoding="utf-8")
    path.chmod(0o700)


def run(script: Path, *args: str, env: dict[str, str], **changes: str) -> subprocess.CompletedProcess[str]:
    # because: actual local scripts, with synthetic commands and no provider requests
    return subprocess.run(  # noqa: S603
        ["/bin/sh", str(script), *args],
        cwd=ROOT,
        env=dict(env, **changes),
        # A stand-in that reads stdin to its end hangs on a caller's open pipe.
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=15,
        check=False,
    )


def commit_fixture(fixture: Path, detail: str) -> None:
    git = shutil.which("git")
    if git is None:
        raise AssertionError(detail)
    # because: initialize only this private temporary checkout for the real benchmark clone
    subprocess.run([git, "init", "-q", str(fixture)], check=True)  # noqa: S603
    # because: stage the synthetic checkout, without touching this project's index
    subprocess.run([git, "-C", str(fixture), "add", "-A"], check=True)  # noqa: S603
    # because: record the fixture commit that gauntlet.sh checks out
    subprocess.run(  # noqa: S603
        [
            git,
            "-C",
            str(fixture),
            "-c",
            "user.email=fixture@example.test",
            "-c",
            "user.name=fixture",
            "commit",
            "-qm",
            "fixture",
        ],
        check=True,
    )


def check_row_counts() -> None:
    """A negative or fractional count is absent, never a negative measurement.

    `wall_s` is a duration and `tokens` a count: `-0.5` seconds names a clock
    that moved backwards between its readings, and `12.5` tokens raised out of
    `int()` and cost the whole row. Both read as null beside the `null` and
    `-` spellings the shells already pass for unmeasured fields, so a reader
    averaging the file never sees a negative duration drag a mean down.
    """
    cases = (
        ("row.py", ("run", "agent", "task", "-0.5", "-5", "+1/-0", "pass"), ("wall_s", "tokens")),
        ("row.py", ("run", "agent", "task", "1.5", "12.5", "+1/-0", "pass"), ("tokens",)),
        ("review_row.py", ("run", "agent", "1", "0", "2", "-5", "10", "ok", "0"), ("wall_s",)),
        ("review_row.py", ("run", "agent", "1", "0", "2", "12.5", "10", "ok", "0"), ("wall_s",)),
        ("row.py", ("run", "agent", "task", "1", "9007199254740993", "+1/-0", "pass"), ("tokens",)),
        ("review_row.py", ("run", "agent", "1", "0", "2", "1", "9007199254740993", "ok", "0"), ("tokens",)),
    )
    for name, args, null_fields in cases:
        # because: this repository's own row scripts/builders, over synthetic counts/fields
        result = subprocess.run(  # noqa: S603
            [sys.executable, str(ROOT / "bench" / name), *args],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        expect(result.returncode == 0, (name, args, result))
        row = json.loads(result.stdout)
        for field in null_fields:
            expect(row[field] is None, (name, args, row))


def check_row_keys_and_verdicts() -> None:
    """A blank key or an unknown verdict is refused whole, never filed.

    `task` is half of the results file's key alongside `run` and `agent`,
    and `result` is the verdict readers group on: a blank task or a padded,
    empty, or invented verdict would commit beside measured rows and drop
    out of every per-task and per-verdict total silently, the same drop
    `review_row.py` refuses for an unknown `verify`. The spellings run.sh
    actually passes -- `pass`, `fail(check=…,agent=…)`, and its harness
    errors -- still record.
    """
    refused = (
        ("row.py", ("run", "agent", "", "1", "2", "+1/-0", "pass")),
        ("row.py", ("run", "agent", "  ", "1", "2", "+1/-0", "pass")),
        ("row.py", ("run", "agent", "task", "1", "2", "+1/-0", "")),
        ("row.py", ("run", "agent", "task", "1", "2", "+1/-0", "bogus")),
        ("row.py", ("run", "agent", "task", "1", "2", "+1/-0", "pass ")),
        ("row.py", ("run", "agent", "task", "1", "2", "+1/-0", "ok")),
    )
    for name, args in refused:
        # because: this repository's own row scripts, over synthetic keys/verdicts
        result = subprocess.run(  # noqa: S603
            [sys.executable, str(ROOT / "bench" / name), *args],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        expect(result.returncode != 0 and not result.stdout.strip(), (name, args, result))
    recorded = (
        ("row.py", ("run", "agent", "task", "1", "2", "+1/-0", "pass")),
        ("row.py", ("run", "agent", "task", "1", "2", "+1/-0", "fail(check=2,agent=1)")),
        ("row.py", ("run", "agent", "task", "1", "2", "+1/-0", "setup-error")),
        ("row.py", ("run", "agent", "task", "1", "2", "+1/-0", "check-error")),
    )
    for name, args in recorded:
        # because: this row runs only this repository's own bench/row.py over fixed recorded cases
        result = subprocess.run(  # noqa: S603
            [sys.executable, str(ROOT / "bench" / name), *args],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        expect(result.returncode == 0, (name, args, result))
        expect(json.loads(result.stdout)["result"] == args[-1], (name, args, result))


def check_gauntlet_elapsed_rounding() -> None:
    """`bench/gauntlet.sh` rounds nanoseconds to whole seconds once.

    The elapsed line added half a second and then formatted with `%.0f`,
    which rounds a second time: 17.4 s recorded 18 and 0.4 s recorded 1, so
    every sub-second review was billed a whole second it did not take. The
    conversion is read out of the script itself and run over synthetic
    readings, so a spelling that rounds twice -- or that loses a backwards
    clock as a plausible 0 -- fails here rather than in the results file.
    """
    source = (ROOT / "bench/gauntlet.sh").read_text(encoding="utf-8")
    needle = 'elapsed=$(echo "$end $start" | awk \''
    expect(needle in source, "the elapsed conversion this check runs is not in gauntlet.sh")
    program = source.split(needle, 1)[1].split("')", 1)[0]
    expect("500000000" not in program, "gauntlet.sh adds a half-second before rounding to whole seconds")
    cases = (
        ("400000000 0", "0"),
        ("1400000000 0", "1"),
        ("17400000000 0", "17"),
        ("0 400000000", "-"),
        ("0 0", "0"),
    )
    for readings, want in cases:
        # because: this repository's own elapsed conversion, over synthetic clock readings
        result = subprocess.run(  # noqa: S603
            [shutil.which("awk") or "awk", program],
            input=readings + "\n",
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        expect(result.returncode == 0 and result.stdout == want, (readings, want, result))


def check_overhead_grep_failed(commands: Path, env: dict[str, str]) -> None:
    """A grep failing over a completed scan leaves the level unproven, and says so.

    Exit 2 is past grep's no-match 1: read as no-match it passed a
    baseline-only disassembly with no warning while no register search
    had run, so the row must say `level-unscanned` here too. Both tools
    are on PATH here, so the scan was attempted on a machine that could
    run it: the row is refused (`-` columns, measured failure) rather
    than timed beside measured rows at exit 0.
    """
    executable(commands / "objdump", "print(' 123: movdqa %xmm0, %xmm1')\n")
    executable(commands / "grep", "import sys; sys.exit(2)\n")
    try:
        grep_failed = run(ROOT / "bench/overhead.sh", "microagent", env=env)
        expect(
            grep_failed.returncode == 1
            and "level-unscanned" in grep_failed.stderr
            and "decides nothing" in grep_failed.stderr
            and "microagent              -" in grep_failed.stdout,
            grep_failed,
        )
    finally:
        (commands / "grep").unlink()
        (commands / "objdump").unlink()


def check_overhead_vex_xmm(commands: Path, env: dict[str, str]) -> None:
    """A VEX-encoded %xmm form is past the SSE2 baseline, %ymm or not.

    An AVX build can keep values in %xmm with VEX encoding and fault on
    a baseline CPU, so a YMM-only scan credited it to the shipped level.
    The widened pattern harbor.sh/run.sh use must refuse it here too.
    """
    executable(commands / "objdump", "print(' 123: vmovaps %xmm0, %xmm1')\n")
    vex_xmm = run(ROOT / "bench/overhead.sh", "microagent", env=env)
    expect(vex_xmm.returncode == 1 and "YMM/ZMM" in vex_xmm.stderr and "baseline" in vex_xmm.stderr, vex_xmm)


def check_overhead_unknown_invocation(directory: Path, commands: Path, env: dict[str, str]) -> None:
    """An on-PATH harness with no invocation is a failed case, not a vanish.

    `grok` is in overhead.sh's default list but portable.sh spells no
    invocation for it. Discovery found it on PATH, so dropping its row
    while another harness measured exited 0 over fewer results than
    cases. Its row prints with no wall figure and the run fails; a
    named run keeps the refusal exit 2.
    """
    # A harness on PATH with no known invocation (grok is in the
    # default list) is a case of the run: its row prints with no
    # wall figure and the run fails, rather than the harness
    # vanishing from a discovery table that still exits 0 because
    # another harness measured. A named run keeps exit 2.
    executable(commands / "grok", "import sys\nprint('pong')\n")
    executable(commands / "claude", "import sys\nprint('pong')\n")
    named_unknown = run(ROOT / "bench/overhead.sh", "grok", env=env)
    expect(
        named_unknown.returncode == 2
        and "grok" in named_unknown.stdout
        and "no known invocation" in named_unknown.stderr,
        named_unknown,
    )
    bare = directory / "bare-bin"
    bare.mkdir()
    for tool in ("python3", "dirname", "mktemp", "mkdir", "rm", "awk", "perl", "uname", "sleep"):
        found = shutil.which(tool)
        if found is not None:
            (bare / tool).symlink_to(found)
        elif tool == "python3":
            raise AssertionError(f"{tool} is required for the bare-PATH stand-in")
    bare_env = dict(env, PATH=f"{commands}{os.pathsep}{bare}", BENCH_WORK=str(directory / "bare-work"))
    discovery = run(ROOT / "bench/overhead.sh", env=bare_env)
    expect(
        discovery.returncode == 1
        and "grok" in discovery.stdout
        and "claude" in discovery.stdout
        and "no known invocation" in discovery.stderr,
        discovery,
    )


def check_overhead_tokens_bound(commands: Path, env: dict[str, str]) -> None:
    """Tokens obey the 2**53-1 bound, and only a plain integer spelling counts.

    Past the bound the spelling reads `-`, and a bare total after its
    own usage line must not outvote that line, as `bench/run.sh` reads
    it. The bound itself still measures. A float or exponent total is
    no integer count either: the reader took the digits before the
    `.` or `e`, so `1.5` and `1e3` read as a measured count of 1.
    """
    executable(
        commands / "claude",
        "print('pong')\nprint('{\"total_tokens\":9007199254740993}')\n",
    )
    huge = run(ROOT / "bench/overhead.sh", "claude", env=env)
    expect(huge.returncode == 0 and huge.stdout.splitlines()[2].split()[-1] == "-", huge)
    executable(
        commands / "claude",
        "print('pong')\nprint('{\"total_tokens\":9007199254740991}')\n",
    )
    at_bound = run(ROOT / "bench/overhead.sh", "claude", env=env)
    expect(at_bound.returncode == 0 and at_bound.stdout.splitlines()[2].split()[-1] == "9007199254740991", at_bound)
    for bogus in ("1.5", "1e3"):
        executable(
            commands / "claude",
            f'print(\'pong\')\nprint(\'{{"type":"usage","total_tokens":{bogus}}}\')\n',
        )
        floated = run(ROOT / "bench/overhead.sh", "claude", env=env)
        expect(floated.returncode == 0 and floated.stdout.splitlines()[2].split()[-1] == "-", (bogus, floated))
    executable(
        commands / "claude",
        "print('pong')\n"
        'print(\'{"type":"usage","usage":{"prompt_tokens":10,"completion_tokens":1,"total_tokens":11}}\')\n'
        "print('{\"total_tokens\":999999}')\n",
    )
    quoted = run(ROOT / "bench/overhead.sh", "claude", env=env)
    expect(quoted.returncode == 0 and quoted.stdout.splitlines()[2].split()[-1] == "11", quoted)


def check_overhead_no_answer() -> None:
    """A one-shot run that never answered is not the fastest measured row.

    `bench/overhead.sh` asks for exactly pong and reports the wall time of
    running it. A harness that exits 0 printing nothing else did no such
    work, so its near-zero wall time read as a measured startup beside real
    answers and the run exited 0. The row is `no-answer` and the run fails,
    the same measured-failure exit a nonzero rc takes here. A stand-in that
    answers pong is the control: it still measures.
    """
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp)
        commands = directory / "bin"
        commands.mkdir()
        env = dict(os.environ, PATH=f"{commands}{os.pathsep}{os.environ['PATH']}", BENCH_WORK=str(directory / "work"))
        # overhead.sh scans the CPU level only on an x86_64 host, so the
        # scan cases below name that host on every runner, arm64 included.
        executable(commands / "uname", "print('x86_64')\n")
        # maxrss.py is Linux-only, and overhead.sh fails a row with no peak,
        # so the answered control below measures only with a peak to read:
        # a stand-in python3 answers the maxrss probe and runs the rest.
        executable(
            commands / "python3",
            "import subprocess,sys\n"
            "if any('maxrss' in a for a in sys.argv[1:]):\n"
            " print('123')\n"
            " sys.exit(0)\n"
            f"sys.exit(subprocess.run([{sys.executable!r}] + sys.argv[1:]).returncode)\n",
        )
        # Names portable.sh's harness_argv knows, or overhead.sh skips the
        # agent as unmeasurable before the pong prompt is ever run.
        executable(commands / "claude", "import sys\nprint('pong')\n")
        executable(
            commands / "hyperfine",
            "import pathlib,sys\n"
            "destination = pathlib.Path(sys.argv[sys.argv.index('--export-json') + 1])\n"
            'destination.write_text(\'{"results":[{"mean":0.001}]}\')\n',
        )
        # A microagent --version naming another mode fails the run, so a
        # direct overhead run cannot read a Debug figure as shipped: the
        # row is still printed, but the exit is the measured failure.
        executable(
            commands / "microagent",
            "import sys\nprint('pong')\nif '--version' in sys.argv: print('microagent 0.0.0 (Debug)')\n",
        )
        debug = run(ROOT / "bench/overhead.sh", "microagent", env=env)
        expect(debug.returncode == 1 and "not ReleaseSmall" in debug.stderr, debug)
        # A version line that names no shipped mode at all -- empty, garbled,
        # or another tool's -- is no more proof of ReleaseSmall than Debug
        # is: the guard passes only a line ending in the shipped mode, so a
        # stand-in printing nothing for --version fails the row as the
        # wrong-mode refused case above does, not as a measured startup.
        executable(commands / "microagent", "import sys\nprint('pong')\n")
        unbadged = run(ROOT / "bench/overhead.sh", "microagent", env=env)
        expect(unbadged.returncode == 1 and "not ReleaseSmall" in unbadged.stderr, unbadged)
        # A multi-line capture whose last line ends in the badge is not the
        # one version line `microagent --version` prints: matched over the
        # whole capture, the badge pattern passed a banner over a garbled
        # first line, so a direct run read that figure as shipped.
        executable(
            commands / "microagent",
            "import sys\nprint('pong')\n"
            "if '--version' in sys.argv:\n print('garbled'); print('microagent 0.0.0 (ReleaseSmall)')\n",
        )
        multiline = run(ROOT / "bench/overhead.sh", "microagent", env=env)
        expect(multiline.returncode == 1 and "not ReleaseSmall" in multiline.stderr, multiline)
        # The badge names the mode but no CPU level: a `-Dcpu=native`
        # ReleaseSmall binary badges identically, so on x86_64 a `%ymm`
        # in its disassembly is a wider level than the shipped baseline
        # (build.zig's default) and its figure must fail the row the
        # same way harbor.sh refuses it, not time as shipped. The
        # stand-in objdump prints the register; removing the scan
        # passes this case as a measured row, which is the fault.
        executable(commands / "objdump", "print(' 123: vmovdqa %ymm0, %ymm1')\n")
        executable(
            commands / "microagent",
            "import sys\n"
            "if '--version' in sys.argv: print('microagent 0.0.0 (ReleaseSmall)')\n"
            "elif '--print' not in sys.argv: print('pong')\n",
        )
        wide = run(ROOT / "bench/overhead.sh", "microagent", env=env)
        expect(wide.returncode == 1 and "YMM/ZMM" in wide.stderr and "baseline" in wide.stderr, wide)
        check_overhead_vex_xmm(commands, env)
        # Control: the same badge with a baseline-level disassembly
        # (xmm only, which baseline emits) still measures.
        executable(commands / "objdump", "print(' 123: movdqa %xmm0, %xmm1')\n")
        narrow = run(ROOT / "bench/overhead.sh", "microagent", env=env)
        # The measured row is the one-shot prompt's, beside the YMM
        # refusal's `-` row; a silent stand-in would read no-answer.
        expect(narrow.returncode == 1 and "no-answer" in narrow.stdout and "YMM/ZMM" not in narrow.stderr, narrow)
        (commands / "objdump").unlink()
        # A scan that could not run (objdump exits 1 over an unreadable
        # binary) decides nothing about the level: the row must say its
        # level is unproven (`level-unscanned`) rather than passing the
        # level check in silence, and a `%ymm` it printed before failing
        # must not read as a proven wide level either. The scan was
        # attempted (objdump is on PATH), so the run fails with a `-`
        # row instead of timing the figure as proven baseline.
        executable(commands / "objdump", "import sys; print(' 123: vmovdqa %ymm0, %ymm1'); sys.exit(1)\n")
        unscanned = run(ROOT / "bench/overhead.sh", "microagent", env=env)
        expect(
            unscanned.returncode == 1
            and "level-unscanned" in unscanned.stderr
            and "YMM/ZMM" not in unscanned.stderr
            and "microagent              -" in unscanned.stdout,
            unscanned,
        )
        (commands / "objdump").unlink()
        check_overhead_grep_failed(commands, env)
        # Names portable.sh's harness_argv knows, or overhead.sh skips the
        # agent as unmeasurable before the pong prompt is ever run. The
        # stand-in must badge itself ReleaseSmall or the mode guard refuses
        # it before the pong prompt is ever run. Its disassembly scan needs
        # the clean fake objdump too: the real one cannot read a script
        # stand-in, and a failed scan now refuses the row before the pong
        # prompt, which is the level-unscanned case above, not this one.
        executable(commands / "objdump", "print(' 123: movdqa %xmm0, %xmm1')\n")
        executable(
            commands / "microagent",
            "import sys\n"
            "if '--version' in sys.argv: print('microagent 0.0.0 (ReleaseSmall)')\n"
            "elif '--print' not in sys.argv: print('pong')\n",
        )
        silent = run(ROOT / "bench/overhead.sh", "microagent", env=env)
        expect(silent.returncode == 1 and "no-answer" in silent.stdout and "without answering" in silent.stderr, silent)
        check_overhead_unknown_invocation(directory, commands, env)
        answered = run(ROOT / "bench/overhead.sh", "claude", env=env)
        expect(answered.returncode == 0 and "no-answer" not in answered.stdout, answered)
        # A substring is not the answer: `spongebob` and a banner that
        # merely mentions pong both carry the word's letters without
        # answering, so each must read `no-answer`, never a measured
        # one-shot wall over a request nobody answered. A bare answer
        # on its own line still measures (the `answered` control).
        for body in ("print('spongebob')\n", "print('pongstar')\n"):
            executable(commands / "claude", body)
            missed = run(ROOT / "bench/overhead.sh", "claude", env=env)
            expect(missed.returncode == 1 and "no-answer" in missed.stdout, missed)
        check_overhead_tokens_bound(commands, env)


def check_overhead_version_signal() -> None:
    """A TERM during the `--version` mode probe stops the probe at once.

    The probe ran through `mode_line=$(run_bounded ...)`: a command
    substitution forks, and the parent's trap is deferred behind it until
    the substitution returns, so a TERM waited out the probe's full 30 s
    bound and never reached the child. Captured to a file instead (as the
    maxrss probe already is), the trap interrupts the join, forwards TERM
    to the supervisor, and the child is gone in about a second.
    """
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp)
        commands = directory / "bin"
        commands.mkdir()
        pid_file = directory / "child-pid"
        executable(
            commands / "microagent",
            "import os,sys,time\n"
            "if '--version' in sys.argv:\n"
            f" open({str(pid_file)!r}, 'w').write(str(os.getpid()))\n"
            " time.sleep(25)\n"
            " print('microagent 0.0.0 (ReleaseSmall)')\n"
            "else: print('pong')\n",
        )
        env = dict(
            os.environ,
            PATH=f"{commands}{os.pathsep}{os.environ['PATH']}",
            BENCH_WORK=str(directory / "work"),
        )
        # because: the real overhead script over a synthetic hanging --version
        process = subprocess.Popen(  # noqa: S603
            ["/bin/sh", str(ROOT / "bench/overhead.sh"), "microagent"],
            cwd=ROOT,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            deadline = time.monotonic() + 10
            while not pid_file.exists():
                expect(time.monotonic() < deadline, "overhead never started its --version probe")
                expect(process.poll() is None, "overhead exited before its --version probe")
                time.sleep(0.02)
            sent = time.monotonic()
            process.send_signal(15)  # SIGTERM, to the waiting shell only
            _, errors = process.communicate(timeout=15)
            expect(process.returncode == 143, (process.returncode, errors))
            took = time.monotonic() - sent
            expect(took < 10, f"TERM took {took:.1f}s to stop the probe: {errors}")
            child = pid_file.read_text().strip()
            expect(not child or not Path(f"/proc/{child}").exists(), f"the --version child {child} survived the TERM")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()


def check_overhead_scan_signal() -> None:
    """A TERM during the objdump CPU-level scan stops the scan at once.

    The scan ran as a foreground `objdump | grep` pipeline: the parent
    shell waits on a pipeline directly, so the trap is deferred behind
    the whole disassembly (24.5s against a 25s fake objdump here), the
    trap's `stop_child` never reached the scan, and no bound existed
    for a hung objdump at all. Bounded through `run_bounded` like the
    other probes, the trap interrupts the join, forwards TERM to the
    supervisor, and the scan is gone in about a second.
    """
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp)
        commands = directory / "bin"
        commands.mkdir()
        pid_file = directory / "child-pid"
        # The scan runs only on an x86_64 host; name one on every runner.
        executable(commands / "uname", "print('x86_64')\n")
        executable(
            commands / "microagent",
            "import sys\nif '--version' in sys.argv: print('microagent 0.0.0 (ReleaseSmall)')\nelse: print('pong')\n",
        )
        executable(
            commands / "objdump",
            "import os,time\n"
            f"open({str(pid_file)!r}, 'w').write(str(os.getpid()))\n"
            "time.sleep(25)\n"
            "print(' 123: movdqa %xmm0, %xmm1')\n",
        )
        env = dict(
            os.environ,
            PATH=f"{commands}{os.pathsep}{os.environ['PATH']}",
            BENCH_WORK=str(directory / "work"),
        )
        # because: the real overhead script over a synthetic hanging scan
        process = subprocess.Popen(  # noqa: S603
            ["/bin/sh", str(ROOT / "bench/overhead.sh"), "microagent"],
            cwd=ROOT,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            deadline = time.monotonic() + 10
            while not pid_file.exists():
                expect(time.monotonic() < deadline, "overhead never started its objdump scan")
                expect(process.poll() is None, "overhead exited before its objdump scan")
                time.sleep(0.02)
            sent = time.monotonic()
            process.send_signal(15)  # SIGTERM, to the waiting shell only
            _, errors = process.communicate(timeout=15)
            expect(process.returncode == 143, (process.returncode, errors))
            took = time.monotonic() - sent
            expect(took < 10, f"TERM took {took:.1f}s to stop the scan: {errors}")
            child = pid_file.read_text().strip()
            expect(not child or not Path(f"/proc/{child}").exists(), f"the objdump child {child} survived the TERM")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()


def check_bench_mode_refused() -> None:
    """bench/run.sh refuses a non-ReleaseSmall microagent, as overhead/gauntlet do.

    `make bench` pins ReleaseSmall, but a direct `sh bench/run.sh` takes
    whatever `microagent` PATH names. Without the refusal a Debug binary's
    wall/tokens rows appended to bench/results.jsonl read as shipped-mode
    measurements. The refusal writes no row and exits 2 (skipped).
    """
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp)
        commands = directory / "bin"
        commands.mkdir()
        env = dict(os.environ, PATH=f"{commands}{os.pathsep}{os.environ['PATH']}", BENCH_WORK=str(directory / "work"))
        executable(commands / "microagent", "import sys\nprint('microagent 0.0.0 (Debug)')\n")
        # Point the script at a scratch results file via a copied bench tree:
        # run.sh appends to $root/bench/results.jsonl beside itself, so copy
        # the fixture the way check_rows does and read the copy back.
        bench = directory / "bench"
        bench.mkdir()
        for name in ("run.sh", "monotonic.sh", "portable.sh", "rows.sh", "limit.py", "row.py"):
            (bench / name).write_bytes((ROOT / "bench" / name).read_bytes())
        task = bench / "tasks/fixture"
        task.mkdir(parents=True)
        (task / "setup.sh").write_text("printf '%s\\n' fixture > answer.txt\n")
        (task / "check.sh").write_text("exit 0\n")
        (task / "prompt.txt").write_text("Synthetic fixture\n")
        results = bench / "results.jsonl"
        results.write_text("")
        result = run(bench / "run.sh", "microagent", env=env)
        expect(result.returncode == 2 and "not ReleaseSmall" in result.stderr, result)
        expect(results.read_text() == "", result)
        # A version line naming no mode at all is refused the same way: only
        # a line ending in the shipped mode passes, so an empty or garbled
        # --version cannot stand in for ReleaseSmall beside shipped rows.
        executable(commands / "microagent", "import sys\nprint('garbled with no mode')\n")
        result = run(bench / "run.sh", "microagent", env=env)
        expect(result.returncode == 2 and "not ReleaseSmall" in result.stderr, result)
        expect(results.read_text() == "", result)


def check_harbor_mode(root: Path, env: dict[str, str], commands: Path, record: Path) -> None:
    """The microagent arm refuses a binary not badged ReleaseSmall, before harbor runs.

    `bench/harbor.sh`'s microagent arm uploads the adapter's binary and its
    trials are read as shipped-mode figures, yet it held no mode guard at
    all: a Debug binary named by `MICROAGENT_BINARY` was scored beside
    ReleaseSmall rows. The guard reads that binary's `--version` before
    harbor starts and refuses (exit 2, nothing recorded) unless the line
    ends in the shipped mode. A missing binary falls through to the
    adapter's own missing-binary message rather than reading as a mode
    refusal, and the shipped badge is the control that lifts it.
    """
    record.unlink(missing_ok=True)
    executable(commands / "microagent", "import sys\nprint('microagent 0.0.0 (Debug)')\n")
    result = run(
        root / "bench/harbor.sh", "deepswe", "microagent", env=env, MICROAGENT_BINARY=str(commands / "microagent")
    )
    expect(result.returncode == 2 and "not ReleaseSmall" in result.stderr and not record.exists(), result)
    executable(commands / "microagent", "import sys\nprint('garbled with no mode')\n")
    result = run(
        root / "bench/harbor.sh", "deepswe", "microagent", env=env, MICROAGENT_BINARY=str(commands / "microagent")
    )
    expect(result.returncode == 2 and "not ReleaseSmall" in result.stderr and not record.exists(), result)
    executable(commands / "microagent", "import sys\nprint('microagent 0.0.0 (ReleaseSmall)')\n")
    result = run(
        root / "bench/harbor.sh", "deepswe", "microagent", env=env, MICROAGENT_BINARY=str(commands / "microagent")
    )
    expect(result.returncode == 0 and record.exists(), result)
    record.unlink(missing_ok=True)
    (commands / "microagent").unlink()


def check_numeric_edges() -> None:
    """Durations and measured times stay exact, finite, and non-negative.

    `bench/gauntlet.sh` summed its `-t` duration in awk doubles, so
    `9007199254740993s` read back as `9007199254740992` and a huge duration
    printed `1e+24` for shell arithmetic to refuse or wrap (a bound of
    `4611686018427387904` times 4 reviews read back as 600). The bound is
    now summed and multiplied in exact integers and refused past the signed
    long limit.py takes, so the script is run here with no `gauntlet` on
    PATH: a bound it accepted falls through to that refusal, one it refused
    names the duration instead. `bench/overhead.sh` likewise printed a
    negative or infinite hyperfine mean (`-1` -> `-1000.0` ms, `1e999` ->
    `inf`) and a backwards clock pair as a negative wall time, each beside
    real measurements; both now read as the unmeasured `-` / `no-clock`
    spellings the scripts already use. The startup conversion's Decimal
    precision is sized to the mean's spelling: at a fixed 80 digits the
    product was rounded before it was quantized, so a mean of
    0.0001499... ms-scale seconds with a hundred 9s crossed the 0.15 ms
    tie on that rounding and recorded 0.2 ms instead of 0.1 ms.
    """
    plain = dict(os.environ, PATH="/usr/bin:/bin")
    for timeout, reviews, refused in (
        ("9007199254740993s", "1", False),
        ("8m", "3", False),
        ("1h30m", "2", False),
        ("08s", "010", False),
        ("999999999999999999999999s", "1", True),
        ("4611686018427387904s", "4", True),
        ("0s", "1", True),
        ("90x", "1", True),
        # Past int()'s 4300-digit conversion limit, zeros and all, and a
        # reviews cap past it: both refuse on their spelling rather than
        # raising out of int() with a traceback beside the refusal.
        ("0" * 5000 + "8m", "1", False),
        ("8m", "0" * 5000 + "3", False),
    ):
        result = run(ROOT / "bench/gauntlet.sh", env=plain, GAUNTLET_TIMEOUT=timeout, GAUNTLET_MAX_REVIEWS=reviews)
        expect(result.returncode == 2, (timeout, reviews, result))
        named = "is not a duration gauntlet accepts" in result.stderr or "overflows the shell bound" in result.stderr
        expect(named == refused, (timeout, reviews, refused, result))

    source = (ROOT / "bench/overhead.sh").read_text(encoding="utf-8")
    needle = 'wall=$(echo "$end $start" | awk \''
    expect(needle in source, "the wall conversion this check runs is not in overhead.sh")
    program = source.split(needle, 1)[1].split("')", 1)[0]
    # Past 2**53 the readings must still order by their digits: compared as
    # awk doubles, 9007199254740992 < 9007199254740993 is false (both read as
    # the same double), so a backwards pair printed a 10000000.0 s wall --
    # at 10**19 ns a 100000000000.0 s wall -- beside real measurements
    # instead of no-clock, and the run exited 0 over it.
    for readings, want in (
        ("5000000000 0", "5.0"),
        ("0 5000000000", "no-clock"),
        ("0 0", "0.0"),
        ("9007199254740992 9007199254740993", "no-clock"),
        ("9007199254740993 9007199254740992", "0.0"),
        ("10000000000000000000 10000000000000000001", "no-clock"),
        ("10000000000000000001 10000000000000000000", "0.0"),
    ):
        # because: this repository's own wall conversion, over synthetic clock readings
        result = subprocess.run(  # noqa: S603
            [shutil.which("awk") or "awk", program],
            input=readings + "\n",
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        expect(result.returncode == 0 and result.stdout == want, (readings, want, result))

    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp)
        commands = directory / "bin"
        commands.mkdir()
        env = dict(os.environ, PATH=f"{commands}{os.pathsep}{os.environ['PATH']}", BENCH_WORK=str(directory / "work"))
        executable(commands / "claude", "import sys\nprint('pong')\n")
        for mean, measured, shape, startup in (
            ("0.001", True, '{"results":[{"mean":%s}]}', "1.0"),
            ("-1", False, '{"results":[{"mean":%s}]}', "-"),
            ("1e999", False, '{"results":[{"mean":%s}]}', "-"),
            # Just below the 0.15 ms tie at a hundred digits: the fixed
            # precision this replaced rounded the product up onto the
            # tie first and recorded 0.2 ms; the half-up 0.1 ms stands.
            ("0.000149" + "9" * 100, True, '{"results":[{"mean":%s}]}', "0.1"),
            # A pretty-printed export can end the mean line: no comma or
            # brace follows it, so the line's end is the terminator.
            ("0.001", True, '{\n  "results": [{"mean": %s}]\n}', "1.0"),
            # The mean is read as JSON under `results[0].mean`, and the
            # export must hold exactly that one result this script asks
            # for: a bare top-level mean, an earlier field's mean, or a
            # second result beside the first each refused `-` rather
            # than printing another benchmark's startup as this one's.
            ("0.001", False, '{\n  "mean": %s\n}', "-"),
            ("0.001", True, '{"mean":999,"results":[{"mean":%s}]}', "1.0"),
            ("0.001", False, '{"results":[{"mean":%s},{"mean":9}]}', "-"),
        ):
            executable(
                commands / "hyperfine",
                "import pathlib,sys\n"
                "destination = pathlib.Path(sys.argv[sys.argv.index('--export-json') + 1])\n"
                f"destination.write_text({(shape % mean)!r})\n",
            )
            result = run(ROOT / "bench/overhead.sh", "claude", env=env)
            lines = result.stdout.splitlines()
            columns = lines[2].split() if len(lines) > 2 else []
            expect(bool(columns) and (columns[1] != "-") == measured, (mean, measured, result))
            expect(columns[1] == startup, (mean, startup, result))


def check_gauntlet_verify_failed(directory: Path, env: dict[str, str]) -> None:
    """A gauntlet row whose verify failed fails the run, not only the row.

    `bench/gauntlet.sh` records `verify: FAILED` for a patched tree its own
    check refused, but the script's exit was the missing-harness refusal
    alone, so it exited 0 over a broken diff: a caller gating on the exit
    merged what the row said not to. The row is kept and the exit is the
    measured failure, `1`, the code `bench/overhead.sh` gives a failed run.
    """
    fixture = directory / "verify-failed"
    bench = fixture / "bench"
    bench.mkdir(parents=True)
    for name in ("monotonic.sh", "portable.sh", "limit.py", "rows.sh", "review_row.py", "counts.py", "gauntlet.sh"):
        (bench / name).write_bytes((ROOT / "bench" / name).read_bytes())
    commit_fixture(fixture, "Git is required for the gauntlet verify fixture")
    commands = directory / "bin"
    executable(commands / "gauntlet", "print('  Passed: 1')\nprint('  Failed: 0')\nprint('Tokens: 1')\n")
    executable(commands / "verify-agent", "pass\n")
    verify_env = dict(env, GAUNTLET_WORK=str(directory / "verify-work"), GAUNTLET_VERIFY="false")
    result = run(bench / "gauntlet.sh", "verify-agent", env=verify_env)
    expect(result.returncode == 1 and "FAILED" in result.stdout, result)
    row = last_json_line(bench / "gauntlet-results.jsonl")
    expect(row["verify"] == "FAILED", row)
    ok_env = dict(
        env, GAUNTLET_WORK=str(directory / "verify-work-ok"), GAUNTLET_VERIFY="true", GAUNTLET_RUN_ID="verify-ok-run"
    )
    result = run(bench / "gauntlet.sh", "verify-agent", env=ok_env)
    expect(result.returncode == 0 and "FAILED" not in result.stdout, result)


def check_overhead_peak_spellings(directory: Path, env: dict[str, str]) -> None:
    """A successful maxrss peak that is not a positive exact count fails the run.

    `garbage`, `-5`, `0`, and past 2**53-1 spellings read beside measured
    peaks while exiting 0; the bound itself and a padded spelling measure.
    """
    commands = directory / "bin"
    # A peak maxrss prints on a successful exit that is not a positive
    # count in the exact bound overhead.sh holds for its other counts --
    # `garbage`, `-5`, `0`, past 2**53-1 -- read beside measured peaks
    # while the run exited 0, the empty-startup shape in this column. A
    # stand-in python3 answers maxrss with each spelling and delegates
    # every other call; the bound itself and a padded spelling measure,
    # the latter stripped, as counts.counted reads a tokens field.
    executable(commands / "claude", "import sys\nprint('pong')\n")
    executable(
        commands / "hyperfine",
        "import pathlib,sys\n"
        "destination = pathlib.Path(sys.argv[sys.argv.index('--export-json') + 1])\n"
        'destination.write_text(\'{"results":[{"mean":0.001}]}\')\n',
    )
    real_python = sys.executable
    for spelling, measured, shown in (
        ("garbage", False, "-"),
        ("-5", False, "-"),
        ("0", False, "-"),
        ("000", False, "-"),
        ("+5", False, "-"),
        ("1.5", False, "-"),
        ("9007199254740993", False, "-"),
        ("9007199254740991", True, "9007199254740991"),
        ("000123", True, "123"),
    ):
        executable(
            commands / "python3",
            "import subprocess,sys\n"
            "if any('maxrss' in a for a in sys.argv[1:]):\n"
            f" print({spelling!r})\n"
            " sys.exit(0)\n"
            f"sys.exit(subprocess.run([{real_python!r}] + sys.argv[1:]).returncode)\n",
        )
        work_env = dict(env, BENCH_WORK=str(directory / "peak-spelling-work"))
        result = run(ROOT / "bench/overhead.sh", "claude", env=work_env)
        lines = result.stdout.splitlines()
        columns = lines[2].split() if len(lines) > 2 else []
        detail = (spelling, shown, measured, result)
        expect(bool(columns) and columns[2] == shown and (result.returncode == 0) == measured, detail)
    (commands / "python3").unlink()
    executable(commands / "claude", "import sys\nif '--version' in sys.argv: sys.exit(7)\nprint('pong')\n")


def check_overhead_peak_and_no_clock(directory: Path, env: dict[str, str]) -> None:
    """A `-` peak or a `no-clock` wall fails the run, not only the column.

    `bench/overhead.sh` printed `-` for a peak `bench/maxrss.py` could not
    take (it is Linux-only, so a macOS run prints `-` on every row) and
    exited 0 beside measured startup figures, and a `no-clock` row -- the
    one-shot prompt never ran to a wall time -- likewise left the exit at
    0 unless the agent list was named by hand. A caller gating on the exit
    merged both as a completed overhead bench. The rows still print; the
    exit is the measured failure `1`, or the refusal `2` for a named run
    that measured nothing, as a missing hyperfine mean already does. The
    same holds for an empty-but-successful hyperfine export and for a
    backwards clock pair, both of which printed their `-` / `no-clock`
    spelling beside measured rows while exiting 0.
    """
    commands = directory / "bin"
    check_overhead_peak_spellings(directory, env)
    executable(
        commands / "hyperfine",
        "import pathlib,sys\n"
        "destination = pathlib.Path(sys.argv[sys.argv.index('--export-json') + 1])\n"
        'destination.write_text(\'{"results":[{"mean":0.001}]}\')\n',
    )
    # This harness answers pong but `--version` exits 7, so maxrss refuses it.
    executable(
        commands / "claude",
        "import sys\nif '--version' in sys.argv: sys.exit(7)\nprint('pong')\n",
    )
    peak_env = dict(env, BENCH_WORK=str(directory / "peak-work"))
    result = run(ROOT / "bench/overhead.sh", "claude", env=peak_env)
    expect(result.returncode == 1 and "pong" not in result.stdout and result.stdout.count("-") >= 1, result)

    # A perl that is present and failing makes every monotonic reading
    # refuse (see bench/monotonic.sh): the one-shot never reaches a wall
    # time, so the row is `no-clock` and the run must not exit 0.
    executable(commands / "perl", "import sys; sys.exit(1)\n")
    clock_env = dict(env, BENCH_WORK=str(directory / "clock-work"))
    result = run(ROOT / "bench/overhead.sh", env=clock_env)
    expect(result.returncode == 1 and "no-clock" in result.stdout, result)
    result = run(ROOT / "bench/overhead.sh", "claude", env=clock_env)
    expect(result.returncode == 2 and "no-clock" in result.stdout, result)
    (commands / "perl").unlink()

    # An empty hyperfine export exits 0 with an empty startup assignment:
    # awk matched nothing and printed nothing, so the column read `-`
    # beside measured rows and the run exited 0. The same for a backwards
    # clock pair (start read after end): `no-clock` in the wall column
    # while rc and pong both pass -- neither check below fires on it.
    executable(
        commands / "hyperfine",
        "import pathlib,sys\n"
        "destination = pathlib.Path(sys.argv[sys.argv.index('--export-json') + 1])\n"
        "destination.write_text('')\n",
    )
    result = run(ROOT / "bench/overhead.sh", "claude", env=dict(env, BENCH_WORK=str(directory / "empty-startup-work")))
    expect(result.returncode == 1 and " - " in result.stdout, result)
    executable(
        commands / "hyperfine",
        "import pathlib,sys\n"
        "destination = pathlib.Path(sys.argv[sys.argv.index('--export-json') + 1])\n"
        'destination.write_text(\'{"results":[{"mean":0.001}]}\')\n',
    )
    counter = directory / "clock-counter"
    executable(
        commands / "perl",
        f"import pathlib\n"
        f"counter = pathlib.Path({str(counter)!r})\n"
        "seen = int(counter.read_text() or 0) if counter.exists() else 0\n"
        "counter.write_text(str(seen + 1))\n"
        "print(5000000000 if seen % 2 == 0 else 0)\n",
    )
    result = run(ROOT / "bench/overhead.sh", "claude", env=dict(env, BENCH_WORK=str(directory / "backwards-work")))
    expect(result.returncode == 1 and "no-clock" in result.stdout, result)
    (commands / "perl").unlink()
    counter.unlink(missing_ok=True)

    # An awk that fails only the wall conversion prints nothing for it:
    # the wall column read blank beside measured rows and the run exited
    # 0, the empty-startup shape above in the last column. The stand-in
    # delegates every other awk program to the real one, stdin included.
    executable(commands / "claude", "import sys\nprint('pong')\n")
    real_awk = shutil.which("awk")
    expect(real_awk is not None, "awk is required for the wall-conversion stand-in")
    executable(
        commands / "awk",
        "import subprocess,sys\n"
        "program = sys.argv[1] if len(sys.argv) > 1 else ''\n"
        "data = sys.stdin.read()\n"
        "if 'no-clock' in program:\n"
        "    sys.exit(3)\n"
        f"sys.exit(subprocess.run([{real_awk!r}] + sys.argv[1:], input=data, text=True).returncode)\n",
    )
    result = run(ROOT / "bench/overhead.sh", "claude", env=dict(env, BENCH_WORK=str(directory / "empty-wall-work")))
    expect(result.returncode == 1 and "no-clock" in result.stdout, result)
    (commands / "awk").unlink()

    # A discovery run with no default harness on PATH measured nothing:
    # every agent skipped, the table held only its header, and the run
    # exited 0 -- fewer results than cases, passed whole. The stand-in
    # PATH carries only the tools the skip path reaches (symlinked, so
    # their real spellings run) and no agent name at all.
    bare = directory / "bare-bin"
    bare.mkdir()
    for tool in ("python3", "dirname", "mktemp", "mkdir", "rm", "awk", "perl"):
        found = shutil.which(tool)
        if found is not None:
            (bare / tool).symlink_to(found)
        elif tool == "python3":
            raise AssertionError(f"{tool} is required for the bare-PATH stand-in")
    bare_env = dict(env, PATH=str(bare), BENCH_WORK=str(directory / "bare-work"))
    result = run(ROOT / "bench/overhead.sh", env=bare_env)
    expect(result.returncode == 2 and "no harness was measured" in result.stderr, result)
    lines = result.stdout.splitlines()
    expect(len(lines) == 2, result)


def check_gauntlet_no_clock(directory: Path, env: dict[str, str]) -> None:
    """A gauntlet row taken with no clock fails the run, it is not a pass.

    With no monotonic reading the review never ran and the row is all
    nulls, but the script continued to the next agent and exited 0, so a
    caller gating on the exit merged a run that measured nothing as a
    completed usefulness measurement. The null row is still recorded;
    the exit is the measured failure `1` (a skipped harness's `2` still
    wins when both hold).
    """
    fixture = directory / "no-clock"
    bench = fixture / "bench"
    bench.mkdir(parents=True)
    for name in ("monotonic.sh", "portable.sh", "limit.py", "rows.sh", "review_row.py", "counts.py", "gauntlet.sh"):
        (bench / name).write_bytes((ROOT / "bench" / name).read_bytes())
    commit_fixture(fixture, "Git is required for the gauntlet no-clock fixture")
    commands = directory / "bin"
    executable(commands / "gauntlet", "print('  Passed: 1')\nprint('  Failed: 0')\nprint('Tokens: 1')\n")
    executable(commands / "verify-agent", "pass\n")
    executable(commands / "perl", "import sys; sys.exit(1)\n")
    clock_env = dict(env, GAUNTLET_WORK=str(directory / "no-clock-work"))
    result = run(bench / "gauntlet.sh", "verify-agent", env=clock_env)
    expect(result.returncode == 1 and "no-clock" in result.stdout, result)
    row = last_json_line(bench / "gauntlet-results.jsonl")
    expect(row["wall_s"] is None and row["passed"] is None, row)
    (commands / "perl").unlink()


def check_gauntlet_incomplete(directory: Path, env: dict[str, str]) -> None:
    """A gauntlet log with no complete summary, or a nonzero rc, fails the run.

    bench/gauntlet.sh reads Passed/Failed/Tokens out of the log with awk and
    spells an absent field `-` (null in the row). A gauntlet that died before
    reporting, or whose summary spelling changed, used to land that null row
    beside measured ones and exit 0: a caller gating on the exit merged a
    review that reported nothing as a completed measurement. A nonzero
    gauntlet rc with a parseable summary was the same shape -- the row carried
    `rc: 7` and the run still exited 0. Both now fail the run (`1`, like a
    failed verify); the row still lands so the log's numbers stay readable.
    A backwards clock pair is the wall-time twin: `wall_s` null beside a
    complete summary must likewise not exit 0.
    """
    fixture = directory / "incomplete"
    bench = fixture / "bench"
    bench.mkdir(parents=True)
    for name in ("monotonic.sh", "portable.sh", "limit.py", "rows.sh", "review_row.py", "counts.py", "gauntlet.sh"):
        (bench / name).write_bytes((ROOT / "bench" / name).read_bytes())
    commit_fixture(fixture, "Git is required for the gauntlet incomplete fixture")
    commands = directory / "bin"
    executable(commands / "verify-agent", "pass\n")
    base_env = dict(env, GAUNTLET_WORK=str(directory / "incomplete-work"), GAUNTLET_RUN_ID="incomplete-run")

    executable(commands / "gauntlet", "print('no summary here')\n")
    result = run(bench / "gauntlet.sh", "verify-agent", env=base_env)
    expect(result.returncode == 1 and "did not report a complete" in result.stderr, result)
    row = last_json_line(bench / "gauntlet-results.jsonl")
    expect(row["passed"] is None and row["failed"] is None, row)

    executable(
        commands / "gauntlet",
        "import sys\nprint('  Passed: 1')\nprint('  Failed: 0')\nprint('Tokens: 1')\nsys.exit(7)\n",
    )
    result = run(bench / "gauntlet.sh", "verify-agent", env=dict(base_env, GAUNTLET_RUN_ID="incomplete-rc-run"))
    expect(result.returncode == 1 and "did not report a complete" in result.stderr, result)
    row = last_json_line(bench / "gauntlet-results.jsonl")
    expect(row["rc"] == 7 and row["passed"] == 1, row)

    # A backwards clock pair: start reads 5s, end reads 0, so wall_s is null
    # beside a complete summary. The control (same summary, real clock)
    # still exits 0.
    counter = directory / "gauntlet-clock-counter"
    executable(
        commands / "perl",
        f"import pathlib\n"
        f"counter = pathlib.Path({str(counter)!r})\n"
        "seen = int(counter.read_text() or 0) if counter.exists() else 0\n"
        "counter.write_text(str(seen + 1))\n"
        "print(5000000000 if seen % 2 == 0 else 0)\n",
    )
    executable(commands / "gauntlet", "print('  Passed: 1')\nprint('  Failed: 0')\nprint('Tokens: 1')\n")
    result = run(bench / "gauntlet.sh", "verify-agent", env=dict(base_env, GAUNTLET_RUN_ID="incomplete-clock-run"))
    expect(result.returncode == 1, result)
    row = last_json_line(bench / "gauntlet-results.jsonl")
    expect(row["wall_s"] is None and row["passed"] == 1, row)
    (commands / "perl").unlink()
    counter.unlink(missing_ok=True)
    result = run(bench / "gauntlet.sh", "verify-agent", env=dict(base_env, GAUNTLET_RUN_ID="incomplete-control-run"))
    expect(result.returncode == 0, result)


def check_run_bounded_rejoins() -> None:
    """A trap that returns must not orphan the child `run_bounded` waits on.

    `wait` interrupted by a trapped signal returns >128 at once. Before the
    rejoin, `run_bounded` took that for the child's status, cleared
    `child_pid`, and returned while the supervisor and its command kept
    running untracked until their bound -- and the next call overwrote
    `child_pid`, losing the first child for `stop_child` as well.
    """
    work = Path(tempfile.mkdtemp())
    log = work / "log"
    ready = work / "ready"
    # The writer writes `ready` and then waits for a `go` file, so Python
    # signals only after the outer shell has installed its trap and armed
    # `wait` (the writer is a grandchild of that shell, not of `limit.py`):
    # a fixed sleep raced trap installation, and signalling as soon as the
    # bounded child started also reached `limit.py` in the same process
    # group, whose interrupt path killed the child (`rc=137`) instead of
    # exercising `run_bounded`'s rejoin. The `go` file, written after the
    # signal, releases the writer so the bounded child's own `sleep 2`
    # still decides the status.
    script = (
        f'root="{ROOT}"\n. "$root/bench/portable.sh"\nready="{ready}"\n'
        "trap 'echo trapped' TERM\n"
        "(\n"
        "  trap '' TERM INT\n"
        '  printf ready >"$ready"\n'
        '  while [ ! -e "$ready.go" ]; do sleep 0.05; done\n'
        ") &\n"
        "run_bounded 30 \"$root\" sh -c 'sleep 2; exit 7'\n"
        'printf "rc=%s pid=[%s]\\n" "$?" "$child_pid"\n'
    )
    with log.open("w", encoding="utf-8") as handle:
        # because: this repository's own bounded-wait fixture, over a synthetic script
        process = subprocess.Popen(  # noqa: S603
            ["/bin/sh", "-c", script],
            cwd=ROOT,
            stdout=handle,
            stderr=subprocess.STDOUT,
        )
        try:
            deadline = time.monotonic() + 10
            while not ready.exists():
                expect(time.monotonic() < deadline, "run_bounded never armed its wait")
                expect(process.poll() is None, "fixture exited before arming its wait")
                time.sleep(0.01)
            process.send_signal(15)  # SIGTERM, to the waiting shell only
            Path(f"{ready}.go").write_text("", encoding="utf-8")
            process.wait(timeout=15)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
    lines = log.read_text(encoding="utf-8").strip().splitlines()
    expect(lines == ["trapped", "rc=7 pid=[]"], lines)


def assert_checks_wired(ran: list[str]) -> None:
    # A `check_*` added here and never called would sit defined and unrun
    # while the suite printed the same pass, as bench/test_limit.py and
    # test_maxrss.py already guard (and test_cli.py now does): deleting a
    # call from `check()` likewise left the defined set unchanged with
    # nothing executing it. Hold both halves by counting executions
    # through the globals every internal call resolves by name. The
    # `--workflows` gate runs only the workflow checks, so it passes the
    # names it ran and expects exactly those; the full run passes its
    # whole invocation. A helper called only from another check (the
    # rows sub-checks, `check_cache_key_inputs`) is wired, and runs once
    # via its wrapper. `check_rows_rewritten_once` and
    # `check_rows_distinct_runs_kept` run once per row variant, so a
    # second execution of those two is the fixture shape, not a repeat.
    defined = {name for name, fn in globals().items() if name.startswith("check_") and callable(fn)}
    repeated = {"check_rows_rewritten_once", "check_rows_distinct_runs_kept"}
    # One Counter pass, not a rescan per distinct name: ran.count(name)
    # per distinct check is O(len(ran) * distinct).
    counts = collections.Counter(ran)
    # The distinct names are the Counter's own keys: rebuilding the set
    # at each comparison below rescanned the whole run three more times.
    ran_set = set(counts)
    expect(
        all(count == 1 or name in repeated for name, count in counts.items()),
        f"a check ran more than once: ran={sorted(ran)}",
    )
    expect(ran_set <= defined, f"checks ran but are not defined: ran={sorted(ran_set - defined)}")
    if sys.argv[1:] == ["--workflows"]:
        expect(
            ran_set
            == {
                "check_workflows",
                "check_cache_key_inputs",
                "check_run_bounded_rejoins",
                "check_row_counts",
                "check_row_keys_and_verdicts",
                "check_overhead_grep_failed",
                "check_gauntlet_elapsed_rounding",
                "check_overhead_no_answer",
                "check_overhead_tokens_bound",
                "check_overhead_vex_xmm",
                "check_overhead_unknown_invocation",
                "check_bench_mode_refused",
                "check_numeric_edges",
            },
            f"workflow gate ran the wrong checks: ran={sorted(ran)}",
        )
    else:
        # `check_workflows` (and its `check_cache_key_inputs` helper) run
        # only under `--workflows`: the full gate above never reaches them,
        # so they are the two defined-but-not-in-this-mode names, not drift.
        expect(
            ran_set == defined - {"check_workflows", "check_cache_key_inputs"},
            f"checks defined but not wired (or wired but gone): defined={sorted(defined)} ran={sorted(ran_set)}",
        )


def check() -> None:
    _selftest_last_json_line()
    check_run_bounded_rejoins()
    check_row_counts()
    check_row_keys_and_verdicts()
    check_gauntlet_elapsed_rounding()
    check_overhead_no_answer()
    check_bench_mode_refused()
    check_numeric_edges()
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp)
        commands = directory / "bin"
        commands.mkdir()
        env = dict(os.environ, PATH=f"{commands}{os.pathsep}{os.environ['PATH']}", BENCH_WORK=str(directory / "work"))
        if sys.argv[1:] == ["--workflows"]:
            check_workflows(directory, env)
            return

        # A harness_argv name, or overhead.sh skips it before the failing call.
        executable(commands / "gemini", "import sys\nsys.exit(0 if sys.argv[1] == '--version' else 7)\n")
        executable(
            commands / "hyperfine",
            "import pathlib,sys\n"
            "destination = pathlib.Path(sys.argv[sys.argv.index('--export-json') + 1])\n"
            'destination.write_text(\'{"results":[{"mean":0.001}]}\')\n',
        )
        result = run(ROOT / "bench/overhead.sh", "gemini", env=env)
        expect(result.returncode == 1 and "fail(7)" in result.stdout, result)

        check_overhead_version_signal()
        check_overhead_scan_signal()
        check_instructions(directory, env)

        record, ceilings = check_harbor_main(directory, commands, env)

        # The three ceilings the microagent arm fixes are defaults, so an
        # operator who exported one of them gets theirs: a value written in
        # front of the command won over the environment silently, and the trial
        # ran under a ceiling nobody chose.
        check_harbor_mode(ROOT, env, commands, record)
        check_harbor_ceilings(ROOT, env, record, ceilings)
        check_harbor_jobs(ROOT, env, record)
        check_summarize(directory)
        check_sbom(directory, env)
        check_rows(directory, env)
        check_locks(directory, env)
        check_changelog_order(directory, env)
        check_python_floor(directory, env)
        check_hardening(directory)
        check_macos_floor(directory)
        check_man(directory, env)
        check_overhead_peak_and_no_clock(directory, env)
        check_gauntlet_no_clock(directory, env)
        check_gauntlet_incomplete(directory, env)
        check_gauntlet_verify_failed(directory, env)


def check_harbor_main(directory: Path, commands: Path, env: dict[str, str]) -> tuple[Path, Path]:
    record = directory / "harbor.json"
    ceilings = directory / "harbor-env.json"
    executable(
        commands / "harbor",
        "import json,os,pathlib,sys\n"
        "pathlib.Path(os.environ['RECORD']).write_text(json.dumps(sys.argv[1:]))\n"
        "pathlib.Path(os.environ['RECORD_ENV']).write_text(json.dumps({\n"
        "    name: os.environ[name]\n"
        "    for name in (\n"
        "        'MICROAGENT_AGENT_TIMEOUT_SEC',\n"
        "        'MICROAGENT_BUDGET_SECONDS',\n"
        "        'MICROAGENT_MAX_TURNS',\n"
        "    )\n"
        "    if name in os.environ\n"
        "}))\n"
        "sys.exit(int(os.environ.get('HARBOR_EXIT', '0')))\n",
    )
    executable(
        commands / "summary-python",
        "import json,os,sys\n"
        "if os.environ.get('RECORD_SUMMARY'):\n"
        "    pathlib = __import__('pathlib')\n"
        "    pathlib.Path(os.environ['RECORD_SUMMARY']).write_text(json.dumps(sys.argv[2:]))\n"
        "if sys.argv[1].endswith('summarize.py'): sys.exit(int(os.environ.get('SUMMARY_EXIT', '0')))\n"
        f"os.execv({sys.executable!r}, [{sys.executable!r}, *sys.argv[1:]])\n",
    )
    env.update(
        HARBOR=str(commands / "harbor"),
        PYTHON=str(commands / "summary-python"),
        RECORD=str(record),
        RECORD_ENV=str(ceilings),
        RECORD_SUMMARY=str(directory / "summary-argv.json"),
        PROVIDER="deepseek",
        MICROAGENT_API_KEY="synthetic-fixture",
        TASKS="fixture",
        JOBS_DIR=str(directory / "jobs"),
    )
    for url, host in (
        ("https://proxy.example.test/v1", "proxy.example.test"),
        ('https://proxy.example.test/v1?x="quoted"', "proxy.example.test"),
        ("http://[::1]:8123/v1", "::1"),
    ):
        result = run(ROOT / "bench/harbor.sh", "deepswe", "opencode", env=env, MICROAGENT_BASE_URL=url)
        expect(result.returncode == 0, result)
        argv = json.loads(record.read_text())
        expect(argv[argv.index("--allow-agent-host") + 1] == host, argv)
        config = next(value.split("=", 1)[1] for value in argv if value.startswith("opencode_config="))
        expect(json.loads(config)["provider"]["deepseek"]["options"]["baseURL"] == url, config)
        # The summary is told how many tasks this run asked for, so it can
        # refuse a job that holds fewer trial results than that: a sample
        # that shrank is a finding, not a mean over whatever landed.
        summary_argv = json.loads((directory / "summary-argv.json").read_text())
        expect(summary_argv[-1] == "1", summary_argv)
    for changes, status in (({"HARBOR_EXIT": "7"}, 7), ({"SUMMARY_EXIT": "9"}, 9)):
        result = run(
            ROOT / "bench/harbor.sh",
            "deepswe",
            "microagent",
            env=env,
            MICROAGENT_BASE_URL="https://proxy.example.test/v1",
            **changes,
        )
        expect(result.returncode == status, result)
    record.unlink()
    result = run(
        ROOT / "bench/harbor.sh",
        "deepswe",
        "microagent",
        env=env,
        MICROAGENT_BASE_URL="https://proxy.example.test:bad/v1",
    )
    expect(result.returncode == 2 and not record.exists(), result)
    expect(not list((directory / "jobs").glob(".harbor-log-*")), "Harbor output logs were left behind")
    return record, ceilings


def check_harbor_ceilings(root: Path, env: dict[str, str], record: Path, ceilings: Path) -> None:
    """A ceiling the operator exported reaches the harness run unchanged.

    The microagent arm of `bench/harbor.sh` fills in the agent timeout, the
    working budget and the turn ceiling for a benchmark, because a run without
    them inherits the adapter's own defaults and a benchmark is scored against
    the figure in `docs/benchmark.md`. They are defaults and not overrides:
    written in front of the command they beat the environment, so an operator
    who raised the turn ceiling for a trial set of their own got the script's
    number instead, and nothing said so.
    """
    names = ("MICROAGENT_AGENT_TIMEOUT_SEC", "MICROAGENT_BUDGET_SECONDS", "MICROAGENT_MAX_TURNS")
    result = run(root / "bench/harbor.sh", "deepswe", "microagent", env=env)
    expect(result.returncode == 0, result)
    chosen = json.loads(ceilings.read_text())
    for name in names:
        # A benchmark number, so this run is the one docs/benchmark.md reports.
        expect(int(chosen.get(name, "0")) > 0, f"{name} is not set by the benchmark: {chosen}")
    record.unlink(missing_ok=True)

    asked = {name: str(number) for name, number in zip(names, ("7", "300", "40"), strict=True)}
    result = run(root / "bench/harbor.sh", "deepswe", "microagent", env=env, **asked)
    expect(result.returncode == 0, result)
    given = json.loads(ceilings.read_text())
    for name, value in asked.items():
        expect(given.get(name) == value, f"{name} exported by the operator was replaced: {given}")
    record.unlink(missing_ok=True)


def check_harbor_jobs(root: Path, env: dict[str, str], record: Path) -> None:
    """The parallel-job count reaches harbor only as an exact positive count.

    `bench/harbor.sh` passes `HARBOR_JOBS` to harbor as `-n`, the number of
    trials run at a time. A count that is not a positive whole number -- `0`
    (harbor reads it as no parallelism), `00`, a word, a sign, or a spelling
    past 2**53-1 that no double reader of the rows can hold exactly -- must
    be refused at the variable rather than forwarded, where `0` disables the
    limit silently and an over-long spelling wraps in shell arithmetic.
    Leading zeros are the one tolerated spelling: `04` reaches harbor as `4`.
    This pins the count harbor actually receives, not only the refusal.
    """
    for spelling, wanted in (("1", "1"), ("04", "4"), ("4", "4"), ("9007199254740991", "9007199254740991")):
        result = run(root / "bench/harbor.sh", "deepswe", "microagent", env=env, HARBOR_JOBS=spelling)
        expect(result.returncode == 0, result)
        argv = json.loads(record.read_text())
        expect(
            argv[argv.index("-n") + 1] == wanted,
            f"HARBOR_JOBS={spelling!r} reached harbor as {argv}: wanted -n {wanted}",
        )
        record.unlink(missing_ok=True)
    for refused in ("0", "00", "-1", "+4", "four", "4.0", " 4", "4 ", "9007199254740992", "9007199254741000"):
        result = run(root / "bench/harbor.sh", "deepswe", "microagent", env=env, HARBOR_JOBS=refused)
        expect(
            result.returncode == 2
            and "HARBOR_JOBS must be a positive whole number" in result.stderr
            and not record.exists(),
            f"HARBOR_JOBS={refused!r} was not refused before harbor ran: {result}",
        )


def check_summarize(directory: Path) -> None:
    """A job holding fewer trial results than tasks asked for has no score.

    `bench/harbor.sh` asks harbor for one trial per task in its fixed sample and
    prints the summary as that sample's score. A job that stopped early, or one
    whose task ids a renamed dataset no longer carries, holds fewer trial
    results, and the mean over them is a score for the trials that landed: the
    reader sees a rate, not the size of the sample behind it. Refused, with the
    two counts named, and nothing printed for the reader to quote.
    """
    job = directory / "harbor-job"
    job.mkdir()
    # The stats agree with the two trials on disk: completed is the trial
    # count, and errored never exceeds it, so the sample refusals below are
    # the ones under test rather than a stats mismatch refusing first.
    (job / "result.json").write_text(
        json.dumps({"stats": {"n_completed_trials": 2, "n_errored_trials": 1}}), encoding="utf-8"
    )
    for index, reward in enumerate((1.0, 0.0)):
        trial = job / f"trial-{index}"
        trial.mkdir()
        (trial / "result.json").write_text(
            json.dumps({"verifier_result": {"rewards": {"reward": reward}}, "task_name": f"task-{index}"}),
            encoding="utf-8",
        )

    def summarize(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
        # because: this repository's own summarizer, over a synthetic job directory
        return subprocess.run(  # noqa: S603
            [sys.executable, str(ROOT / "integrations/harbor/summarize.py"), str(root), *args],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )

    result = summarize(job, "2")
    expect(result.returncode == 0 and "mean reward over 2 scored" in result.stdout, result)
    for asked in ("3", "4"):
        result = summarize(job, asked)
        expect(
            result.returncode == 1 and "2 trial results" in result.stderr and f"{asked} tasks" in result.stderr,
            result,
        )
        expect("mean reward" not in result.stdout, result)
    for bad in ("0", "two", "-1"):
        expect(summarize(job, bad).returncode == 2, bad)
    # An unscored trial drops out of the mean's denominator: a sample where
    # one trial errored before a verifier ran would read as the mean of the
    # rest. Refused, with both counts named and no mean printed.
    (job / "trial-0" / "result.json").write_text(json.dumps({"task_name": "task-0"}), encoding="utf-8")
    result = summarize(job, "2")
    expect(
        result.returncode == 1 and "only 1 carry a" in result.stderr and "mean reward" not in result.stdout,
        result,
    )
    # A stats record whose completed count disagrees with the trial results
    # on disk describes another job: refused, with no mean printed, rather
    # than scored over trials the record does not count.
    (job / "trial-0" / "result.json").write_text(
        json.dumps({"verifier_result": {"rewards": {"reward": 1.0}}, "task_name": "task-0"}), encoding="utf-8"
    )
    (job / "result.json").write_text(
        json.dumps({"stats": {"n_completed_trials": 3, "n_errored_trials": 1}}), encoding="utf-8"
    )
    result = summarize(job, "2")
    expect(
        result.returncode == 1 and "holds 2 trial results but" in result.stderr and "mean reward" not in result.stdout,
        result,
    )
    # A job that recorded no trial at all is an absence of a score, not a zero.
    empty = directory / "harbor-empty"
    empty.mkdir()
    (empty / "result.json").write_text(json.dumps({"stats": {}}), encoding="utf-8")
    result = summarize(empty)
    expect(result.returncode == 1 and "holds no trial result" in result.stderr, result)


def check_changelog_order(directory: Path, env: dict[str, str]) -> None:
    """The changelog history target must not depend on a GNU-only sort.

    `sort -V` is a GNU extension BSD sort has no spelling of, so the macOS
    runners this repository publishes binaries for answered it with an
    "illegal option", the version list came back empty, and the target
    reported success over a CHANGELOG it had never opened. `set -e` does
    not catch that: the pipeline is the last command of a substitution read
    as a for-list, which the shell evaluates before the loop and ignores the
    status of. A BSD-style `sort` on PATH reproduces it exactly, and a
    CHANGELOG with no released version proves the empty list is refused
    rather than passed over.
    """
    fixture = directory / "changelog"
    fixture.mkdir()
    shutil.copy2(ROOT / "Makefile", fixture / "Makefile")
    shutil.copy2(ROOT / "build.zig.zon", fixture / "build.zig.zon")
    git = shutil.which("git")
    if git is None:
        raise AssertionError("Git is required for the changelog fixture")
    # because: the Makefile reads its file lists through git, in a private temporary checkout
    subprocess.run([git, "init", "-q", str(fixture)], check=True)  # noqa: S603
    # The 0.y rule is not what this checks, so the copy carries one section
    # per shape the ordering has to get right: a double-digit minor is the
    # whole reason `sort -V` was reached for in the first place.
    (fixture / "CHANGELOG.md").write_text(
        "## [Unreleased]\n\n### Added\n\n- nothing yet\n\n"
        + "".join(
            f"## [0.{minor}.0] - 2026-01-0{index + 1}\n\n### Added\n\n- note\n\n"
            for index, minor in enumerate((1, 2, 9, 10, 11))
        ),
        encoding="utf-8",
    )
    system_sort = shutil.which("sort")
    expect(system_sort is not None, "sort is required to build the BSD stand-in")
    bsd_sort = directory / "bin" / "sort"
    bsd_sort.write_text(
        "#!/bin/sh\n"
        "# A BSD sort(1) stand-in: -V, --version-sort and --parallel have no\n"
        "# spelling there, and a flag it has no spelling for is answered the\n"
        "# way it is answered there.\n"
        'for argument in "$@"; do\n'
        '  case "$argument" in\n'
        "    -V|--version-sort|--parallel) echo 'sort: illegal option' >&2; exit 2;;\n"
        "  esac\n"
        "done\n"
        f'exec {system_sort} "$@"\n',
        encoding="utf-8",
    )
    bsd_sort.chmod(0o700)
    make = shutil.which("make")
    if make is None:
        raise AssertionError("make is required to run the changelog target")
    made = dict(env, PATH=f"{directory / 'bin'}{os.pathsep}{env['PATH']}")
    # because: this repository's own target, over a synthetic changelog in a temporary directory
    result = subprocess.run(  # noqa: S603
        [make, "--no-print-directory", "check-changelog-history"],
        cwd=fixture,
        env=made,
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    expect(result.returncode == 0, result)
    # The empty list is a finding, not a green run over nothing.
    (fixture / "CHANGELOG.md").write_text("## [Unreleased]\n\n### Added\n\n- nothing yet\n", encoding="utf-8")
    # because: this repository's own target, over a changelog the empty-list case wrote
    result = subprocess.run(  # noqa: S603
        [make, "--no-print-directory", "check-changelog-history"],
        cwd=fixture,
        env=made,
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    expect(result.returncode != 0 and "names no released version" in result.stderr, result)


def check_python_floor(directory: Path, env: dict[str, str]) -> None:
    """The floor `make test` asks of the `python3` its bench scripts run on.

    The scripts run under bare `python3`, which on a stock macOS is Apple's 3.9,
    and `bench/test_cli.py` imports `tomllib`, which arrives in 3.11: the CLI
    check used to stop on an import traceback after the whole Zig suite had run.
    The floor is read out of `ruff.toml` so it cannot drift from the line
    `lint-versions` holds the linter venv and both locks to, and the answer has
    to be a refusal naming the interpreter and the floor rather than a silent
    pass. A `python3` stand-in answers the version question for a 3.9 host
    without needing one.
    """
    fixture = directory / "python-floor"
    fixture.mkdir()
    shutil.copy2(ROOT / "Makefile", fixture / "Makefile")
    shutil.copy2(ROOT / "ruff.toml", fixture / "ruff.toml")
    make = shutil.which("make")
    if make is None:
        raise AssertionError("make is required to run the Python floor target")
    old = directory / "old-python"
    old.mkdir()
    (old / "python3").write_text(
        "#!/bin/sh\n"
        "# An interpreter below the floor, as the version check reads it.\n"
        'case "$1" in\n'
        "  --version) echo 'Python 3.9.6';;\n"
        "esac\n"
        "exit 1\n",
        encoding="utf-8",
    )
    (old / "python3").chmod(0o700)
    made = dict(env, PATH=f"{old}{os.pathsep}{env['PATH']}")

    def floor() -> subprocess.CompletedProcess[str]:
        # because: this repository's own target, over a synthetic tree in a temporary directory
        return subprocess.run(  # noqa: S603
            [make, "--no-print-directory", "python-floor"],
            cwd=fixture,
            env=made,
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )

    result = floor()
    expect(result.returncode != 0 and "3.9.6" in result.stderr and "tomllib" in result.stderr, result)

    # A ruff.toml with no target-version names no floor, and a check that read
    # nothing would pass every interpreter rather than refuse the tree.
    (fixture / "ruff.toml").write_text("# no target-version here\n", encoding="utf-8")
    result = floor()
    expect(result.returncode != 0 and "names no Python floor" in result.stderr, result)


def elf_asset(phdrs: list[tuple[int, int]], **shape: int | bool) -> bytes:
    """An ELF64 little-endian header with `phdrs` at offset 64, in test code's terms."""
    head = bytearray(64)
    head[:4] = bytes((0x7F, 0x45, 0x4C, 0x46))
    head[4] = int(shape.get("ei_class", 2))
    head[5] = int(shape.get("ei_data", 1))
    phoff = int(shape.get("phoff", 64))
    phentsize = int(shape.get("phentsize", 56))
    phnum = shape.get("phnum")
    sh_info = shape.get("sh_info")
    shentsize = int(shape.get("shentsize", 64))
    section0 = bool(shape.get("section0", True))
    unk = set(shape) - {"ei_class", "ei_data", "phoff", "phentsize", "phnum", "sh_info", "shentsize", "section0"}
    if unk:
        raise TypeError(f"elf_asset: unknown shape {sorted(unk)}")
    shoff = phoff + 56 * len(phdrs) if section0 else 0
    struct.pack_into("<Q", head, 32, phoff)
    struct.pack_into("<Q", head, 40, shoff)
    struct.pack_into("<HH", head, 54, phentsize, len(phdrs) if phnum is None else phnum)
    struct.pack_into("<H", head, 58, shentsize)
    body = b"".join(struct.pack("<IIQQQQQQ", p_type, flags, 0, 0, 0, 0, 0, 0) for p_type, flags in phdrs)
    if not section0:
        return bytes(head) + body
    section = bytearray(64)
    struct.pack_into("<I", section, 44, len(phdrs) if sh_info is None else sh_info)
    return bytes(head) + body + bytes(section)


def macho_asset(minos: tuple[int, int, int], platform: int = 1, flags: int = 0x200000) -> bytes:
    """A Mach-O 64 header with one LC_BUILD_VERSION command, in test code's terms.

    `flags` defaults to MH_PIE, as the published macOS assets carry it and
    `check-macos-floor.py` refuses a header without it; pass 0 for the
    non-PIE refusal.
    """
    if any(not 0 <= part <= 0xFF for part in minos):
        raise ValueError(f"macho_asset: version parts are bytes, got {minos}")
    word = (minos[0] << 16) | (minos[1] << 8) | minos[2]
    head = bytearray(32)
    head[:4] = bytes((0xCF, 0xFA, 0xED, 0xFE))
    struct.pack_into("<I", head, 16, 1)
    struct.pack_into("<I", head, 20, 24)
    struct.pack_into("<I", head, 24, flags)
    command = struct.pack("<IIIIII", 0x32, 24, platform, word, 0, 0)
    return bytes(head) + command


def check_macos_floor(directory: Path) -> None:
    """The macOS floor reader refuses a stamp other than the floor it is handed.

    `make check-assets` reads the LC_BUILD_VERSION stamp off each macOS asset
    because a build that ignored the version in its triple stamps the
    toolchain default instead (today macOS 15), and every older Mac then
    refuses the file at exec while the machine check passes. Without a check
    here the reader could accept any stamp -- or be bypassed by a make edit --
    and the floor would drift silently. A stand-in Mach-O names each refusal:
    a newer stamp, another platform, no such command, a truncated header, and
    a header with MH_PIE clear.
    """
    fixture = directory / "macos-floor"
    fixture.mkdir()
    cases = (
        ("floor", macho_asset((13, 0, 0)), 0),
        ("newer", macho_asset((15, 0, 0)), 1),
        ("wrong-platform", macho_asset((13, 0, 0), platform=2), 1),
        ("truncated", macho_asset((13, 0, 0))[:20], 1),
        ("non-pie", macho_asset((13, 0, 0), flags=0), 1),
    )
    for name, data, want in cases:
        asset = fixture / f"{name}.macho"
        asset.write_bytes(data)
        # because: the repository's own floor reader, over synthetic headers
        result = subprocess.run(  # noqa: S603
            [sys.executable, str(ROOT / "scripts/check-macos-floor.py"), str(asset), "13.0"],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        expect(result.returncode == want, (name, result))
    bare = fixture / "bare.macho"
    header = bytearray(macho_asset((13, 0, 0))[:32])
    struct.pack_into("<I", header, 16, 0)
    bare.write_bytes(bytes(header))
    # because: the repository's own floor reader, over a header with no commands
    result = subprocess.run(  # noqa: S603
        [sys.executable, str(ROOT / "scripts/check-macos-floor.py"), str(bare), "13.0"],
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    expect(result.returncode == 1 and "no LC_BUILD_VERSION" in result.stderr, result)


def check_hardening(directory: Path) -> None:
    """The ELF hardening reader refuses the link shapes `make check-hardening` exists to catch.

    The reader reads the assets with `python3` rather than `readelf`: a stock
    macOS carries no `readelf`, and `check-assets` is run on either published
    platform. Static libc-free Linux builds intentionally omit GNU_RELRO
    (`build.zig` sets `link_z_relro = false` for Rosetta compatibility), so a
    stand-in ELF names each refusal: no stack segment, an executable stack,
    a dynamic link, and a truncated table.
    """
    fixture = directory / "hardening"
    fixture.mkdir()
    relro = 0x6474E552
    stack = 0x6474E551
    dynamic = 2
    cases = (
        ("sound", [(relro, 4), (stack, 6)], 0),
        ("no-relro", [(stack, 6)], 0),
        ("no-stack", [(relro, 4)], 1),
        ("exec-stack", [(relro, 4), (stack, 7)], 1),
        ("dynamic", [(relro, 4), (stack, 6), (dynamic, 4)], 1),
    )
    for name, phdrs, want in cases:
        asset = fixture / f"{name}.elf"
        asset.write_bytes(elf_asset(phdrs))
        # because: the repository's own hardening reader, over synthetic headers
        result = subprocess.run(  # noqa: S603
            [sys.executable, str(ROOT / "scripts/check-hardening.py"), str(asset)],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        expect(result.returncode == want, (name, result))
    truncated = fixture / "truncated.elf"
    truncated.write_bytes(elf_asset([(relro, 4), (stack, 6)])[:70])
    # because: the repository's own hardening reader, over a truncated stand-in
    result = subprocess.run(  # noqa: S603
        [sys.executable, str(ROOT / "scripts/check-hardening.py"), str(truncated)],
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    expect(result.returncode == 1 and "truncated" in result.stderr, result)
    # The PN_XNUM escape (e_phnum == 0xFFFF, true count in section 0's
    # sh_info) and the malformed headers around it: without these the escape
    # path could be dropped and an executable stack at a high program-header
    # index would read as absent rather than refused, and a short entry size
    # or non-ELF64 header would be scanned at the wrong stride or encoding.
    pn_xnum = (
        ("pn-xnum-sound", elf_asset([(relro, 4), (stack, 6)], phnum=0xFFFF), 0),
        ("pn-xnum-exec-stack", elf_asset([(relro, 4), (stack, 7)], phnum=0xFFFF), 1),
        ("dup-stack-one-exec", elf_asset([(relro, 4), (stack, 6), (stack, 7)]), 1),
        ("pn-xnum-no-section0", elf_asset([(relro, 4), (stack, 6)], phnum=0xFFFF, section0=False), 1),
        ("pn-xnum-zero-count", elf_asset([(relro, 4), (stack, 6)], phnum=0xFFFF, sh_info=0), 1),
        ("pn-xnum-short-section", elf_asset([(relro, 4), (stack, 6)], phnum=0xFFFF, shentsize=32), 1),
        ("short-phentsize", elf_asset([(relro, 4), (stack, 6)], phentsize=8), 1),
        # A wider stride misaligns every entry after the first: a benign
        # 64-byte-stride read over this 56-stride table never sees the
        # second entry, so an executable stack there read as absent.
        ("wide-phentsize", elf_asset([(relro, 4), (stack, 6)], phentsize=64), 1),
        ("wide-phentsize-exec", elf_asset([(relro, 4), (stack, 7)], phentsize=64), 1),
        ("elf32", elf_asset([(relro, 4), (stack, 6)], ei_class=1), 1),
        ("big-endian", elf_asset([(relro, 4), (stack, 6)], ei_data=2), 1),
        ("no-phoff", elf_asset([(relro, 4), (stack, 6)], phoff=0), 1),
    )
    for name, data, want in pn_xnum:
        asset = fixture / f"{name}.elf"
        asset.write_bytes(data)
        # because: the repository's own hardening reader, over a PN_XNUM-escape stand-in
        result = subprocess.run(  # noqa: S603
            [sys.executable, str(ROOT / "scripts/check-hardening.py"), str(asset)],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        expect(result.returncode == want, (name, result))


def check_man(directory: Path, env: dict[str, str]) -> None:
    """The man page check refuses a binary that cannot answer --help.

    Its flag loop reads `--help` through command substitutions, which mask a
    failing binary's exit status: a binary that exits 1 listing nothing left
    the loop over no flags and the target passed. The target now asks both
    help commands to succeed namedly first, and refuses an empty flag list,
    so a failing or silent binary is a red gate rather than a green one over
    nothing. A stand-in exits 1 with no output, the case that masked.
    """
    fixture = directory / "man-check"
    fixture.mkdir()
    shutil.copy2(ROOT / "Makefile", fixture / "Makefile")
    shutil.copy2(ROOT / "build.zig.zon", fixture / "build.zig.zon")
    shutil.copy2(ROOT / "CHANGELOG.md", fixture / "CHANGELOG.md")
    # Makefile reads the Python floor out of ruff.toml at parse time; without
    # it the fixture's make parse already emits errors unrelated to the target.
    shutil.copy2(ROOT / "ruff.toml", fixture / "ruff.toml")
    (fixture / "docs").mkdir()
    shutil.copy2(ROOT / "docs/microagent.1", fixture / "docs/microagent.1")
    make = shutil.which("make")
    if make is None:
        raise AssertionError("make is required to run the man page target")
    failing = directory / "failing-microagent"
    failing.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
    failing.chmod(0o700)
    # `-o build` skips the `build` prerequisite (which would invoke zig over a
    # fixture with no build.zig and fail before `--help` is ever asked: the
    # previous form passed on that build failure alone, never reaching the
    # masking the docstring names), and `ZIG=/bin/true` keeps any other parse-
    # time compiler probe inert. The failure must then name `check-man`
    # itself, at the `--help` line, not `build`.
    # because: this repository's own target, over a synthetic tree in a temporary directory
    result = subprocess.run(  # noqa: S603
        [make, "--no-print-directory", "check-man", f"BIN={failing}", "-o", "build"],
        cwd=fixture,
        env=dict(env, ZIG="/bin/true"),
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    expect(result.returncode != 0, result)
    expect(re.search(r"\[(?:Makefile:\d+: )?check-man\]", result.stderr) is not None, result.stderr)
    expect(
        re.search(r"\[(?:Makefile:\d+: )?build\]", result.stderr) is None and "no build.zig" not in result.stderr,
        result.stderr,
    )


def check_locks(directory: Path, env: dict[str, str]) -> None:
    manifest = directory / "manifest.txt"
    lock = directory / "lock.txt"
    # A requirement the manifest does not pin to one exact version, and the
    # lock that resolves it, which is what the range's install-time resolution
    # writes. A range reads the same three answers as an exact pin from the
    # checks already here, so only the exactness rule can refuse it: `>=`
    # resolves to the newest release the index offers at install time, so the
    # hash the lock carries and the version the gate checked are the pair a run
    # installs on the next machine that no reviewed artifact describes.
    lock.write_text(f"ruff==0.16.4 \\\n    --hash=sha256:{'a' * 64}\n    # via -r {manifest}\n", encoding="utf-8")
    for requirement in (
        "ruff>=0.16.4",
        "ruff~=0.16.4",
        "ruff!=0.16.4",
        "ruff==0.16.*",
        "ruff",
        "ruff==0.16.4 ; sys_platform == 'linux' ",
    ):
        manifest.write_text(requirement + "\n", encoding="utf-8")
        result = run(ROOT / "scripts/lint-lock.sh", str(manifest), str(lock), env=env)
        expect(result.returncode != 0 and "does not pin every requirement" in result.stderr, result)
    # The comment header is not a requirement, so a manifest that names a pin in
    # its prose and pins one package exactly is accepted: the rule asks what the
    # manifest requires, not what it says.
    manifest.write_text("# ruff>=0.16.4 is what an earlier tree asked for\nruff==0.16.4\n", encoding="utf-8")
    result = run(ROOT / "scripts/lint-lock.sh", str(manifest), str(lock), env=env)
    expect(result.returncode == 0, result)

    manifest.write_text("ruff==0.16.4\n", encoding="utf-8")
    for version, hashes, passed in (
        ("0.16.4", ["a" * 64], True),
        ("0.16.4", ["A" * 64, "b" * 64], True),
        ("0.16+4", ["a" * 64], False),
        ("0.16.40", ["a" * 64], False),
        ("0.16.4", [], False),
        ("0.16.4", [""], False),
        ("0.16.4", ["a" * 63], False),
        ("0.16.4", ["a" * 65], False),
        ("0.16.4", ["z" * 64], False),
        ("0.16.4", ["a" * 64, "garbage"], False),
    ):
        lock.write_text(
            f"ruff=={version} \\\n"
            + "".join(f"    --hash=sha256:{digest} \\\n" for digest in hashes)
            + f"    # via -r {manifest}\n",
            encoding="utf-8",
        )
        result = run(ROOT / "scripts/lint-lock.sh", str(manifest), str(lock), env=env)
        expect((result.returncode == 0) == passed, result)
    for pin, entry in (("Ruff==0.16.4", "ruff==0.16.4"), ("Foo__Bar==1.0", "foo-bar==1.0")):
        manifest.write_text(pin + "\n", encoding="utf-8")
        for suffix in ("", ".old"):
            lock.write_text(
                f"{entry} \\\n    --hash=sha256:{'a' * 64}\n    # via -r {manifest}{suffix}\n", encoding="utf-8"
            )
            result = run(ROOT / "scripts/lint-lock.sh", str(manifest), str(lock), env=env)
            expect((result.returncode == 0) == (not suffix), result)


def check_workflows(directory: Path, env: dict[str, str]) -> None:
    # The workflow-level invariants lint-actions.sh enforces, so a fixture built
    # to test one rule is not refused by one of the others: every fixture built
    # to test something else carries a permissions block, a concurrency group
    # and a timeout. The block at the end of this function takes exactly one
    # invariant out of a fixture at a time, which is what those two lines are
    # for.
    header = "permissions:\n  contents: read\nconcurrency:\n  group: ci-${{ github.ref }}\n  cancel-in-progress: true\n"
    job = "  lint:\n    runs-on: ubuntu-24.04\n    timeout-minutes: 5\n    steps:\n"
    workflow = directory / "workflow.yml"
    composite = directory / "action.yml"
    record = directory / "shell-bodies.json"
    checker = directory / "bin/shellcheck"
    # The fake records only its first call: lint-ci-shell.sh calls the checker
    # again through lint-shell-stale.sh, over a find-ordered copy list, and
    # that second call would overwrite the bodies in an order no reader owns.
    executable(
        checker,
        "import json,os,pathlib,sys\n"
        "paths = [arg for arg in sys.argv[1:] if arg.endswith('.sh')]\n"
        "record = pathlib.Path(os.environ['SHELL_BODIES'])\n"
        "if record.exists() and record.read_text(encoding='utf-8') != '':\n"
        "    sys.exit(0)\n"
        "bodies = [pathlib.Path(arg).read_text(encoding='utf-8') for arg in paths]\n"
        "record.write_text(json.dumps(bodies), encoding='utf-8')\n",
    )
    values = (
        ("'printf \"%s\\n\" ok'", 'printf "%s\\n" ok'),
        ('"printf \\"%s\\\\n\\" ok"', 'printf "%s\\n" ok'),
        ("|+\n          echo ok\n", "echo ok\n\n"),
        ("|2-\n          echo ok", "echo ok"),
        (">-\n          printf '%s\\n'\n          ok", "printf '%s\\n' ok"),
        ("|\n          cat <<EOF\n          run: hello\n          EOF", "cat <<EOF\nrun: hello\nEOF\n"),
        ("|\n\n          echo ok", "\necho ok\n"),
        ("echo \"${{ format('{0}', 'ok') }}\"", 'echo "$github_expr"'),
        ("echo \"${{ 'it''s }} quoted' }}\"", 'echo "$github_expr"'),
        (
            "|-\n          echo \"${{\n            format('{0}', 'ok')\n          }}\"\n          echo ok",
            'echo "$github_expr\\\n\\\n"\necho ok',
        ),
        (
            (
                '|-\n          case "${{ runner.os }}-${{ runner.arch }}" in\n'
                "            Linux-X64) echo ok ;;\n          esac"
            ),
            'case "$github_expr-$github_expr" in\n  Linux-X64) echo ok ;;\nesac',
        ),
        ("echo ${{ runner.os }}", 'echo "$github_expr"'),
        ("echo '${{ runner.os }}'", "echo 'github_expr'"),
    )
    workflow.write_text(
        header + "jobs:\n" + job + "".join(f"      - run: {scalar}\n" for scalar, _ in values), encoding="utf-8"
    )
    composite.write_text(
        "runs:\n  using: composite\n  steps:\n    - run: echo action\n      shell: bash\n", encoding="utf-8"
    )
    try:
        result = run(
            ROOT / "scripts/lint-ci-shell.sh", str(workflow), str(composite), env=env, SHELL_BODIES=str(record)
        )
        expect(result.returncode == 0, result)
        bodies = json.loads(record.read_text(encoding="utf-8"))
        expect(len(bodies) == len(values) + 1, bodies)
        for body, expected in zip(bodies, [*(value for _, value in values), "echo action"], strict=True):
            expect(body.endswith(expected + "\n"), body)
    finally:
        checker.unlink()
    # Use the actual checker for diagnostics and original source locations.
    for scalar, line in (
        ("'echo \"$missing\"'", 4),
        ('|+\n          echo "$missing"', 5),
        (
            "|-\n          echo \"${{\n            format('{0}', 'ok')\n          }}\"\n          echo \"$missing\"",
            8,
        ),
    ):
        workflow.write_text(header + "jobs:\n" + job + f"      - run: {scalar}\n", encoding="utf-8")
        result = run(ROOT / "scripts/lint-ci-shell.sh", str(workflow), env=env)
        expect(result.returncode != 0 and "SC2154" in result.stdout, result)
        expect(f"In {workflow} line {line + header.count(chr(10)) + 2}:" in result.stdout, result)
    for ref, passed in (
        ("'owner/action@" + "a" * 40 + "' # v7.0.1", True),
        ("./.github/actions/local", True),
        ("owner/action@v7", False),
        ("owner/action@" + "a" * 40 + " # v", False),
    ):
        workflow.write_text(
            header + "jobs:\n" + job + f"      - uses: {ref}\n"
            "      - run: |\n          cat <<EOF\n          - uses: fake/action@v1\n          EOF\n",
            encoding="utf-8",
        )
        result = run(ROOT / "scripts/lint-actions.sh", str(workflow), env=env)
        expect((result.returncode == 0) == passed, result)
    pin = "owner/action@" + "a" * 40
    for prefix, indent in (
        (header + "jobs:\n" + job + "      - uses: ", "          "),
        (header + "jobs:\n  lint:\n    timeout-minutes: 5\n    uses: ", "      "),
        ("runs:\n  using: composite\n  steps:\n    - uses: ", "        "),
    ):
        for ref, passed in (
            (pin, True),
            ("owner/action@v7", False),
            (f">-\n{indent}{pin}", True),
            (f"|-\n{indent}{pin}", True),
            (f">- # v\n{indent}{pin}", False),
        ):
            workflow.write_text(prefix + ref + "\n", encoding="utf-8")
            result = run(ROOT / "scripts/lint-actions.sh", str(workflow), env=env)
            expect((result.returncode == 0) == passed, result)
            expect("Traceback" not in result.stderr, result)
    workflow.write_text(
        header + "jobs:\n" + job + f"      - uses: >-\n          {pin}\n      - run: echo ok # v\n",
        encoding="utf-8",
    )
    result = run(ROOT / "scripts/lint-actions.sh", str(workflow), env=env)
    expect(result.returncode == 0, result)
    workflow.write_text("jobs: [\n", encoding="utf-8")
    result = run(ROOT / "scripts/lint-ci-shell.sh", str(workflow), env=env)
    expect(result.returncode != 0 and str(workflow) in result.stderr, result)

    # The runner semantics lint-ci-shell.sh cannot see, one at a time: each
    # fixture below is the whole invariants-carrying workflow with exactly one
    # of them taken out, and each is refused for the reason it names.
    for name, body, said in (
        (
            "no concurrency group",
            "permissions:\n  contents: read\njobs:\n" + job + "      - run: echo ok\n",
            "concurrency:",
        ),
        (
            "no permissions",
            "jobs:\n" + job + "      - run: echo ok\n",
            "permissions:",
        ),
        (
            "no ceiling",
            "jobs:\n  lint:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo ok\n",
            "timeout-minutes",
        ),
        (
            "a zero ceiling",
            "jobs:\n  lint:\n    runs-on: ubuntu-24.04\n    timeout-minutes: 0\n    steps:\n      - run: echo ok\n",
            "timeout-minutes",
        ),
        (
            "a negative ceiling",
            "jobs:\n  lint:\n    runs-on: ubuntu-24.04\n    timeout-minutes: -5\n    steps:\n      - run: echo ok\n",
            "timeout-minutes",
        ),
        (
            "a fractional ceiling",
            "jobs:\n  lint:\n    runs-on: ubuntu-24.04\n    timeout-minutes: 1.5\n    steps:\n      - run: echo ok\n",
            "timeout-minutes",
        ),
        (
            "write-all at the workflow",
            "permissions: write-all\nconcurrency:\n  group: g\n" + "jobs:\n" + job + "      - run: echo ok\n",
            "write-all",
        ),
        (
            "write-all in a job",
            (
                "permissions:\n  contents: read\nconcurrency:\n  group: g\n"
                "jobs:\n  lint:\n    runs-on: ubuntu-24.04\n    timeout-minutes: 5\n"
                "    permissions: write-all\n    steps:\n      - run: echo ok\n"
            ),
            "write-all",
        ),
        (
            "empty permissions at the workflow",
            "permissions:\nconcurrency:\n  group: g\njobs:\n" + job + "      - run: echo ok\n",
            "write-all",
        ),
        (
            "empty permissions in a job",
            (
                "permissions:\n  contents: read\nconcurrency:\n  group: g\n"
                "jobs:\n  lint:\n    runs-on: ubuntu-24.04\n    timeout-minutes: 5\n"
                "    permissions:\n    steps:\n      - run: echo ok\n"
            ),
            "write-all",
        ),
        (
            "a checkout that keeps its credentials",
            header + "jobs:\n" + job + "      - uses: actions/checkout@" + "a" * 40 + " # v7.0.1\n",
            "persist-credentials",
        ),
        (
            "a subpath checkout that keeps its credentials",
            header + "jobs:\n" + job + "      - uses: actions/checkout/foo@" + "a" * 40 + " # v7.0.1\n",
            "persist-credentials",
        ),
        (
            "a composite step with no shell",
            "runs:\n  using: composite\n  steps:\n    - run: echo ok\n",
            "no shell:",
        ),
        (
            "a floating runner label",
            (
                "permissions:\n  contents: read\nconcurrency:\n  group: g\n"
                "jobs:\n  lint:\n    runs-on: ubuntu-latest\n    timeout-minutes: 5\n    steps:\n      - run: echo ok\n"
            ),
            "floating label",
        ),
        (
            "a floating runner label in a matrix row",
            (
                "permissions:\n  contents: read\nconcurrency:\n  group: g\n"
                "jobs:\n  lint:\n    runs-on: ${{ matrix.os }}\n    timeout-minutes: 5\n"
                "    strategy:\n      matrix:\n        include:\n          - os: ubuntu-latest\n"
                "    steps:\n      - run: echo ok\n"
            ),
            "floating label",
        ),
        (
            "a composite checkout that keeps its credentials",
            "runs:\n  using: composite\n  steps:\n    - uses: actions/checkout@" + "a" * 40 + " # v7.0.1\n",
            "persist-credentials",
        ),
        (
            "an event interpolated into a run body",
            header + "jobs:\n" + job + '      - run: echo "${{ github.event.issue.title }}"\n',
            "attacker-writable",
        ),
        (
            "a head ref interpolated into a composite run body",
            "runs:\n  using: composite\n  steps:\n    - run: echo ${{ github.head_ref }}\n      shell: bash\n",
            "attacker-writable",
        ),
    ):
        workflow.write_text(body, encoding="utf-8")
        result = run(ROOT / "scripts/lint-actions.sh", str(workflow), env=env)
        expect(result.returncode != 0 and said in result.stderr, f"{name}: {result}")
        expect("Traceback" not in result.stderr, f"{name}: {result}")

    # The spellings the two rules above leave alone: a value the workflow
    # file itself declares, and the same untrusted text arriving through an
    # env: block the script reads quoted.
    for body in (
        header + "jobs:\n" + job + "      - run: make check-asset-run TARGET=${{ matrix.release_target }}\n",
        header + "jobs:\n" + job + "      - run: echo ${{ runner.os }}\n",
        header + "jobs:\n" + job + '      - env:\n          X: ${{ github.head_ref }}\n        run: echo "$X"\n',
        "runs:\n  using: composite\n  steps:\n"
        "    - uses: actions/checkout@" + "a" * 40 + " # v7.0.1\n"
        "      with:\n        persist-credentials: false\n",
    ):
        workflow.write_text(body, encoding="utf-8")
        result = run(ROOT / "scripts/lint-actions.sh", str(workflow), env=env)
        expect(result.returncode == 0, result)

    # The workflow the gate accepts is the one the tree ships: every file
    # `make lint-ci` hands the checker passes, and a rule that fired on one of
    # them would be a rule the gate itself cannot satisfy.
    for name in ("ci.yml", "release.yml"):
        result = run(
            ROOT / "scripts/lint-actions.sh",
            str(ROOT / ".github/workflows" / name),
            env=env,
        )
        expect(result.returncode == 0, f"{name}: {result}")
    for name in ("setup-zig", "setup-linters"):
        result = run(
            ROOT / "scripts/lint-actions.sh",
            str(ROOT / ".github/actions" / name / "action.yml"),
            env=env,
        )
        expect(result.returncode == 0, f"{name}: {result}")

    check_cache_key_inputs()


def check_cache_key_inputs() -> None:
    # The project cache key hashes what the build reads and where its run
    # steps declare their inputs. Complete by file or a stale restore wins
    # a push: but the hash list in setup-zig and the input list in build.zig
    # live in different forms, and a path added to one and not the other
    # turns every push touching it into a miss the same way, so the two
    # must agree. The non-src members are the five fixed inputs build.zig
    # names by addFileInput (plus the config it embeds, which is among
    # them), and src/** covers every src/*.zig file the directory walk
    # names, including one no fixed list has caught up with yet; the two
    # spellings are checked against their source lists rather than
    # restated a third time.
    setup_zig = (ROOT / ".github/actions/setup-zig/action.yml").read_text(encoding="utf-8")
    hash_list = setup_zig.split("hashFiles(", 1)[1].split(")", 1)[0]
    hashed = set(re.findall(r"'([^']+)'", hash_list))
    build_zig = (ROOT / "build.zig").read_text(encoding="utf-8")
    fixed = re.search(r"const fixed_inputs = \[_\]\[\]const u8\{(.*?)\};", build_zig, re.DOTALL)
    if fixed is None:
        raise AssertionError("build.zig no longer names its fixed test inputs in a fixed_inputs list")
    build_inputs = {p for p in re.findall(r'"([^"]+)"', fixed.group(1)) if not p.startswith("src/")}
    expect(
        {"docs/usage.md", "docs/microagent.1", "config.example.toml"} <= hashed,
        f"the cache key no longer hashes the embedded config and two tracked docs: {sorted(hashed)}",
    )
    expect(
        "src/**" in hashed,
        "the cache key no longer hashes src/**, so a new module under src/ would restore a stale "
        f"cache: {sorted(hashed)}",
    )
    expect(
        hashed <= build_inputs | {"build.zig", "build.zig.zon", "src/**"},
        "the cache key hashes a path no build input names, so it buys misses with no coverage: "
        f"{sorted(hashed - build_inputs - {'build.zig', 'build.zig.zon', 'src/**'})}",
    )
    expect(
        build_inputs <= hashed,
        "a build input is not hashed by the cache key, so a push touching only it restores the previous "
        f"commit's cache as an exact hit: {sorted(build_inputs - hashed)}",
    )


def check_instructions(directory: Path, env: dict[str, str]) -> None:
    commands = directory / "bin"
    # Isolate the instruction script's cached build options; its fake
    # compiler emits the same test-count/status interface as a Zig test.
    fixture = directory / "checkout"
    (fixture / "bench").mkdir(parents=True)
    (fixture / ".zig-cache/c/options").mkdir(parents=True)
    (fixture / "build.zig.zon").write_text('.version = "1.2.3",\n')
    (fixture / "config.example.toml").write_text("# config\n")
    (fixture / ".zig-cache/c/options/options.zig").write_text(
        'pub const version: []const u8 = "1.2.3";\npub const config_template: []const u8 = "# config\\n";\n'
    )
    instructions = fixture / "bench/instructions.sh"
    instructions.write_bytes((ROOT / "bench/instructions.sh").read_bytes())
    (fixture / "bench/instructions.baseline").write_bytes((ROOT / "bench/instructions.baseline").read_bytes())
    executable(
        commands / "zig",
        "import os,pathlib,sys\n"
        f"if sys.argv[1] == 'env': print('.lib_dir = \"{fixture}\",'); sys.exit(0)\n"
        "args = sys.argv[1:]\n"
        # The shipped ISA level is the claim instructions.sh measures at:
        # release builds name only -Dtarget= with no -Dcpu= (baseline), while
        # a bare zig test resolves to the host native CPU. A build without
        # -mcpu=baseline would measure/compare at the wrong level and still
        # pass a stand-in that ignored argv, so refuse it here. Exactly one
        # -mcpu, and it baseline: a second -mcpu=native after it would win
        # in zig and measure at the native level while this checked only
        # that baseline appeared somewhere in argv. Both spellings zig
        # takes (`-mcpu=baseline` and `-mcpu baseline`), read in order:
        # the joined-only list missed the space form entirely, so a
        # `-mcpu baseline -mcpu=native` pair read as one wrong entry to
        # refuse for the spelling, and a duplicate `-mcpu=baseline`
        # passed while naming a second claimant the real zig resolves
        # last-wins.
        "mcpu = [\n"
        "    a.split('=', 1)[1] if a.startswith('-mcpu=') else args[i + 1]\n"
        "    for i, a in enumerate(args)\n"
        "    if a == '-mcpu' or a.startswith('-mcpu=')\n"
        "]\n"
        "if mcpu != ['baseline']:\n"
        "    print(f'fake zig: expected exactly one baseline -mcpu, got {mcpu}', file=sys.stderr); sys.exit(9)\n"
        # The optimize mode is half the level too: bench/instructions.baseline
        # is recorded at -OReleaseFast (its header, and docs/performance.md:
        # ReleaseSmall retires about 1.3x as many), so a build at any other
        # -O* would be compared against that snapshot at a different mode
        # while a stand-in checking only -mcpu still passed. Exactly one
        # -OReleaseFast, as with -mcpu above: a second -O after it wins in zig.
        # Read like -mcpu (both `-OReleaseFast` and `-O ReleaseFast`), for
        # the same reason: a bare `-O` took the next word as its mode, so
        # a lone `-O` passed the joined check as an optimize flag it
        # never was, and a duplicate `-OReleaseFast` passed while zig
        # resolved the pair last-wins to whatever followed.
        "opt = [\n"
        "    a[2:] if a.startswith('-O') and a != '-O' else args[i + 1]\n"
        "    for i, a in enumerate(args)\n"
        "    if a == '-O' or (a.startswith('-O') and a != '-o')\n"
        "]\n"
        "if opt != ['ReleaseFast']:\n"
        "    print(f'fake zig: expected exactly one -OReleaseFast, got {opt}', file=sys.stderr); sys.exit(9)\n"
        "output = pathlib.Path(next(a.split('=', 1)[1] for a in args if a.startswith('-femit-bin=')))\n"
        "count = 1 if args[args.index('--test-filter') + 1] == 'zzzz_no_such_test' else 2\n"
        "code = os.environ.get('TEST_EXIT', '0') if count == 2 else '0'\n"
        "line = '' if os.environ.get('NO_COUNT') else f'All {count} tests passed.'\n"
        'output.write_text(f\'#!/bin/sh\\nprintf \\"%s\\\\n\\" \\"{line}\\"\\nexit {code}\\n\')\n'
        "output.chmod(0o700)\n",
    )
    executable(
        commands / "perf",
        "import os,pathlib,sys\n"
        # Both events in one invocation, beside any thread-inheritance flag:
        # instructions.sh reads cycles beside instructions from the same log
        # (a candidate retiring fewer, slower instructions must not read as
        # IMPROVED), and perf stat counts every thread of the test binary
        # only while inheritance is on -- its default, which an explicit
        # --no-inherit would turn off and make moved work read as a cut.
        # Refuse any other argv here, as the fake zig refuses a wrong -mcpu:
        # a stand-in reading only sys.argv[-1] passed a perf line that had
        # dropped cycles or inheritance without either being noticed.
        "if len(sys.argv) != 5 or sys.argv[1:4] != ['stat', '-e', 'instructions:u,cycles:u']:\n"
        "    print('fake perf: bad argv', sys.argv[1:], file=sys.stderr); sys.exit(9)\n"
        "count = 20000 if 'All 2' in pathlib.Path(sys.argv[-1]).read_text() else 10000\n"
        "if count == 20000 and os.environ.get('LOW_COUNT'): count = 9999\n"
        # A counter the kernel could not schedule for the whole run: perf prints
        # the share it covered beside the count, and the count is then a scaled
        # estimate rather than what the path retired.
        "percent = os.environ.get('PERF_PERCENT')\n"
        # State outside the script, because bench/instructions.sh redirects each
        # perf invocation to the same log: this is the only way a stand-in can
        # answer differently on the second and third sample of one row. Keyed on
        # the test binary's own text, so a row's samples are numbered within it.
        "calls = pathlib.Path(os.environ['PERF_CALLS']) if os.environ.get('PERF_CALLS') else None\n"
        "step = 0\n"
        "if calls is not None:\n"
        "    key = pathlib.Path(sys.argv[-1]).read_text().replace('\\n', ' ')\n"
        "    seen = calls.read_text().splitlines() if calls.exists() else []\n"
        "    step = sum(1 for line in seen if line == key) * int(os.environ.get('PERF_STEP', '0'))\n"
        "    calls.write_text(''.join(f'{line}\\n' for line in [*seen, key]))\n"
        "line = f'{count + step} instructions'\n"
        "print(line + (f'  ( {percent}% )' if percent else ''), file=sys.stderr)\n"
        "sys.exit(int(os.environ.get('PERF_EXIT', '0')))\n",
    )
    env.update(ZIG=str(commands / "zig"), RUNS="2", TOLERANCE="10")
    result = run(instructions, env=env)
    expect(result.returncode == 0, result)
    for changes in (
        {"TEST_EXIT": "7"},
        {"PERF_EXIT": "7"},
        {"NO_COUNT": "1"},
        {"RUNS": "0"},
        {"RUNS": "invalid"},
        {"TOLERANCE": "-1"},
    ):
        result = run(instructions, env=env, **changes)
        expect(result.returncode == 2, result)
    result = run(instructions, "--check", env=env, TOLERANCE=str(sys.maxsize))
    expect(result.returncode == 0, result)
    result = run(instructions, "--check", env=env, LOW_COUNT="1")
    expect(result.returncode == 2, result)
    # A counter enabled for half the run reports a scaled estimate, and a row
    # judged on it is a verdict about the other events rather than about the
    # code: refused, not compared.
    result = run(instructions, "--check", env=env, PERF_PERCENT="49.86")
    expect(result.returncode == 2 and "enabled for only 49.86%" in result.stderr, result)
    # A row whose own repeats move by more than its band has no verdict to
    # give, whatever its median says. The compaction row is one unit, so 5,000
    # instructions between samples is about 20% of its per-unit figure: past the
    # 10% band.
    result = run(
        instructions,
        "--check",
        env=env,
        RUNS="3",
        PERF_CALLS=str(directory / "perf-calls-noisy"),
        PERF_STEP="5000",
    )
    expect(result.returncode == 2 and "no verdict to give" in result.stderr, result)
    # The same repeats one instruction apart are a run that repeated: the row is
    # judged (and here reports a stale baseline, because the stand-in's counts
    # are its own) rather than refused for its spread.
    result = run(
        instructions,
        "--check",
        env=env,
        RUNS="3",
        PERF_CALLS=str(directory / "perf-calls-quiet"),
        PERF_STEP="1",
    )
    expect("no verdict to give" not in result.stderr, result)
    baseline = fixture / "bench/instructions.baseline"
    original_baseline = baseline.read_bytes()
    try:
        # A path the baseline records that no row measures is a guard that left
        # with the row that carried it: the per-row comparison looks only at
        # the names it measured, so the gate guarded one path fewer and still
        # exited 0. The other direction is refused now.
        baseline.write_bytes(original_baseline + b"a row that no longer exists\t1234\n")
        result = run(instructions, "--check", env=env, TOLERANCE=str(sys.maxsize))
        expect(
            result.returncode == 2 and "records a row that no longer exists" in result.stderr,
            result,
        )
        baseline.write_bytes(original_baseline)
        baseline.unlink()
        result = run(instructions, "--check", env=env)
        expect(result.returncode == 2, result)
    finally:
        baseline.write_bytes(original_baseline)


def check_sbom(directory: Path, env: dict[str, str]) -> None:
    commands = directory / "bin"
    # A hash command can print a plausible digest and still fail. Both
    # status and digest shape matter, and a failure preserves the old SBOM.
    hash_body = (
        "import hashlib,os,pathlib,sys\n"
        "name = pathlib.Path(sys.argv[0]).name\n"
        "data = pathlib.Path(sys.argv[1]).read_bytes() if len(sys.argv) > 1 else sys.stdin.buffer.read()\n"
        "value = getattr(hashlib, name)(data).hexdigest()\n"
        "mode = os.environ.get('HASH_MODE', 'good') if os.environ.get('HASH_NAME') == name else 'good'\n"
        "if mode != 'empty': print(('x' if mode == 'invalid' else value) + '  -')\n"
        "sys.exit(7 if mode == 'fail' else 0)\n"
    )
    for name in ("sha1", "sha256"):
        executable(commands / name, hash_body)
    dist = directory / "dist"
    dist.mkdir()
    content = b"synthetic release asset"
    (dist / "microagent-v0.10.1-x86_64-linux-musl").write_bytes(content)
    env.update(
        SHA1_CMD=str(commands / "sha1"),
        SHA256_CMD=str(commands / "sha256"),
        SOURCE_DATE_EPOCH="1720000000",
        ZIG_VERSION="0.16.0",
    )
    result = run(ROOT / "scripts/sbom.sh", str(dist), "lint-requirements.txt", env=env)
    expect(result.returncode == 0, result)
    report = dist / "microagent-v0.10.1.spdx.json"
    original = report.read_bytes()
    parsed = json.loads(original)
    # because: SPDX package verification mandates SHA1; this is a format check, not authentication
    expected = hashlib.sha1(hashlib.sha1(content).hexdigest().encode()).hexdigest()  # noqa: S324
    expect(parsed["packages"][0]["packageVerificationCode"]["packageVerificationCodeValue"] == expected, parsed)
    expect(parsed["files"][0]["checksums"][0]["checksumValue"] == hashlib.sha256(content).hexdigest(), parsed)
    # The compiler is the one input to these assets that nothing else records,
    # so an inventory that dropped it describes binaries nobody can rebuild.
    expect("Tool: zig 0.16.0" in parsed["creationInfo"]["creators"], parsed)
    # An empty or unreadable toolchain fails rather than writing a document that
    # names none: a Creator list with no compiler in it is no record of anything.
    for bad in ("", "not-a-version"):
        result = run(ROOT / "scripts/sbom.sh", str(dist), "lint-requirements.txt", env=env, ZIG_VERSION=bad)
        expect(result.returncode != 0 and report.read_bytes() == original, result)
    for name in ("sha1", "sha256"):
        for mode in ("fail", "empty", "invalid"):
            result = run(
                ROOT / "scripts/sbom.sh", str(dist), "lint-requirements.txt", env=env, HASH_NAME=name, HASH_MODE=mode
            )
            expect(result.returncode != 0 and report.read_bytes() == original, result)


def check_rows(directory: Path, env: dict[str, str]) -> None:
    fixture = directory / "rows"
    bench = fixture / "bench"
    task = bench / "tasks/fixture"
    task.mkdir(parents=True)
    for name in (
        "run.sh",
        "gauntlet.sh",
        "overhead.sh",
        "monotonic.sh",
        "portable.sh",
        "rows.sh",
        "limit.py",
        "row.py",
        "review_row.py",
        "counts.py",
    ):
        (bench / name).write_bytes((ROOT / "bench" / name).read_bytes())
    (task / "setup.sh").write_text("printf '%s\\n' fixture > answer.txt\n")
    (task / "check.sh").write_text("exit 0\n")
    (task / "prompt.txt").write_text("Synthetic fixture\n")
    commit_fixture(fixture, "Git is required for the benchmark fixture")
    body = (
        "import os,shutil\n"
        "if os.environ.get('GIT_FAIL'): shutil.rmtree('.git')\n"
        "print('  Passed: 1,024')\nprint('  Failed: 2,048')\nprint('Tokens: 12,345')\n"
        "print('{\"total_tokens\":123}')\n"
    )
    # kimi, not row-agent: portable.sh's harness_argv knows it, so run.sh
    # actually runs it instead of recording argv-error.
    for name in ("kimi", "gauntlet"):
        executable(directory / "bin" / name, body)
    run_id = 'fixture"\\\nrun'
    env = dict(env, BENCH_RUN_ID=run_id, GAUNTLET_RUN_ID=run_id, GAUNTLET_WORK=str(directory / "reviews"))
    for name, results, agent in (
        ("run.sh", "results.jsonl", "kimi"),
        ("gauntlet.sh", "gauntlet-results.jsonl", 'kimi:model"\\tag'),
    ):
        # One run id per variant, because a run records each measurement once: the
        # error row below is a second measurement of the same (agent, task) under
        # the same run as the success row above, so sharing one run id would have
        # the success suppress it rather than the file carrying both.
        for fail in ("", "1"):
            variant = f"{run_id}-{fail or 'ok'}"
            variant_env = dict(env, BENCH_RUN_ID=variant, GAUNTLET_RUN_ID=variant)
            result = run(bench / name, agent, env=variant_env, GIT_FAIL=fail)
            expect(result.returncode == 0, result)
            row = last_json_line(bench / results)
            expect(row["run"] == variant and row["agent"] == agent, row)
            if fail:
                expect(row.get("lines") == "n/a" if name == "run.sh" else row["changed_files"] is None, row)
            elif name == "gauntlet.sh":
                # Comma-grouped counts are counts: 1,024 passed reviews read
                # back as 1024, not absent, as tokens already did.
                expect(row["passed"] == 1024 and row["failed"] == 2048 and row["tokens"] == 12345, row)
        check_rows_rewritten_once(bench / name, bench / results, env, variant, agent)
    for name, results, agent in (
        ("run.sh", "results.jsonl", "kimi"),
        ("gauntlet.sh", "gauntlet-results.jsonl", 'kimi:model"\\tag'),
    ):
        check_rows_distinct_runs_kept(bench / name, bench / results, env, agent)
    check_rows_concurrent(fixture, env)
    check_rows_partial_append(fixture, env)
    check_rows_spellings(fixture, env)
    check_rows_synced(fixture, env)
    check_parallel(fixture, env)
    check_missing_harness_refused(bench, env)
    check_monotonic_clocks(directory, env)
    check_rows_lock_refused(fixture, env)


def check_missing_harness_refused(bench: Path, env: dict[str, str]) -> None:
    """A harness named on the command line that is not on PATH is refused (2).

    bench/overhead.sh with no arguments discovers whatever is on PATH, so
    missing harnesses there stay a skip; a harness named explicitly was asked
    for a measurement, and exiting 0 with no row read as a completed
    benchmark over harnesses nobody ran - the same silent pass
    bench/instructions.sh refuses with exit 2 for an unmeasurable row.
    """
    for name in ("run.sh", "overhead.sh", "gauntlet.sh"):
        extra = dict(env)
        if name == "gauntlet.sh":
            extra["GAUNTLET_WORK"] = str(bench.parent / "missing-gauntlet")
        else:
            extra["BENCH_WORK"] = str(bench.parent / "missing-bench")
        result = run(bench / name, "definitely-missing-bench-agent", env=extra)
        expect(
            result.returncode == 2 and "is not on PATH" in result.stderr,
            f"{name} missing-harness verdict was not a refusal: {result}",
        )


def check_monotonic_clocks(directory: Path, env: dict[str, str]) -> None:
    """A broken perl clock refuses; it never falls through to /proc/uptime.

    The two clocks are different quantities (CLOCK_MONOTONIC stops in
    suspend, /proc/uptime includes it), and the callers take start and end
    in separate command substitutions, so a fall-through on the second
    reading would subtract unlike clocks and record the difference as a
    measured duration. A perl that is absent keeps the labelled uptime
    fallback; a perl that is present and failing refuses.
    """
    commands = directory / "bin" / "monotonic"
    commands.mkdir(parents=True, exist_ok=True)
    executable(commands / "perl", "import sys; sys.exit(1)\n")
    script = '. "$MONOTONIC"\nmonotonic_ns\n'
    # because: the repository's own monotonic clock, over a failing perl stand-in
    result = subprocess.run(  # noqa: S603
        ["/bin/sh", "-c", script],
        cwd=ROOT,
        env=dict(env, MONOTONIC=str(ROOT / "bench/monotonic.sh"), PATH=f"{commands}:{env['PATH']}"),
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    expect(result.returncode == 1 and "refusing rather than subtracting a different clock" in result.stderr, result)


def check_rows_lock_refused(fixture: Path, env: dict[str, str]) -> None:
    """A results file that cannot be locked refuses the row (exit 2).

    Without the lock the read-then-append can write a second row for one
    measurement, which results readers count as a second sample. The
    recorder is the real one over a fixture copy whose flock is made to
    raise OSError - the stand-in for a filesystem that refuses flock -
    and the row must be refused with exit 2 and nothing appended, rather
    than recorded unlocked beside locked rows as if it were the same
    measurement.
    """
    source = (ROOT / "bench/rows.sh").read_text(encoding="utf-8")
    needle = "fcntl.flock(handle.fileno(), fcntl.LOCK_EX)"
    expect(needle in source, "the recorder no longer locks at the line this stand-in replaces")
    broken = fixture / "bench" / "rows-unlockable.sh"
    broken.write_text(source.replace(needle, 'raise OSError("no flock here")'), encoding="utf-8")
    results = fixture / "bench" / "locked-out-results.jsonl"
    results.unlink(missing_ok=True)
    script = '. "$ROWS"\nrecord_run_row "$RESULTS" "$ROW" agent\n'
    # because: the real recorder logic, over a synthetic results file and a refusing flock
    result = subprocess.run(  # noqa: S603
        ["/bin/sh", "-c", script],
        cwd=ROOT,
        env=dict(env, ROWS=str(broken), RESULTS=str(results), ROW='{"run":"nolock","agent":"row-agent"}'),
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    expect(
        result.returncode == 2 and "cannot lock the results file" in result.stderr,
        f"an unlockable results file was not refused: {result}",
    )
    expect(not results.exists() or results.read_text(encoding="utf-8") == "", results)


def check_rows_rewritten_once(bench_script: Path, results: Path, env: dict[str, str], run_id: str, agent: str) -> None:
    """A second run of one measurement under one run id leaves the file alone.

    The results files are append-only and every row of an invocation carries the
    same `run` so a reader can take that invocation's rows as a group. That group
    is a set of measurements only while a run contributes one row each: a retry,
    a crash and a restart, or a second shell running the same script, each
    appended a second row under that run, so a mean over the group was a mean
    over a number of samples nobody chose. The row already in the file is this
    run's answer, so a repeat is skipped rather than appended or overwritten.
    """
    before = results.read_bytes()
    variable = "BENCH_RUN_ID" if bench_script.name == "run.sh" else "GAUNTLET_RUN_ID"
    result = run(bench_script, agent, env=dict(env, **{variable: run_id}))
    expect(result.returncode == 0, result)
    expect(results.read_bytes() == before, f"{bench_script.name} appended a duplicate row on a re-run")


def check_rows_distinct_runs_kept(bench_script: Path, results: Path, env: dict[str, str], agent: str) -> None:
    """Two runs of one measurement are two rows: the dedup is per run, not global."""
    variable = "BENCH_RUN_ID" if bench_script.name == "run.sh" else "GAUNTLET_RUN_ID"
    for run_id in ("rows-first", "rows-second"):
        result = run(bench_script, agent, env=dict(env, **{variable: run_id}))
        expect(result.returncode == 0, result)
    rows = [json.loads(line) for line in results.read_text().splitlines() if line.strip()]
    for run_id in ("rows-first", "rows-second"):
        matching = [row for row in rows if row.get("run") == run_id and row.get("agent") == agent]
        expect(len(matching) == 1, f"{run_id} recorded {agent} {len(matching)} times: {matching}")


def check_rows_concurrent(fixture: Path, env: dict[str, str]) -> None:
    """Copies that record at the same instant leave one row between them.

    A run that a caller restarted can overlap the copy it replaces, and both of
    them record the same (run, agent, task): the read and the append are one
    step under the file's lock, so the second copy's read happens after the
    first copy has written and finds the row it would have duplicated.

    The window a race needs is a few microseconds wide, so the copies below are
    not proof on their own and the lock is held here to make it a wider one: a
    recorder that takes the lock cannot have appended while this process holds
    it. The two halves together are the property and the mechanism.
    """
    held = fixture / "bench" / "locked-results.jsonl"
    held.unlink(missing_ok=True)
    held.write_text("", encoding="utf-8")
    script = '. "$ROWS"\nrecord_run_row "$RESULTS" \'{"run":"locked","agent":"row-agent"}\' agent\n'
    with held.open("a", encoding="utf-8") as handle:
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
        # because: the recorder is the actual one, over this fixture's results file
        recorder = subprocess.Popen(  # noqa: S603
            ["/bin/sh", "-c", script],
            cwd=ROOT,
            env=dict(env, ROWS=str(ROOT / "bench/rows.sh"), RESULTS=str(held)),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and recorder.poll() is None:
                time.sleep(0.05)
            expect(recorder.poll() is None, "the recorder appended while the results file was locked")
            expect(held.read_text(encoding="utf-8") == "", "the recorder wrote while the results file was locked")
        finally:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
    expect(recorder.wait(timeout=15) == 0, "the recorder failed once the results file was free")
    expect(
        len(held.read_text(encoding="utf-8").splitlines()) == 1, "the recorder did not append once the lock was free"
    )

    results = fixture / "bench" / "concurrent-results.jsonl"
    release = fixture / "release-rows"
    release.unlink(missing_ok=True)
    script = (
        'until [ -f "$RELEASE" ]; do sleep 0.01; done\n'
        '. "$ROWS"\n'
        'record_run_row "$RESULTS" '
        '\'{"run":"concurrent","agent":"row-agent","task":"fixture","wall_s":1}\' agent task\n'
    )
    copies_env = dict(env, RELEASE=str(release), ROWS=str(ROOT / "bench/rows.sh"), RESULTS=str(results))
    copies = [
        # because: overlapping actual recorders write only this fixture's results file
        subprocess.Popen(  # noqa: S603
            ["/bin/sh", "-c", script],
            cwd=ROOT,
            env=copies_env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        for _ in range(8)
    ]
    release.write_text("go\n", encoding="utf-8")
    for copy in copies:
        expect(copy.wait(timeout=15) == 0, "a concurrent copy of the recorder failed")
    lines = [line for line in results.read_text(encoding="utf-8").splitlines() if line.strip()]
    expect(len(lines) == 1, f"concurrent copies of one measurement recorded {len(lines)} rows: {lines}")


def check_rows_partial_append(fixture: Path, env: dict[str, str]) -> None:
    """A crashed append leaves a fragment, and the next run must not write onto it.

    The recorder writes the row and its newline as one write, and a process
    killed part way through leaves the file with a tail that neither ends the
    line nor parses as a row. The append a restart makes then lands on that same
    line, so the row recording the measurement and the fragment are one line no
    reader can parse: the measurement is lost rather than duplicated, and a file
    whose last line cannot be read is the file every later run reads.

    The tail is repaired before anything is compared or written. A fragment that
    is not a row is dropped, which loses nothing because it never was one. A
    whole row whose newline never landed is terminated instead, so it is the row
    that run already recorded and the repeat is skipped rather than appended.
    """
    results = fixture / "bench" / "partial-results.jsonl"
    fragment = '{"run": "crashed", "agent": "row-agent", "wa'
    results.write_text(fragment, encoding="utf-8")
    record(results, env, '{"run":"restarted","agent":"row-agent"}', "agent")
    lines = results.read_text(encoding="utf-8").splitlines()
    expect(len(lines) == 1, f"a run after a crashed append left {len(lines)} lines: {lines}")
    expect(json.loads(lines[0])["run"] == "restarted", lines)

    whole = '{"run": "unterminated", "agent": "row-agent"}'
    results.write_text(whole, encoding="utf-8")
    record(results, env, '{"run":"unterminated","agent":"row-agent"}', "agent")
    body = results.read_text(encoding="utf-8")
    expect(body == whole + "\n", f"an unterminated row was not terminated in place: {body!r}")

    result = record(results, env, '{"run":"unterminated","agent":"row-agent"}', "agent")
    expect(result.returncode == 0, result)
    expect(results.read_text(encoding="utf-8") == whole + "\n", "a rerun of the repaired row appended a second one")


def check_rows_spellings(fixture: Path, env: dict[str, str]) -> None:
    """A row spelled any way JSON allows is found, so its rerun stays one row.

    The dedup scan gates on the raw text before it parses, and the gate spells
    the run value the way the in-tree writers do. A row a writer spelled with a
    unicode or solidus escape, or behind a byte order mark an editor left at
    the head of the file, gated past the comparison, so the rerun appended a
    second sample of one measurement beside the first. Each shape below is
    the row its rerun records, so the file must still hold the one row.
    """
    results = fixture / "bench" / "spelled-results.jsonl"
    for body, row in (
        ('{"run":"caf\\u00E9","agent":"row-agent"}\n', '{"run":"café","agent":"row-agent"}'),
        ('{"run":"a\\/b","agent":"row-agent"}\n', '{"run":"a/b","agent":"row-agent"}'),
        ('{"r\\u0075n":"spelled","agent":"row-agent"}\n', '{"run":"spelled","agent":"row-agent"}'),
    ):
        results.write_text(body, encoding="utf-8")
        result = record(results, env, row, "agent")
        expect(result.returncode == 0, result)
        expect(results.read_text(encoding="utf-8") == body, f"rerun of a row spelled {body!r} appended a second row")
    results.write_bytes(b'\xef\xbb\xbf{"run":"marked","agent":"row-agent"}\n')
    result = record(results, env, '{"run":"marked","agent":"row-agent"}', "agent")
    expect(result.returncode == 0, result)
    expect(
        results.read_bytes() == b'\xef\xbb\xbf{"run":"marked","agent":"row-agent"}\n',
        "rerun of a byte-marked row appended a second row",
    )


def check_rows_synced(fixture: Path, env: dict[str, str]) -> None:
    """A recorded row is synced to disk before the recorder returns.

    The flush alone leaves the row in the kernel page cache, where every later
    reader in this boot sees it and a power loss loses it: the caller told the
    measurement was recorded comes back to a results file without the row.
    The recorder is exercised with ``os.fsync`` replaced by a line the fixture
    copy carries in place of the real call, one recorder run per mutation
    shape, and the replacement raises: a recording or a repair that returns
    without its sync fails, and one whose sync is only reached after the row
    is claimed recorded fails the same way. A fresh results file also syncs
    its parent directory, for the directory entry the creation published.
    """
    source = (ROOT / "bench/rows.sh").read_text(encoding="utf-8")
    needle = "os.fsync(handle.fileno())"
    expect(source.count(needle) >= 2, "the recorder no longer syncs at the lines this stand-in replaces")
    broken = fixture / "bench" / "rows-unsynced.sh"
    broken.write_text(source.replace(needle, 'raise OSError("no fsync here")'), encoding="utf-8")
    results = fixture / "bench" / "synced-results.jsonl"

    def record_broken(row: str) -> subprocess.CompletedProcess[str]:
        script = '. "$ROWS"\nrecord_run_row "$RESULTS" "$ROW" agent\n'
        # because: the real recorder logic, over a synthetic results file and a refusing fsync
        return subprocess.run(  # noqa: S603
            ["/bin/sh", "-c", script],
            cwd=ROOT,
            env=dict(env, ROWS=str(broken), RESULTS=str(results), ROW=row),
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )

    # A fresh append, a fragment repair, and a whole-row repair each sync
    # before the row they make durable is reported as recorded.
    for body, row in (
        ("", '{"run":"synced-fresh","agent":"row-agent"}'),
        ('{"run": "synced-fragment", "agent": "row", "wa', '{"run":"synced-after","agent":"row-agent"}'),
        ('{"run": "synced-whole", "agent": "row-agent"}', '{"run":"synced-whole","agent":"row-agent"}'),
    ):
        results.write_text(body, encoding="utf-8")
        result = record_broken(row)
        expect(result.returncode != 0, f"an unsynced record ({row}) returned success: {result}")


def record(results: Path, env: dict[str, str], row: str, *fields: str) -> subprocess.CompletedProcess[str]:
    """One call to the real recorder, over one results file."""
    script = '. "$ROWS"\nrecord_run_row "$RESULTS" "$ROW" ' + " ".join(fields) + "\n"
    # because: the repository's own recorder, run as a child process over a synthetic results file
    return subprocess.run(  # noqa: S603
        ["/bin/sh", "-c", script],
        cwd=ROOT,
        env=dict(env, ROWS=str(ROOT / "bench/rows.sh"), RESULTS=str(results), ROW=row),
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )


def check_parallel(fixture: Path, env: dict[str, str]) -> None:
    commands = Path(env["PATH"].split(os.pathsep)[0])
    body = (
        "import os,pathlib,time\n"
        "fd = os.open(os.environ['CALLS'], os.O_CREAT | os.O_WRONLY | os.O_APPEND, 0o600)\n"
        "os.write(fd, (str(pathlib.Path.cwd()) + '\\n').encode()); os.close(fd)\n"
        "while not pathlib.Path(os.environ['RELEASE']).exists(): time.sleep(0.01)\n"
        "print('  Passed: 1')\nprint('  Failed: 0')\nprint('Tokens: 123')\n"
    )
    for name in ("kimi", "gauntlet"):
        executable(commands / name, body)
    for name in ("run.sh", "gauntlet.sh"):
        calls = fixture / "calls"
        release = fixture / "release"
        calls.unlink(missing_ok=True)
        release.unlink(missing_ok=True)
        processes = []
        try:
            for count in (1, 2):
                processes.append(
                    # because: overlapping actual scripts run only the local waiting fixture
                    subprocess.Popen(  # noqa: S603
                        ["/bin/sh", str(fixture / "bench" / name), "kimi"],
                        env=dict(env, CALLS=str(calls), RELEASE=str(release)),
                        stdout=subprocess.PIPE,
                        stderr=subprocess.PIPE,
                    )
                )
                deadline = time.monotonic() + 15
                # Count lines in O(1) memory per poll (count_lines), not
                # len(read_text().splitlines()): the loop wakes every 10ms
                # for up to 15s, and splitlines materialized a list of every
                # line per trip just to count them. A missing file reads as
                # no lines yet, with no exists() stat before the open paying
                # a second syscall per trip.
                seen = 0
                while time.monotonic() < deadline:
                    seen = count_lines(calls)
                    if seen >= count or processes[-1].poll() is not None:
                        break
                    time.sleep(0.01)
                if seen != count:
                    # Name the child's own exit and stderr: a bare "did not
                    # start" hides whether the script died on PATH, on the
                    # fixture interpreter, or merely lost a 5s race on a
                    # loaded machine (observed under parallel CI).
                    _, errors = processes[-1].communicate(timeout=15)
                    raise AssertionError(f"{name} exited {processes[-1].returncode} before starting: {errors}")
            directories = calls.read_text().splitlines()
            release.touch()
            for process in processes:
                _, errors = process.communicate(timeout=15)
                expect(process.returncode == 0, errors)
            expect(len(set(directories)) == 2, f"{name} reused a live work directory: {directories}")
        finally:
            release.touch()
            for process in processes:
                process.communicate(timeout=15)


if __name__ == "__main__":
    if sys.argv[1:] not in ([], ["--workflows"]):
        sys.exit("usage: test_scripts.py [--workflows]")
    _wired_ran: list[str] = []
    _wired_originals: dict[str, object] = {}
    for _name, _fn in list(globals().items()):
        if _name.startswith("check_") and callable(_fn):
            _wired_originals[_name] = _fn

            def _counting(
                fn: collections.abc.Callable[..., object] = _fn, label: str = _name
            ) -> collections.abc.Callable[..., object]:
                def _wrapper(*args: object, **kwargs: object) -> object:
                    _wired_ran.append(label)
                    return fn(*args, **kwargs)

                return _wrapper

            globals()[_name] = _counting()
    check()
    assert_checks_wired(_wired_ran)
    print("Workflow shell checks passed" if sys.argv[1:] else "Benchmark and release gate failure checks passed")
