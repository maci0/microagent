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

from counts import MAX_EXACT, counted

_MAX_EXACT_SPELLING = str(MAX_EXACT)


def _is_plain_duration_spelling(value: str) -> bool:
    """Whether `value` is a plain ASCII duration spelling inside the exact bound."""
    if value in ("null", "-") or not value.isascii():
        return False
    body = value.removeprefix("-")
    whole, dot, fraction = body.partition(".")
    whole_digits = whole.lstrip("0") or "0"
    oversized = len(whole_digits) > len(_MAX_EXACT_SPELLING) or (
        len(whole_digits) == len(_MAX_EXACT_SPELLING) and whole_digits > _MAX_EXACT_SPELLING
    )
    # A whole part longer than 309 digits overflows a double whatever the
    # fraction holds, so the parse in `seconds` would only spell `inf` to
    # reject: 10**309 is already past the largest finite double, and a
    # longer spelling is larger still. It reads as absent without it.
    return not (not whole.isdigit() or oversized or (dot and not fraction.isdigit()) or len(whole_digits) > 309)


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
    non-ASCII decimal digits, and spellings `%.1f` never emits (`1e3`,
    `.5`, `5.`), none of which a duration field ever held, so each reads
    as absent rather than as a measurement nobody made. `-0.0` -- what
    `%.1f` prints for a gap under a twentieth of a second read backwards
    -- is zero, and is written as `0.0` rather than `-0.0`, a spelling no
    duration reader should have to special-case.

    A whole part past `2**53 - 1` is absent for the reason `counts.counted`
    gives one: the JSON readers of these rows hold numbers as IEEE-754
    doubles, which cannot spell every integer past that bound, so
    `9007199254740993.0` read back as `9007199254740992.0` -- a duration a
    second shorter than the one spelled, beside real durations in every
    mean it joins. The bound is checked on the spelling, leading zeros
    aside, before `float()` rounds it away -- and on the parsed value
    after, because a fraction at the bound rounds the other way:
    `9007199254740991.5` spells a whole part inside it and parses to
    `9007199254740992.0`, past it, which is absent for the same reason.
    """
    if not _is_plain_duration_spelling(value):
        return None
    try:
        parsed = float(value)
    except ValueError:
        return None
    if not math.isfinite(parsed) or parsed < 0 or abs(parsed) > MAX_EXACT:
        return None
    # A spelling too small for a double (`0.` then 400 zeros and a `1`)
    # parses to `0.0`, which no numeric check above can see: without its
    # spelling checked it would read as a measured `0.0` beside the
    # genuine zeros (`0.0`, and the `-0.0` a gap under a twentieth of a
    # second read backwards spells), though it measured a nonzero --
    # if unrepresentably small -- duration. The negative twin is no
    # measurement for the `< 0` reason above; the positive one is no
    # measurement because a duration the double cannot spell is not
    # the zero beside it.
    if parsed == 0 and any(c not in "0.-" for c in value):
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
