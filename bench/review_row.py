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
it is a verdict rather than a count.
"""

from __future__ import annotations

import json
import sys

from counts import counted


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
        "passed": counted(passed),
        "failed": counted(failed),
        "changed_files": counted(changed),
        "wall_s": counted(wall),
        "tokens": counted(tokens),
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
        "rc": counted(rc),
    }
    print(json.dumps(row))


if __name__ == "__main__":
    main()
