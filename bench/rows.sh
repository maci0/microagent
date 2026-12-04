# shellcheck shell=sh
# Appending one measurement row to a committed JSONL results file, once per
# logical run, as a sourced shell function. Not meant to be run.
#
#   record_run_row FILE ROW FIELD...   append ROW unless this run already
#                                     recorded one over the same FIELD values
#
# ROW is the whole line already JSON-escaped by whatever built it, and FIELDs
# name the fields that identify the measurement: the agent and the task for the
# harness benchmark, the agent for the usefulness one. The `run` field is not
# named here; it is part of the identity and is read from the row.
#
# The results files are append-only and committed, and every row of one
# invocation carries the same `run` so a reader can take that invocation's rows
# as a group. That grouping is the whole reason the field exists, and it holds
# only while a run contributes one row per measurement: a retry, a crash and a
# restart, a second shell running the same script, or a caller that passes
# `BENCH_RUN_ID` to name a logical run each append a second row under that same
# `run`, and every one of those rows is one measurement counted twice. A mean
# taken over the group is then a mean over a number of samples nobody chose, and
# the count the reader can check does not match what was measured once.
#
# The comparison is on (run, FIELD values) rather than on the line, because a
# repeat of one measurement is rarely byte-identical to the first: the wall time
# and the token count move with the machine's load, and two lines differing in
# `wall_s` are the same measurement run twice, not two measurements. Comparing
# whole lines would let the duplicate through whenever anything but the identity
# moved, which is almost always. A row whose `run` differs is never this run's
# and is never skipped, so a re-measurement with the default clock-and-pid `run`
# is a new row beside the old one, grouped by its own run the way the reader
# groups it.
#
# Skipped, not replaced: the row already there is this run's answer to that
# measurement, and a later row would let the tail of a script rewrite a file it
# is partway through writing. The first row is what one run measured.
#
# The read and the append happen under one exclusive `flock` on the file itself,
# which is what makes the pair above hold for a duplicate that arrives while the
# first copy is still recording. Without it the two steps are a read-then-write:
# two copies of the same script running at once both read the file, both find
# the row absent, and both append, which is two rows for one measurement and the
# state this function exists to prevent. Two invocations share one run name only
# when a caller set `*_RUN_ID` itself, and a caller who did that is exactly the
# one that restarted a crashed run and is racing nothing, or is running two
# copies and racing everything.
#
# The lock is `fcntl`, not a daemon and not a lock file: the file is what the
# append is serialized on, so there is no second piece of state to leak and no
# stale lock to clean up after a crash (the kernel drops it with the descriptor,
# and a process killed mid-append leaves at most the partial line the reader
# above already skips). It is taken only for the microseconds between the read
# and the append, so a copy waiting on it waits for another copy's append rather
# than for its benchmark. A filesystem that refuses `flock` (some network mounts
# do) falls back to the unlocked read-then-write this had before: a duplicate
# row on such a host is the outcome there, and losing every row on it would be
# worse than the duplicate.
record_run_row() {
	# because: the row and the field names come from the caller as arguments, and
	# they reach the comparison as argv rather than interpolated into the program
	# because: a field name or a value carrying a quote would end the program
	# shellcheck disable=SC2016
	python3 -c '
import fcntl, json, sys

path, row_text, *fields = sys.argv[1:]
row = json.loads(row_text)
run = row.get("run")
key = tuple(row.get(name) for name in fields)

# A line that is not a JSON object is skipped rather than raised on. The file is
# append-only and a run can die between the newline and the row, so a crashed
# append or a half-written line from an editor leaves a line no reader can parse
# beside rows that are fine. A line that cannot be read cannot be the row of this
# run, so it is passed over; failing here instead made every later run of the
# script exit nonzero and record nothing, which is a benchmark that stops
# converging on the tree it measures until someone edits the results file by hand.


def lock(handle):
    # Held until the descriptor closes, which is after the append is flushed:
    # the mode opens for append, so the write below lands at the end of the file
    # whatever the read cursor is left at. A filesystem that cannot lock is not
    # an error: see the comment above.
    try:
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
    except OSError:
        pass


existing = []
with open(path, "a+", encoding="utf-8") as handle:
    # The one descriptor is opened for append and read back from the start, so
    # the check and the append below are one step no other copy can interleave
    # with: a caller that opened for reading and then for appending would have
    # to take the lock twice, and the row could land between them.
    lock(handle)
    handle.seek(0)
    for line in handle:
        if not line.strip():
            continue
        try:
            row_ = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(row_, dict):
            existing.append(row_)
    if any(
        other.get("run") == run and tuple(other.get(name) for name in fields) == key
        for other in existing
    ):
        sys.exit(0)
    handle.write(row_text + "\n")
    handle.flush()
' "$@"
}