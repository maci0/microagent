#!/usr/bin/env python3
"""Summarize a harbor jobs directory: per-task reward, wall time, tokens.

    summarize.py JOB [TASKS]

`TASKS` is how many trials the job was asked for, and a job holding fewer is
refused rather than averaged: `bench/harbor.sh` passes the number of tasks in
its sample, so a sample that shrank (a task id the dataset no longer carries, a
job that stopped early) is named instead of scored.

Reads only files harbor already wrote; no network, no Docker.
"""

from __future__ import annotations

import json
import math
import sys
from datetime import UTC, datetime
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
    except ValueError:
        return "-"
    # A finish before its start (clock skew between the two writers, or a
    # corrupted record) is no wall time at all, never a negative one: `-3600s`
    # read as a duration drags any total it is summed into below zero.
    seconds = (b - a).total_seconds()
    if seconds < 0:
        return "-"
    return f"{seconds:.0f}s"


def main() -> int:
    if len(sys.argv) not in (2, 3):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    job = Path(sys.argv[1])
    expected = None
    if len(sys.argv) == 3:
        # ASCII digits only, as `checked_int` in the adapter spells it, and
        # length-bounded before `int()`: `isdecimal()` also takes non-ASCII
        # digits, and `int()` on a string past Python's digit limit raises
        # ValueError instead of refusing the argument with exit 2.
        asked = sys.argv[2]
        expected = (
            int(asked)
            if asked.isascii() and asked.isdigit() and len(asked) <= 18 and int(asked) >= 1
            else None
        )
        if expected is None:
            print("summarize.py: the expected trial count must be a positive decimal integer", file=sys.stderr)
            return 2
    # UTF-8 named rather than left to the locale: harbor writes the same files
    # on every host, and one that summarizes them under LANG=C or a legacy code
    # page has to read the same bytes the machine that ran them did.
    result = json.loads((job / "result.json").read_text(encoding="utf-8"))
    stats = result.get("stats", {})
    # A trial is a directory harbor wrote a result into. The set is read once,
    # before anything is printed, because the two refusals below decide whether
    # there is a run to summarize at all and a mean printed above them would be
    # a score over a sample nobody can see the size of.
    trials = [trial for trial in sorted(job.iterdir()) if (trial / "result.json").is_file()]
    # A job with no trial result is a run that recorded nothing: an empty mean
    # over it is not a score of zero, it is an absence of one.
    if not trials:
        print(f"summarize.py: {job.name} holds no trial result, so there is no run to summarize", file=sys.stderr)
        return 1
    # Fewer trials than tasks is the same absence at a smaller size: the mean
    # below is over the trials that landed, which reads as a score for the
    # sample when the sample did not run. The caller counts the tasks it asked
    # for (bench/harbor.sh builds one `-i` per task) and passes that count, so a
    # dataset that renamed a task id, or a job that stopped after the first few
    # trials, is named here rather than averaged.
    if expected is not None and len(trials) < expected:
        print(
            f"summarize.py: {job.name} holds {len(trials)} trial results and {expected} tasks were asked "
            "for: a mean over the ones that landed is a score for those trials, not for the sample",
            file=sys.stderr,
        )
        return 1
    print(f"{job.name}: {stats.get('n_completed_trials', 0)} trials, {stats.get('n_errored_trials', 0)} errored")
    print(f"in={stats.get('n_input_tokens')} out={stats.get('n_output_tokens')} tokens")

    scored = []
    for trial in trials:
        data = json.loads((trial / "result.json").read_text(encoding="utf-8"))
        verifier = data.get("verifier_result") or {}
        reward = (verifier.get("rewards") or {}).get("reward")
        agent = data.get("agent_result") or {}
        tokens = f"{agent.get('n_input_tokens', 0)}/{agent.get('n_output_tokens', 0)}"
        wall = seconds_between(data.get("started_at"), data.get("finished_at"))
        print(f"  {reward!s:>5}  in/out {tokens:>14}  {wall:>7}  {data.get('task_name') or trial.name}")
        # Only a finite real number is a score. `json.loads` accepts the
        # non-standard `NaN`/`Infinity` literals Python spells, a `bool` is an
        # `int` here, and a string reward crashed the mean below: each of
        # those read as a scored trial and poisoned (or crashed) the average
        # the sample is quoted by, so all three are unscored trials instead.
        if isinstance(reward, (int, float)) and not isinstance(reward, bool) and math.isfinite(reward):
            scored.append(reward)
    # A mean over the scored trials only, when some trials carry no reward,
    # is a score over a subset the reader cannot size from the mean line
    # alone: an errored trial with no verifier result drops out of the
    # denominator and the sample reads better than it ran. Refused rather
    # than averaged, the same refusal as a short sample above.
    if scored and len(scored) < len(trials):
        print(
            f"summarize.py: {job.name} holds {len(trials)} trial results but only {len(scored)} carry a "
            "reward: a mean over the scored ones is a score for those trials, not for the sample",
            file=sys.stderr,
        )
        return 1
    if scored:
        print(f"mean reward over {len(scored)} scored: {sum(scored) / len(scored):.3f}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
