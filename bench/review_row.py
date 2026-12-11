"""One review-loop row, as the JSONL file bench/gauntlet-results.jsonl is written in.

    bench/review_row.py RUN_ID AGENT PASSED FAILED CHANGED_FILES WALL_S TOKENS VERIFY RC

A tracked Python file rather than a `python3 -c` inside `bench/gauntlet.sh`, so
ruff reads it and an editor does too. The caller appends the printed row to the
file; this writes nothing itself, so a write that failed is a failed pipeline
rather than a row the reader believes.

`null` and `-` are the two spellings of a count the run did not take: `null` is
what the shell passes for a field it never measured, and `-` is the spelling the
`case` statements above a call use for a value that is absent or not a number.
Neither is 0, and reading either as 0 writes a review that found nothing into a
file readers group and compare. `verify` is text (`ok`, `FAILED` or `-`), because
it is a verdict rather than a count. A spelling that is neither a count nor
one of those two absent spellings (`abc`, `1.5`, `+5`, an empty field, a count
past `2**53 - 1`) names no measurement either, and it is also not the
absent field the two spellings above name: written as absent beside measured
rows it would be dropped from every total without a reader seeing why, so
this script names it on stderr as deciding nothing while writing the field
as absent, rather than refusing a row whose other fields were measured.
"""

from __future__ import annotations

import json
import sys

from counts import counted


def held_count(field: str, value: str) -> int | None:
    """`counted`, naming a spelling that is neither a count nor absent.

    `null` and `-` name a field nobody measured, and a plain decimal spelling
    inside `2**53 - 1` names the count it holds. Any other spelling (`abc`,
    `1.5`, `+5`, an empty field, a count past the bound) is a caller that
    moved spellings upstream: `counted` alone reads it as absent, which
    lands this row beside measured rows with the field silently dropped from
    every total, the same drop an unrecognized `verify` spelling causes
    below. Named on stderr as deciding nothing, while still written absent:
    the row's other fields were measured, and refusing the whole row for one
    field would cost those beside a verdict nobody can classify.
    """
    if value in ("null", "-"):
        return None
    if value.isascii() and value.isdigit():
        count = counted(value)
        if count is not None:
            return count
    print(
        f"review_row.py: {field} {value!r} is not a count, -, or null, so it decides nothing and is written as absent",
        file=sys.stderr,
    )
    return None


def main() -> None:
    if len(sys.argv) != 10:
        sys.exit(
            "usage: review_row.py <run-id> <agent> <passed> <failed> <changed-files> <wall-s> <tokens> <verify> <rc>"
        )
    run_id, agent, passed, failed, changed, wall, tokens, verify, rc = sys.argv[1:]
    # A row with no run id or no agent names no measurement: it would land in
    # the file beside measured rows and a reader grouping by run or agent
    # would silently drop it from every total, the same drop an unrecognized
    # `verify` spelling would cause. The caller passes a real id (`run_id`
    # is stamped before any agent runs) and an agent name from its own list,
    # so an absent or blank one is a caller bug, not an absent count.
    if not run_id.strip() or not agent.strip():
        sys.exit("review_row.py: run id and agent must both be named")
    row = {
        "run": run_id,
        "agent": agent,
        "passed": held_count("passed", passed),
        "failed": held_count("failed", failed),
        "changed_files": held_count("changed_files", changed),
        "wall_s": held_count("wall_s", wall),
        "tokens": held_count("tokens", tokens),
        # `verify` is a verdict, not a count, and only the spellings the
        # caller writes (`ok`, `FAILED`) may land in the file as one: an
        # unrecognized spelling that passed through (a misspelled `ok`, a
        # stray `null` from a field that did not run) read beside those two
        # as a third, uncounted verdict a reader grouping by it would
        # silently drop from both the pass and the fail totals. Refusing
        # the row costs the caller the whole row rather than a verdict
        # nobody can classify.
        "verify": None
        if verify in ("null", "-")
        else verify
        if verify in ("ok", "FAILED")
        else sys.exit(f"review_row.py: verify {verify!r} is not ok, FAILED, -, or null"),
        "rc": held_count("rc", rc),
    }
    print(json.dumps(row))


if __name__ == "__main__":
    main()
