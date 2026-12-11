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
# stale lock to clean up after a crash (the kernel drops it with the descriptor).
# It is taken only for the microseconds between the read and the append, so a
# copy waiting on it waits for another copy's append rather than for its
# benchmark. A filesystem that refuses `flock` (some network mounts do) has no
# fallback: the row is refused with exit 2 and nothing is appended, because an
# unlocked read-then-write can append a second row for one measurement and a
# duplicate a reader counts as a sample is worse than no row. A host whose
# results file cannot lock therefore reads as inconclusive here instead of as
# a completed measurement whose sample count a reader cannot trust.
#
# A process killed between the row's last byte and its newline leaves a tail with
# nothing ending it, and the append below would land on that same line: the row
# this call records and the fragment become one line no reader can parse, so the
# measurement is lost rather than recorded, and the file no reader can read past
# it is the file the next run appends to. The tail is therefore repaired before
# anything is compared or written, because the crash the rerun is recovering
# from is exactly what left it. A tail that is not a row is dropped; a whole row
# whose newline never landed is terminated instead, so it counts as the row that
# run already recorded and the repeat below is skipped rather than appended.
record_run_row() {
	# because: the row and the field names come from the caller as arguments, and
	# they reach the comparison as argv rather than interpolated into the program
	# because: a field name or a value carrying a quote would end the program
	# shellcheck disable=SC2016
	python3 -c '
import fcntl, json, os, sys, time

path, row_text, *fields = sys.argv[1:]
try:
    row = json.loads(row_text)
except (ValueError, RecursionError):
    print(
        "bench/rows.sh: this row is not JSON, so it cannot be recorded as one measurement and is refused (exit 2)",
        file=sys.stderr,
    )
    raise SystemExit(2) from None
run = row.get("run")
# A row with no run (or no identity fields at all) has no dedup identity:
# canon(None) matched any earlier run-less row on the same fields, so a
# second distinct measurement was silently dropped as a repeat, and a
# call naming no fields matched the first row of its run whatever it
# measured. Both are refused before the file is touched, as an
# unlockable file is below: no row recorded is a visible failure, a
# silently skipped measurement is a sample count nobody can recompute.
if not isinstance(row, dict) or "run" not in row or run is None or run == "" or not fields:
    print(
        "bench/rows.sh: this row names no run (or no identity fields), so it cannot be told from another measurement and is refused (exit 2)",
        file=sys.stderr,
    )
    raise SystemExit(2)
# A named identity field the row does not carry is the same fault one
# field later: canon(None) for the missing task matched any earlier
# task-less row of this run, so a second distinct measurement was
# silently dropped as a repeat (exit 0, no row) while a later row
# carrying the task appended beside it, and the group a reader takes
# held a sample count nobody chose. A present null is a value a writer
# spells deliberately, so only absence refuses, as absence of run does
# above.
missing = [name for name in fields if name not in row]
if missing:
    print(
        "bench/rows.sh: this row names no "
        + ", ".join(missing)
        + ", so it cannot be told from another measurement and is refused (exit 2)",
        file=sys.stderr,
    )
    raise SystemExit(2)


def canon(value):
    # The dedup key spells a value with its JSON type attached, because
    # Python equality alone merges distinct JSON numbers and booleans:
    # 1, 1.0 and true compare equal here, so a repeat spelled agent=true
    # was skipped as the row already recorded under agent=1, and a first
    # row under one spelling silently dropped a different measurement
    # under another. The dumps spelling keeps them apart (1, 1.0, true,
    # and a quoted 1 are four keys), while a value respelled at the same
    # number (1e999 and Infinity both parse to the same float) stays one
    # key. Negative zero is folded to positive zero first: -0.0 and 0.0
    # are the same measurement, and dumps would otherwise spell the keys
    # apart and append the repeat as a second sample. The fold recurses:
    # a field value need not be a bare number (a list or object carrying
    # -0.0 spelled the keys apart just the same, so {"v": -0.0} and
    # {"v": 0.0} appended a second sample of one measurement). NaN needs
    # no handling: the parser hands back one shared NaN, dumps spells it
    # the same way on both sides, and the comparison below is on
    # spellings, never on the float itself.
    if isinstance(value, float) and value == 0:
        value = 0.0
    elif isinstance(value, list):
        value = [canon(item) for item in value]
        return "[" + ", ".join(value) + "]"
    elif isinstance(value, dict):
        parts = []
        for k in sorted(value):
            parts.append(json.dumps(k, ensure_ascii=False) + ": " + canon(value[k]))
        return "{" + ", ".join(parts) + "}"
    return json.dumps(value, sort_keys=True, ensure_ascii=False)


run_key = canon(run)
key = tuple(canon(row.get(name)) for name in fields)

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
    # whatever the read cursor is left at. A filesystem that cannot lock
    # refuses the row (exit 2) rather than appending unlocked: on it, the
    # read-then-write below can append a second row for one measurement,
    # and a duplicate a reader counts as a sample is worse than no row.
    #
    # The wait is bounded by an alarm, because an unbounded blocking flock has
    # no way out but the holder finishing: a holder stopped or wedged
    # mid-append holds the lock with its descriptor and every later copy waits
    # behind it forever, a bench hung on a recorder that takes microseconds.
    # Timing out refuses the row exactly as an unanswerable flock does (a
    # TimeoutError is an OSError, so the one refusal below covers both), so
    # the bound costs a failed recording on a wedged host and never a duplicate
    # on a slow one: 30 seconds is past the turn of any one copy under the
    # lock (a read and a flush of this file) by orders of magnitude, and well
    # inside the timeouts of a bench run beside it. The call keeps its
    # blocking spelling so the stand-in in bench/test_scripts.py still
    # replaces this one line; no apostrophe may appear anywhere in this
    # program, because the shell quoting it ends at the first one.
    import signal

    def timed_out(signum, frame):
        raise TimeoutError("timed out waiting for the results-file lock")

    # The caller timer is saved with the handler and put back, not zeroed:
    # zeroing it here silently cancelled a deadline the caller had armed
    # before this wait, so a run that armed its own alarm and then recorded
    # a row hung past the deadline it had set for itself. The time spent
    # waiting is elapsed from the saved value, not added to it: restoring
    # the saved value verbatim extended a 0.2s caller deadline to a fresh
    # 0.2s after a 0.05s lock wait, so the caller deadline drifted later
    # by every row recorded. The budget of the wait itself is the sooner
    # of the 30s above and the caller deadline that remains: arming 30s
    # over a 0.5s caller timer let the wait run to the holder finishing
    # (or to 30s) with the caller deadline unscored until the timer was
    # put back already due, so a caller deadline that passed during the
    # wait fired only after the wait ended, and a holder that never
    # finished held the caller past the deadline it set for itself.
    # SIGALRM is blocked while the timer is read and replaced, so the
    # caller alarm cannot fire with either handler half installed: a
    # deadline expiring in that window pends and runs on the unblock,
    # inside the try below, as the refusal it is.
    previous = None
    pending = (0.0, 0.0)
    started = time.monotonic()
    signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGALRM})
    try:
        pending = signal.getitimer(signal.ITIMER_REAL)
        budget = 30
        if pending[0] > 0:
            budget = min(budget, pending[0])
        previous = signal.signal(signal.SIGALRM, timed_out)
        started = time.monotonic()
        signal.setitimer(signal.ITIMER_REAL, budget)
        signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGALRM})
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
    except OSError:
        print(
            "bench/rows.sh: cannot lock the results file, so this row is "
            "refused (exit 2) rather than recorded without dedup",
            file=sys.stderr,
        )
        raise SystemExit(2) from None
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        if previous is not None:
            signal.signal(signal.SIGALRM, previous)
        if pending[0] > 0:
            remaining = pending[0] - (time.monotonic() - started)
            # A caller deadline that passed during the wait is due now,
            # not cancelled: arm the smallest positive value so its
            # handler fires on return rather than never.
            if remaining <= 0:
                remaining = 1e-6
            signal.setitimer(signal.ITIMER_REAL, remaining, pending[1])
        signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGALRM})


# Settled before the append open below can create the file: checking after
# that open always found it there, so a fresh results file never synced
# its parent directory entry.
created = not os.path.exists(path)
with open(path, "a+b") as handle:
    # The one descriptor is opened for append and read back from the start, so
    # the check and the append below are one step no other copy can interleave
    # with: a caller that opened for reading and then for appending would have
    # to take the lock twice, and the row could land between them. Binary, so
    # line offsets are byte counts and the file is scanned one line at a time:
    # the results files are append-only and never shrink, so reading one whole
    # per recorded row made every row cost the bytes of all rows before it.
    lock(handle)
    size = os.fstat(handle.fileno()).st_size
    # A crashed append left no newline after the last row it wrote, so the tail
    # is repaired before this call compares or writes anything: see the comment
    # above about what an append onto that fragment would cost. A tail that is a
    # whole row is the one a run recorded before it died, and terminating it is
    # what lets the comparison below find that row instead of writing a second.
    # Only the tail is read here: scan back from the end for its newline
    # instead of holding the file to find one line.
    if size:
        handle.seek(size - 1)
        if handle.read(1) != bytes([10]):
            cut = 0
            pos = size
            while pos > 0:
                start = max(0, pos - 8192)
                handle.seek(start)
                at = handle.read(pos - start).rfind(bytes([10]))
                if at != -1:
                    cut = start + at + 1
                    break
                pos = start
            handle.seek(cut)
            try:
                whole = json.loads(handle.read())
            except (ValueError, RecursionError):
                whole = None
            if isinstance(whole, dict):
                handle.seek(0, os.SEEK_END)
                handle.write(bytes([10]))
                handle.flush()
                os.fsync(handle.fileno())
            else:
                os.ftruncate(handle.fileno(), cut)
                handle.flush()
                os.fsync(handle.fileno())
    # The value spellings and whether the gate applies at all depend
    # only on `run`, never on the line, so they are built once here instead
    # of on every line of a long results file. The spellings are the
    # value dumps variants (raw, ascii-escaped, unescaped): a writer can
    # put any JSON whitespace around the separator, so the gate below
    # finds the run key and skips whitespace itself rather than matching
    # a finite list of spacings, where a hand-spaced row (several spaces
    # before the colon, say) gated past the comparison and its repeat
    # was appended beside it as a second sample of one measurement.
    # A spelling of the value outside these forms still reaches the
    # comparison: the scan below also parses a gated-out line carrying
    # a unicode or solidus escape, which is the only other spelling a
    # JSON writer can choose for a value or a key (a hex escape in
    # either case, an escaped solidus, a key spelled with an escape in
    # it). Without that fallback such a row gated past the comparison
    # and its repeat was appended beside it as a second sample.
    # Quotes are chr(34) because no apostrophe may appear in this program
    # (see the lock above).
    run_forms = None
    key_at = chr(34) + "run" + chr(34)
    if isinstance(run, str):
        quote = chr(34)
        run_forms = tuple(dict.fromkeys((
            quote + run + quote,
            json.dumps(run, ensure_ascii=False),
            json.dumps(run),
        )))

    def carries_run(line):
        # Whether the text spells this run as the value of a run key, at
        # any spacing the separator allows. Every occurrence of the key
        # is tried, so the word inside another field value costs a parse
        # below rather than hiding the row after it. A false answer skips
        # the parse; a true one only sends the line to the comparison,
        # which decides on the parsed row. The key spelling is built once
        # above with the run forms, where building it per line was a
        # concat per line of a long results file.
        start = 0
        while True:
            at = line.find(key_at, start)
            if at == -1:
                return False
            pos = at + len(key_at)
            while pos < len(line) and line[pos] in " \t\r":
                pos += 1
            if pos < len(line) and line[pos] == ":":
                pos += 1
                while pos < len(line) and line[pos] in " \t\r":
                    pos += 1
                if any(line.startswith(form, pos) for form in run_forms):
                    return True
            start = at + len(key_at)
    # Byte forms of the run gate: a line from another run is skipped on
    # bytes without decoding it, because decoding every line of a long
    # results file cost more than the gate it fed (measured: decode per
    # line was ~2.5x the bytes gate on 20k rows). Only a line the gate
    # sends to the comparison is decoded, below.
    run_forms_b = None
    key_at_b = chr(34).encode("utf-8") + b"run" + chr(34).encode("utf-8")
    if run_forms is not None:
        run_forms_b = tuple(form.encode("utf-8") for form in run_forms)

    def carries_run_b(raw):
        start = 0
        while True:
            at = raw.find(key_at_b, start)
            if at == -1:
                return False
            pos = at + len(key_at_b)
            while pos < len(raw) and raw[pos:pos + 1] in (b" ", b"\t", b"\r"):
                pos += 1
            if pos < len(raw) and raw[pos:pos + 1] == b":":
                pos += 1
                while pos < len(raw) and raw[pos:pos + 1] in (b" ", b"\t", b"\r"):
                    pos += 1
                if any(raw.startswith(form, pos) for form in run_forms_b):
                    return True
            start = at + len(key_at_b)

    # The escape spellings the scan below tests on every gated-out line,
    # built once here with the run forms they sit beside: spelling them per
    # line encoded and concatenated on every line of a long results file,
    # the same per-line rebuild the run forms above were hoisted to avoid.
    backslash = chr(92)
    esc_u_b = backslash.encode("utf-8") + b"u"
    esc_solidus_b = backslash.encode("utf-8") + b"/"
    esc_u = backslash + "u"
    esc_solidus = backslash + "/"

    handle.seek(0)
    for raw_line in handle:
        # isspace() without the strip() copy: a whitespace-only line is the
        # only one strip() empties, and isspace() answers that on the bytes
        # already read instead of allocating a stripped copy of every line.
        if not raw_line or raw_line.isspace():
            continue
        # Fast path: a string run gated out on raw bytes skips the decode
        # entirely. A gated-out line carrying an escape still falls
        # through to the decoded check below, exactly as before.
        if run_forms_b is not None and not carries_run_b(raw_line):
            if esc_u_b not in raw_line and esc_solidus_b not in raw_line:
                continue
        # utf-8-sig: a byte order mark at the head of the file decodes
        # away rather than staying prefixed to the first row, where it
        # made that row unparseable below and its repeat was appended
        # beside it as a second sample of one measurement. A mark
        # anywhere else is data and is left alone, as sig leaves it.
        line = raw_line.decode("utf-8-sig", errors="replace")
        # A line from another run cannot be this run row, so most lines of a
        # long results file are never this row and never parsed. The gate
        # reads the run off the raw text before any parse: a line that does
        # not spell this run as a run value, at any separator spacing, is
        # another run, and a line that does is parsed and compared below.
        # A gated-out line carrying a unicode or solidus escape is parsed
        # anyway only where the escape could spell this run or its key:
        # an escape elsewhere in the line (a task name with a slash, say)
        # cannot hide this run, and parsing every such line made each
        # recorded row re-parse every escaped line of a long results
        # file. The gated-out parse is therefore kept for lines whose
        # escapes could be the key or the value spelling (a hex escape
        # in either case, an escaped solidus, an escaped key), which a
        # writer can emit for any field, and skipped where no escape
        # sits beside the key: there the plain gate already decided.
        if run_forms is not None and not carries_run(line):
            if esc_u not in line and esc_solidus not in line:
                continue
            at = line.find(key_at)
            if at == -1:
                # No plain key spells here, so an escaped key is the
                # only spelling that could hide this run: parse it.
                pass
            else:
                # A plain key with no escape between it and the value
                # was already gated out above; escapes later in the
                # line cannot change that answer.
                tail = line[at + len(key_at):]
                colon = tail.find(":")
                if colon == -1:
                    continue
                # The window after the colon covers a whole spelling of this
                # run, not a fixed 64 chars: a run id past that (clock-and-pid
                # ids and caller BENCH_RUN_IDs both pass 64 here) spelled with
                # an escape beyond char 64 gated past the parse below, so its
                # rerun appended a second sample of one measurement. One code
                # point spells at most 12 chars (a surrogate pair), so this
                # run spelled with escapes is at most 12 * len(run) plus its
                # quotes; an escape past the window cannot be part of it.
                if backslash not in tail[:colon + 1] and backslash not in tail[colon + 1:colon + 13 + 12 * len(run)]:
                    continue
        try:
            row_ = json.loads(line)
        except (ValueError, RecursionError):
            continue
        # Compared as found rather than collected: a matching row ends the
        # scan, and rows after it cost nothing, where collecting first read
        # the whole file however early the row of this run sat in it.
        if (
            isinstance(row_, dict)
            and canon(row_.get("run")) == run_key
            and tuple(canon(row_.get(name)) for name in fields) == key
        ):
            # A repair above already synced its write before this exit, so the
            # row found here is durable either way: the flush and sync that
            # made it so ran before the comparison that found it.
            sys.exit(0)
    handle.write((row_text + chr(10)).encode("utf-8"))
    handle.flush()
    # The flush above puts the row in the kernel page cache, where every later
    # reader in this boot sees it, and the close that ends the with block takes
    # no further step: a power loss between the flush and the disk taking the
    # bytes loses a row this call already reported as recorded, beside the
    # committed rows it extends. The session log in src/session.zig syncs every
    # record for the same reason; this recorder is the other durable append in
    # the tree and owes the same flush, once per row, before it returns. A
    # repair write above is synced at the point it is made, so a repair whose
    # row turns out to be this run row is durable before the exit above.
    os.fsync(handle.fileno())
    if created:
        # The file sync covers the bytes, not the directory entry that names
        # them when this call created the file: a power loss there loses the
        # whole results file with the row in it. Sync the parent directory
        # once, on creation only, the way the session log syncs its entry on
        # the first record alone. A directory that cannot be synced is a host
        # whose entries are durable by construction or not at all, and the
        # file sync above is the whole guarantee there.
        try:
            dir_fd = os.open(os.path.dirname(os.path.abspath(path)), os.O_RDONLY)
        except OSError:
            pass
        else:
            try:
                os.fsync(dir_fd)
            except OSError:
                pass
            finally:
                os.close(dir_fd)
' "$@"
}