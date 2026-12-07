#!/usr/bin/env python3
"""Summarize a harbor jobs directory: per-task reward, wall time, tokens.

    summarize.py ~/harbor-jobs/2026-09-28__22-26-23

Reads only files harbor already wrote; no network, no Docker.
"""

from __future__ import annotations

import json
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
    return f"{(b - a).total_seconds():.0f}s"


def expected_count(argv: list[str]) -> int | None:
    """The tasks this job was asked to run, when the caller names them.

    A trial harbor never wrote leaves no trial directory to count, so the
    summary cannot see the absence: without the expected count a job that
    ran one of three tasks prints a mean over the one and reads as a score.
    None when no count was given, the old spelling.
    """
    if len(argv) == 2:
        return None
    try:
        expected = int(argv[2])
    except ValueError:
        return -1
    return expected if expected >= 0 else -1


def refusal(job: Path, stats: dict, scored: list, expected: int | None) -> bool:
    """Whether the trials present are the whole sample the job was asked for.

    Trials harbor started but did not score, and trials it never started,
    are both missing from `scored`: the first prints `None` above and is
    excluded from the mean silently, the second leaves nothing to print.
    Either reads as a score over the tasks that ran. Refused as a whole job,
    the way bench/instructions.sh refuses a row it cannot measure: a mean
    over a subset is a different number from the one the job name claims,
    and no reader can tell which tasks the mean is over.
    """
    if expected is None:
        return False
    completed = stats.get("n_completed_trials")
    errored = stats.get("n_errored_trials")
    errored_count = errored if isinstance(errored, int) else 0
    refused = False
    if isinstance(completed, int) and completed + errored_count < expected:
        print(
            f"summarize.py: job {job.name} holds {completed} completed and {errored} errored trials, "
            f"fewer than the {expected} tasks it was asked to run",
            file=sys.stderr,
        )
        refused = True
    if len(scored) + errored_count < expected:
        print(
            f"summarize.py: job {job.name} scored {len(scored)} of {expected} tasks; "
            "the rest errored or were never scored",
            file=sys.stderr,
        )
        refused = True
    return refused or (not scored and bool(expected))


def main() -> int:
    if len(sys.argv) not in (2, 3):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    job = Path(sys.argv[1])
    expected = expected_count(sys.argv)
    if expected == -1:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    # UTF-8 named rather than left to the locale: harbor writes the same files
    # on every host, and one that summarizes them under LANG=C or a legacy code
    # page has to read the same bytes the machine that ran them did.
    result = json.loads((job / "result.json").read_text(encoding="utf-8"))
    stats = result.get("stats", {})
    print(f"{job.name}: {stats.get('n_completed_trials', 0)} trials, {stats.get('n_errored_trials', 0)} errored")
    print(f"in={stats.get('n_input_tokens')} out={stats.get('n_output_tokens')} tokens")

    scored = []
    for trial in sorted(job.iterdir()):
        trial_result = trial / "result.json"
        if not trial_result.is_file():
            continue
        data = json.loads(trial_result.read_text(encoding="utf-8"))
        verifier = data.get("verifier_result") or {}
        reward = (verifier.get("rewards") or {}).get("reward")
        agent = data.get("agent_result") or {}
        tokens = f"{agent.get('n_input_tokens', 0)}/{agent.get('n_output_tokens', 0)}"
        wall = seconds_between(data.get("started_at"), data.get("finished_at"))
        print(f"  {reward!s:>5}  in/out {tokens:>14}  {wall:>7}  {data.get('task_name') or trial.name}")
        if reward is not None:
            scored.append(reward)
    if scored:
        print(f"mean reward over {len(scored)} scored: {sum(scored) / len(scored):.3f}")
    return 2 if refusal(job, stats, scored, expected) else 0


if __name__ == "__main__":
    raise SystemExit(main())
