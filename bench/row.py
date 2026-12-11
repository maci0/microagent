"""One benchmark row, as the JSONL file bench/results.jsonl is written in.

    bench/row.py RUN_ID AGENT TASK WALL_S TOKENS LINES RESULT

A tracked Python file rather than a `python3 -c` inside `bench/run.sh`, so ruff
reads it and an editor does too. The caller appends the printed row to the file;
this writes nothing itself, so a write that failed is a failed pipeline rather
than a row the reader believes.

A field the run did not measure is JSON null rather than a 0 a reader would
charge a harness for. The `lines` column is text rather than a number, because
git's numstat answer is `+12/-3 (1 binary)`.

A spelling that is neither a measurement nor one of the two absent spellings
(`null`, `-`) -- `abc`, `+5`, `1e3`, an empty field, a count or duration past
`2**53 - 1` -- names no measurement either, and it is also not the absent field
the two spellings above name: written as absent beside measured rows it would
be dropped from every total without a reader seeing why, so this script names
it on stderr as deciding nothing while writing the field as absent, rather
than refusing a row whose other fields were measured. A row with no run id,
agent, or task names no measurement at all -- it would land in the file beside
measured rows and a reader grouping by run, agent, or task would silently drop it
from every total -- so it is refused whole, as `review_row.py` refuses one, as
is a `result` outside the verdict spellings `run.sh` passes (`pass`,
`fail(check=…,agent=…)`, and its harness errors), for the same reason. The
`lines` diff column is refused whole for the same reason: only run.sh's own
spellings (`+<added>/-<deleted>` with an optional ` (<n> binary)`, or `n/a`
when it could not count) may land, since any other spelling beside measured
rows is a diff no reader can total.
"""

from __future__ import annotations

import json
import math
import re
import sys

from counts import MAX_EXACT, counted

_MAX_EXACT_SPELLING = str(MAX_EXACT)
_LINES_RE = re.compile(r"\+([0-9]+)/-([0-9]+)(?: \(([0-9]+) binary\))?")
# The one `fail(...)` spelling run.sh emits, whole: `fail(check=<rc>,agent=<rc>)`
# with both exit codes spelled as plain counts inside the exact bound, so a
# reader extracting them cannot total a verdict nobody shaped. A prefix match
# filed `fail(check=`, `fail(check=garbage,agent=)` and
# `fail(check=0,agent=0)EXTRA` beside measured rows as verdicts no grouping
# counts -- the same silent drop the checks below refuse, one field over.
_FAIL_RE = re.compile(r"fail\(check=([0-9]+),agent=([0-9]+)\)")


def _count_ok(value: str) -> bool:
    return counted(value) is not None


def _is_fail_spelling(value: str) -> bool:
    match = _FAIL_RE.fullmatch(value)
    return match is not None and all(_count_ok(count) for count in match.groups())


def _is_plain_duration_spelling(value: str) -> bool:
    """Whether `value` is a plain ASCII duration spelling inside the exact bound."""
    if value in ("null", "-") or not value.isascii():
        return False
    body = value.removeprefix("-")
    whole, dot, fraction = body.partition(".")
    whole_digits = whole.lstrip("0") or "0"
    whole_len = len(whole_digits)
    oversized = whole_len > len(_MAX_EXACT_SPELLING) or (
        whole_len == len(_MAX_EXACT_SPELLING) and whole_digits > _MAX_EXACT_SPELLING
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


def held_duration(value: str) -> float | None:
    """`seconds`, naming a spelling that is neither a duration nor absent.

    `null` and `-` name a field nobody measured, and a duration `seconds`
    reads names the time it holds. Any other spelling (`abc`, `1e3`, `+5`, an
    empty field, a duration past `2**53 - 1`) is a caller that moved spellings
    upstream: `seconds` alone reads it as absent, which lands this row beside
    measured rows with the field silently dropped from every total. Named on
    stderr as deciding nothing, while still written absent: the row's other
    fields were measured, and refusing the whole row for one field would cost
    those beside a verdict nobody can classify.
    """
    if value in ("null", "-"):
        return None
    held = seconds(value)
    if held is not None:
        return held
    print(
        f"row.py: wall_s {value!r} is not a duration, -, or null, so it decides nothing and is written as absent",
        file=sys.stderr,
    )
    return None


def held_count(field: str, value: str) -> int | None:
    """`counted`, naming a spelling that is neither a count nor absent."""
    if value in ("null", "-"):
        return None
    held = counted(value)
    if held is not None:
        return held
    print(
        f"row.py: {field} {value!r} is not a count, -, or null, so it decides nothing and is written as absent",
        file=sys.stderr,
    )
    return None


def main() -> None:
    if len(sys.argv) != 8:
        sys.exit("usage: row.py <run-id> <agent> <task> <wall-s> <tokens> <lines> <result>")
    run_id, agent, task, wall, tokens, lines, result = sys.argv[1:]
    # A row with no run id or no agent names no measurement: it would land in
    # the file beside measured rows and a reader grouping by run or agent
    # would silently drop it from every total, the same drop an unrecognized
    # `result` spelling would cause in a reader grouping by it. The caller
    # passes a real id (`run_id` is stamped before any agent runs) and an
    # agent name from its own list, so an absent or blank one is a caller bug,
    # not an absent count.
    if not run_id.strip() or not agent.strip() or not task.strip():
        sys.exit("row.py: run id, agent, and task must all be named")
    # `result` is the row's verdict column, grouped on by every reader of
    # results.jsonl: `pass`, `fail(check=…,agent=…)`, and the harness-error
    # spellings run.sh passes for a measurement it could not take. An empty
    # or padded or unknown spelling lands in the file as a row no grouping
    # counts -- the same silent drop the run/agent check above refuses,
    # and the same refusal review_row.py makes for an unknown `verify`.
    if (
        result != "pass"
        and not _is_fail_spelling(result)
        and result
        not in (
            "prompt-error",
            "argv-error",
            "no-clock",
            "check-error",
            "setup-error",
            "commit-error",
        )
    ):
        sys.exit(f"row.py: result {result!r} is not pass, fail(...), or a known harness error")
    # `lines` is the row's diff column, grouped on by readers of
    # results.jsonl beside `result`: run.sh writes only `+<added>/-<deleted>`
    # (with ` (<n> binary)` for binary files) or `n/a` when it could not
    # count. Any other spelling (`garbage`, an empty field, a count past
    # `2**53 - 1` whose exact value a JSON double reader cannot spell)
    # would land beside measured rows as a diff nobody can total or
    # classify -- the same silent drop the run/agent/task and `result`
    # checks above refuse. Refusing costs the caller the row rather than
    # a diff figure that decides nothing.
    held_lines = None
    if lines == "n/a":
        held_lines = lines
    else:
        match = _LINES_RE.fullmatch(lines)
        if match is not None:
            added, deleted, binary = match.groups()
            if (
                _count_ok(added)
                and _count_ok(deleted)
                and (binary is None or _count_ok(binary))
            ):
                held_lines = lines
    if held_lines is None:
        sys.exit(
            f"row.py: lines {lines!r} is not +<added>/-<deleted>[( <binary> binary)] or n/a"
        )
    row = {
        "run": run_id,
        "agent": agent,
        "task": task,
        "wall_s": held_duration(wall),
        "tokens": held_count("tokens", tokens),
        "lines": held_lines,
        "result": result,
    }
    # because: a NaN or an infinity is a number JSON cannot spell, and a row the
    # reader's parser refuses costs the whole file rather than the one row
    print(json.dumps(row, allow_nan=False))


if __name__ == "__main__":
    main()
