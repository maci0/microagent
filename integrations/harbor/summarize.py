#!/usr/bin/env python3
"""Summarize a harbor jobs directory: per-task reward, wall time, tokens.

    summarize.py JOB [TASKS]

`TASKS` is how many trials the job was asked for, and a job holding a
different number is refused rather than averaged: `bench/harbor.sh` passes
the number of tasks in its sample, so a sample that shrank (a task id the
dataset no longer carries, a job that stopped early) or grew (a rerun merged
into the same job directory) is named instead of scored.

Reads only files harbor already wrote; no network, no Docker.
"""

from __future__ import annotations

import json
import math
import os
import sys
from collections import Counter
from datetime import UTC, datetime
from decimal import Decimal
from fractions import Fraction
from pathlib import Path


def instant(value: str) -> datetime:
    """Parse a harbor timestamp into an aware UTC datetime.

    harbor writes UTC, so a timestamp with no offset is read as UTC and not as
    the reader's local time: the same file has to mean the same thing on every
    machine that summarizes it. Both fields then subtract cleanly, where one
    aware and one naive value would raise TypeError.
    """
    text = value.strip()
    if text.endswith(("Z", "z")):
        text = text[:-1] + "+00:00"
    stamp = datetime.fromisoformat(text)
    if stamp.tzinfo is None:
        stamp = stamp.replace(tzinfo=UTC)
    return stamp.astimezone(UTC)


def seconds_between(started: str | None, finished: str | None) -> str:
    if not started or not finished:
        return "-"
    try:
        a = instant(started)
        b = instant(finished)
    except (ValueError, OverflowError):
        # OverflowError: a stamp at the datetime ceiling with an offset that
        # resolves out of range in `astimezone`, which is not a ValueError.
        return "-"
    # A finish before its start (clock skew between the two writers, or a
    # corrupted record) is no wall time at all, never a negative one: `-3600s`
    # read as a duration drags any total it is summed into below zero.
    # Exact integer microseconds, not `total_seconds()` in binary float:
    # `f"{0.5:.0f}"` is `0` and `f"{2.5:.0f}"` is `2` (half-even), so a 0.5s
    # trial read as 0s, and a delta past 2**53 microseconds lost its fraction
    # entirely. Half-up on the exact count: 0.5s is 1s.
    delta = b - a
    if delta.days < 0:
        return "-"
    micros = (delta.days * 86_400 + delta.seconds) * 1_000_000 + delta.microseconds
    return f"{(micros + 500_000) // 1_000_000}s"


def read_result(path: Path) -> dict | None:
    """One harbor result file as an object, or None with the refusal printed.

    UTF-8 named rather than left to the locale: harbor writes the same files
    on every host, and one that summarizes them under LANG=C or a legacy code
    page has to read the same bytes the machine that ran them did. An
    unreadable or non-object result is refused with the file named rather
    than a traceback: the caller (`bench/harbor.sh`) exits on the status
    either way, and the line says which file a stopped job left half-written
    instead of whether Python or the file was at fault.
    """
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        print(
            f"summarize.py: {path} could not be read as a result, so there is no run to summarize",
            file=sys.stderr,
        )
        return None
    if not isinstance(data, dict):
        print(f"summarize.py: {path} is not a result object, so there is no run to summarize", file=sys.stderr)
        return None
    return data


def as_dict(value: object) -> dict:
    return value if isinstance(value, dict) else {}


def count_of(value: object) -> int:
    """A token/trial count as printed, or 0 for anything harbor could not have
    written as one.

    A count is a non-negative integer: `bool` is an `int` to `isinstance`, so
    `true` read as one token (the adapter's `last_usage` drops it the same
    way), a float `1.5` or a negative `-5` printed verbatim as a token total,
    and a missing `n_input_tokens` printed `None` beside counts that were
    numbers. All read as 0 here rather than as a figure nobody wrote.
    """
    return value if isinstance(value, int) and not isinstance(value, bool) and value >= 0 else 0


def trial_row(trial: Path) -> tuple[object, str, str, object] | None:
    """One trial's printed row and reward, or None when its result refused."""
    data = read_result(trial / "result.json")
    if data is None:
        return None
    reward = as_dict(as_dict(data.get("verifier_result")).get("rewards")).get("reward")
    agent = as_dict(data.get("agent_result"))
    tokens = f"{count_of(agent.get('n_input_tokens'))}/{count_of(agent.get('n_output_tokens'))}"
    started_raw = data.get("started_at")
    started = started_raw if isinstance(started_raw, str) else None
    finished_raw = data.get("finished_at")
    finished = finished_raw if isinstance(finished_raw, str) else None
    # Only a string names the task: a list/dict `task_name` is unhashable and
    # crashed the duplicate count in `sample_refusal` with a traceback
    # instead of a refusal, and a number printed as a name nobody searched.
    # A missing or empty name is refused rather than read off the directory:
    # two nameless trials then read as two distinct tasks (their directory
    # names differ), so a rerun of one task merged into this job would pass
    # as a sample of two, and the directory is harbor's spelling, not the
    # task the trial ran.
    task_name = data.get("task_name")
    if not isinstance(task_name, str) or not task_name:
        refuse(f"summarize.py: {trial} names no task, so its trial cannot be told from another trial of the same task")
        return None
    return reward, tokens, seconds_between(started, finished), task_name


def refuse(message: str) -> int:
    print(message, file=sys.stderr)
    return 1


def load_job(job: Path) -> tuple[dict, list[Path]] | None:
    """The job's stats and trial directories, or None with the refusal printed."""
    result = read_result(job / "result.json")
    if result is None:
        return None
    # A trial is a directory harbor wrote a result into. One scandir pass
    # instead of iterdir plus a stat per entry: the directory entry itself
    # answers both halves (this entry is a directory, and the result file
    # harbor wrote beside the trial's other files is in it), so a job with
    # many trials costs one stat per trial rather than two, and the sort
    # keeps the row order the print below has always had.
    #
    # A directory with no result in it is a case that never reached a
    # result, not a non-case: harbor writes one trial directory per task
    # (bench/harbor.sh), so a stopped job leaves the directory behind
    # without the result, and reading only the directories that carry one
    # scored the trials that landed as the whole sample whenever neither
    # an expected count nor a stats claim happened to contradict it.
    # Refused here, named, rather than dropped from the denominator.
    try:
        with os.scandir(job) as entries:
            # Materialized once: a scandir iterator is spent by the first
            # pass over it, so a second scan of the same iterator would
            # read an empty job and refuse nothing.
            dirs = [Path(entry.path) for entry in entries if entry.is_dir()]
        # One is_file pass over the trials: the second partition below is
        # its complement, so a trial's result.json is statted once per
        # partition it used to be checked in twice. One sort of the pairs
        # serves both partitions (each keeps that order as a subsequence),
        # where sorting each partition paid the key extraction and the
        # O(n log n) pass twice over the same entries.
        has_result = [(trial, (trial / "result.json").is_file()) for trial in dirs]
        has_result.sort(key=lambda pair: pair[0].name)
        trials = [trial for trial, found in has_result if found]
        unresulted = [trial for trial, found in has_result if not found]
    except OSError:
        refuse(f"summarize.py: {job} could not be listed, so there is no run to summarize")
        return None
    if unresulted:
        refuse(
            f"summarize.py: {job.name} holds {len(unresulted)} trial director"
            f"{'y' if len(unresulted) == 1 else 'ies'} with no result, "
            f"the first {unresulted[0].name}: a mean over the trials that landed "
            "is a score for those trials, not for the sample"
        )
        return None
    # A stats block that is not an object is not an empty one: harbor writes
    # an object, so anything else means the job file is truncated or is not
    # a harbor job at all, and a header of zero trials over the trials that
    # are present would read as a job that ran nothing.
    if "stats" in result and not isinstance(result.get("stats"), dict):
        refuse(
            f"summarize.py: {job} holds a stats block that is not an object, "
            "so its trial and token totals cannot be read"
        )
        return None
    return as_dict(result.get("stats")), trials


def sample_refusal(job: Path, trials: list[Path], scored: list[object], rows: list, stats: dict) -> str | None:
    """The sample fault that stops a mean, or None when the sample is whole.

    An unscored trial and a duplicated task are the same fault from the
    reader's side: the mean would be over trials that are not the sample
    asked for. Kept in one helper so `summarize` stays a single sequence of
    refusals rather than growing a return per fault it learns to name.

    The job's own `stats` are the third witness: harbor writes the completed
    and errored counts for this job, so a count that disagrees with the
    trials on disk means the directory holds a merged rerun, a truncated
    job write, or trials from a job its stats never described, and a header
    quoting harbor's numbers over another set of trials reads as that job's
    score. Only a count harbor wrote (a plain non-negative int) can
    disagree; an absent or malformed one is read as no claim, as `count_of`
    below already reads it.
    """
    completed = stats.get("n_completed_trials")
    errored = stats.get("n_errored_trials")
    have_completed = isinstance(completed, int) and not isinstance(completed, bool) and completed >= 0
    have_errored = isinstance(errored, int) and not isinstance(errored, bool) and errored >= 0
    # Harbor's JobStats.increment adds every trial to n_completed_trials and
    # additionally to n_errored_trials when it carries an exception, so errored
    # is a subset of completed (a timed-out trial that still ran its verifier
    # is both), never a disjoint class to sum: completed must equal the trials
    # on disk and errored may only sit inside it. Accepting completed + errored
    # == trials as well admitted pairs harbor never writes (0 completed among
    # 2 errored over 2 trials, or 1/1 over 2), reading a header that describes
    # no job harbor counted as that job's score.
    if have_completed and completed != len(trials):
        return (
            f"summarize.py: {job.name} holds {len(trials)} trial results but harbor recorded "
            f"{completed} completed trials: a mean over trials another record's count "
            "does not describe is not that job's score"
        )
    if have_errored and errored > len(trials):
        return (
            f"summarize.py: {job.name} holds {len(trials)} trial results but harbor recorded "
            f"{errored} errored trials: a mean over trials another record's count "
            "does not describe is not that job's score"
        )
    if have_completed and have_errored and errored > completed:
        return (
            f"summarize.py: {job.name} holds {len(trials)} trial results but harbor recorded "
            f"{errored} errored trials among {completed} completed: errored trials exceed "
            "completed ones, so the count does not describe this job"
        )
    if len(scored) < len(trials):
        return (
            f"summarize.py: {job.name} holds {len(trials)} trial results but only {len(scored)} carry a "
            "reward: a mean over the scored ones is a score for those trials, not for the sample"
        )
    counts = Counter(row[3] for row in rows)
    if len(counts) != len(rows):
        # One count per task, taken once: rebuilding the name list and
        # counting it per row was quadratic in the trial count to name the
        # first duplicate in row order, which is the name `next` reads.
        duplicate = next(row[3] for row in rows if counts[row[3]] > 1)
        return (
            f"summarize.py: {job.name} holds two trials for task {duplicate!s}: "
            "a mean over a duplicated task is a score for that task counted twice"
        )
    return None


def summarize(job: Path, expected: int | None) -> int:
    # Every result file is read and every refusal below is decided before
    # anything is printed, because a header or a per-trial line printed above
    # a refusal is a partial summary a reader can quote as a run's score.
    loaded = load_job(job)
    if loaded is None:
        return 1
    stats, trials = loaded
    # A job with no trial result is a run that recorded nothing: an empty mean
    # over it is not a score of zero, it is an absence of one.
    if not trials:
        return refuse(f"summarize.py: {job.name} holds no trial result, so there is no run to summarize")
    # A trial count that differs from the tasks asked for is not the sample
    # either way: fewer reads as a score for the trials that landed when the
    # sample did not run, and more (a rerun merged into this job directory)
    # reads as a score for a sample nobody chose. The caller counts the tasks
    # it asked for (bench/harbor.sh builds one `-i` per task) and passes that
    # count, so a dataset that renamed a task id, a job that stopped after
    # the first few trials, and two jobs sharing one directory are all named
    # here rather than averaged.
    if expected is not None and len(trials) != expected:
        return refuse(
            f"summarize.py: {job.name} holds {len(trials)} trial results and {expected} tasks were asked "
            "for: a mean over trials that are not the sample asked for is not a score for that sample"
        )
    rows = []
    scored = []
    for trial in trials:
        row = trial_row(trial)
        if row is None:
            return 1
        rows.append(row)
        # Only a finite real number is a score. `json.loads` accepts the
        # non-standard `NaN`/`Infinity` literals Python spells, a `bool` is an
        # `int` here, and a string reward crashed the mean below: each of
        # those read as a scored trial and poisoned (or crashed) the average
        # the sample is quoted by, so all three are unscored trials instead.
        # `math.isfinite` alone crashes on an int past float range (`10**400`
        # parsed from JSON): `OverflowError`, not a refusal. Ints are finite
        # by construction, so only floats need the check, and the mean below
        # is summed as exact rationals (see there).
        reward = row[0]
        if (isinstance(reward, int) and not isinstance(reward, bool)) or (
            isinstance(reward, float) and math.isfinite(reward)
        ):
            # `Fraction(float)` is the binary value json's float spelling
            # rounded to: 1.0005 is stored a hair below the tie, so a
            # spelled tie at the printed precision rounded down (1.0005
            # read as 1.000, not the half-up 1.001). `repr` is the shortest
            # decimal that round-trips the float -- the spelling harbor
            # wrote, for any value a float can spell -- so the exact
            # rational taken is that decimal's, not the binary value's.
            scored.append(Fraction(reward) if isinstance(reward, int) else Fraction(Decimal(repr(reward))))
    # A mean over the scored trials only, when some trials carry no reward,
    # is a score over a subset the reader cannot size from the mean line
    # alone: an errored trial with no verifier result drops out of the
    # denominator and the sample reads better than it ran. With no scored
    # trial at all there is no mean to print, but the run is still not a
    # summary to pass: every trial errored before a verifier ran, and a
    # status of success over that is the absence of a score saying it ran.
    # Refused rather than averaged, the same refusal as a wrong-sized sample.
    # The count cannot tell a duplicated task from two distinct ones either:
    # a fresh run merged into this job directory, or a dataset naming one
    # task twice, holds the right number of trials with one task scored
    # twice and another not at all, and the mean still reads as the sample.
    refusal = sample_refusal(job, trials, scored, rows, stats)
    if refusal is not None:
        return refuse(refusal)
    print(
        f"{job.name}: {count_of(stats.get('n_completed_trials'))} trials, "
        f"{count_of(stats.get('n_errored_trials'))} errored"
    )
    print(f"in={count_of(stats.get('n_input_tokens'))} out={count_of(stats.get('n_output_tokens'))} tokens")
    for reward, tokens, wall, task_name in rows:
        print(f"  {reward!s:>5}  in/out {tokens:>14}  {wall:>7}  {task_name}")
    # Exact rational mean, not `sum(scored) / len(scored)` in binary float:
    # Rewards 1e308 twice overflow that sum to `inf` though the mean is 1e308,
    # and an int reward past 2**53 was silently rounded (`9007199254740993`
    # printed as `...992.000`). `Fraction(float)` is the float's exact value,
    # so ordinary rewards print exactly as before at three decimals.
    mean = sum(scored, Fraction(0)) / len(scored)
    # Half-up at three decimals on the exact rational, the rounding
    # `seconds_between` already takes: `format(mean, ".3f")` rounds half to
    # even, so an exact tie printed the even neighbour (`0.0625` read as
    # `0.062`, `1/2000` as `0.000`) and a mean a hair below zero printed
    # `-0.000`, a negative zero score nobody wrote. Scaled-integer half-up
    # on the magnitude keeps the sign off a rounded-to-zero mean.
    milli = abs(mean) * 1000 + Fraction(1, 2)
    milli = milli.numerator // milli.denominator
    sign = "-" if mean < 0 and milli else ""
    print(f"mean reward over {len(scored)} scored: {sign}{milli // 1000}.{milli % 1000:03d}")
    return 0


def main() -> int:
    if len(sys.argv) not in (2, 3):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    if len(sys.argv) == 2:
        return summarize(Path(sys.argv[1]), None)
    # ASCII digits only, as `checked_int` in the adapter spells it, and
    # length-bounded before `int()`: `isdecimal()` also takes non-ASCII
    # digits, and `int()` on a string past Python's digit limit raises
    # ValueError instead of refusing the argument with exit 2. Leading
    # zeros are stripped before the length bound, as `checked_int` strips
    # them: `000...01` spells the one it names, and bounding the spelling
    # refused it while `1` passed the same count.
    asked = sys.argv[2]
    digits = asked.lstrip("0") or "0"
    expected = int(digits) if asked.isascii() and asked.isdigit() and len(digits) <= 18 and int(digits) >= 1 else None
    if expected is None:
        print("summarize.py: the expected trial count must be a positive decimal integer", file=sys.stderr)
        return 2
    return summarize(Path(sys.argv[1]), expected)


if __name__ == "__main__":
    raise SystemExit(main())
