"""One benchmark row, as the JSONL file bench/results.jsonl is written in.

    bench/row.py RUN_ID AGENT TASK WALL_S TOKENS LINES RESULT

A tracked Python file rather than a `python3 -c` inside `bench/run.sh`, so ruff
reads it and an editor does too. The caller appends the printed row to the file;
this writes nothing itself, so a write that failed is a failed pipeline rather
than a row the reader believes.

A field the run did not measure is JSON null rather than a 0 a reader would
charge a harness for. The `lines` column is text rather than a number, because
git's numstat answer is `+12/-3 (1 binary)`.
"""

from __future__ import annotations

import json
import math
import sys


def counted(value: str) -> int | None:
    """The count a shell field holds, or None when it holds no count.

    `null` is what the shell passes for a field it never measured, and `-`
    is the spelling `bench/run.sh` uses for a harness that reported no
    tokens, normalized to `null` on the common path but able to reach here
    when a substitution failed. Both read as absent rather than 0: writing
    0 would be a harness charged for no tokens rather than a harness that
    reported none.

    A negative or fractional spelling is no count either: a token total is
    a count of things, and a clock that read backwards or a field that
    moved units upstream would otherwise land as `-5` tokens in the file
    every reader averages, or raise out of `int()` and cost the whole row.
    Absent, like the spellings above, is the reading that charge neither.

    The spelling is plain ASCII digits, the only form the shell producer
    emits: `int()` alone also reads `1_000`, a leading `+` or spaces, and
    non-ASCII decimal digits, none of which a count field ever held, so
    each reads as absent rather than as a number nobody reported. A count
    past 2**53 - 1 is absent for the same reason at the other end: it is
    the largest integer a JSON reader holding numbers as doubles (jq, awk,
    a browser) spells back exactly, so `9007199254740993` tokens would
    land in the file as that and be read back as `9007199254740992` -- a
    count no instrument reported, beside real ones.
    """
    if value in ("null", "-"):
        return None
    if not (value.isascii() and value.isdecimal()):
        return None
    parsed = int(value)
    return parsed if parsed <= 9007199254740991 else None


def seconds(value: str) -> float | None:
    """A duration the run measured, as a float, or None when it measured none.

    A non-finite spelling (`inf`, `nan`) is no measurement either: JSON cannot
    spell it, so it reads as absent rather than raising out of `allow_nan=False`
    and costing the row. A negative duration is no measurement for the same
    reason: a run cannot take less than no time, so `-0.5` names a clock
    that moved backwards between its two readings, and recording it beside
    real durations would drag every mean it joins below what was measured.

    The spelling is plain ASCII, the form the shell producer emits
    (`%.1f`): `float()` alone also reads `1_0.5`, a leading `+` or spaces,
    and non-ASCII decimal digits, none of which a duration field ever
    held, so each reads as absent rather than as a measurement nobody
    made. `-0.0` -- what `%.1f` prints for a gap under a twentieth of a
    second read backwards -- is zero, and is written as `0.0` rather than
    `-0.0`, a spelling no duration reader should have to special-case.
    """
    if value in ("null", "-"):
        return None
    if not value.isascii() or "_" in value or value != value.strip() or value.startswith("+"):
        return None
    try:
        parsed = float(value)
    except ValueError:
        return None
    if not math.isfinite(parsed) or parsed < 0:
        return None
    return 0.0 if parsed == 0 else parsed


def main() -> None:
    if len(sys.argv) != 8:
        sys.exit("usage: row.py <run-id> <agent> <task> <wall-s> <tokens> <lines> <result>")
    run_id, agent, task, wall, tokens, lines, result = sys.argv[1:]
    row = {
        "run": run_id,
        "agent": agent,
        "task": task,
        "wall_s": seconds(wall),
        "tokens": counted(tokens),
        "lines": lines,
        "result": result,
    }
    # because: a NaN or an infinity is a number JSON cannot spell, and a row the
    # reader's parser refuses costs the whole file rather than the one row
    print(json.dumps(row, allow_nan=False))


if __name__ == "__main__":
    main()
