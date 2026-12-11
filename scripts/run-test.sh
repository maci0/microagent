#!/bin/sh
# One test run with its skips counted in the open.
#
# A test that returns error.SkipZigTest passes, and Zig reports it only as
# "(N skipped)" inside a Build Summary line that a cached run does not print
# at all. A full gate run on a machine without rg or ast-grep therefore
# stayed green over the search and ast delegation tests: the runner counted
# the skips as passes and nothing in the run's own lines said how many tests
# ran nothing, or why. Capturing the run and printing it afterwards would
# give the count late and lose the interleaving a failure needs, so the run
# streams through a brief hold instead: its output is captured as it runs
# and echoed once it ends with its exit status intact, then the skip lines
# are counted and repeated with their reasons, and the last lines name the
# total out loud, pass or fail. The wrapper's exit status is the zig run's
# own, so a red suite still stops the gate at the step that failed.
#
# The cause is read from PATH when this script starts, before the run can
# mask it: a delegation tool absent here is why its tests skip. Everything
# else that could skip is not guessed at: its own "skipped:" line already
# names the host feature it lacks, and the summary repeats those lines so
# the count and the causes sit together.
#
# Usage: run-test.sh <command...>
#
# Refuse a zig test run that ran no test binary (exit 2), never pass it:
# the wrapped status alone reads green over a `zig` shim that prints the
# summary and runs nothing, or a filter that matched an empty binary --
# fewer results than cases. The refusal applies only where the command
# is recognisably a zig test invocation (`zig ... test...`, by argv);
# any other command is a generic skip-counting wrapper (the self-test
# drives it with synthetic `sh -c` commands) and keeps the wrapped
# status, because it decides nothing about zig output. Where it does
# apply, the wrapper requires the `steps succeeded` summary plus at
# least one per-binary `run test` line (timed or cached) before it
# trusts the status.
set -eu

test "${1:-}" != "" || { echo "usage: run-test.sh <command...>" >&2; exit 2; }

# Whether the wrapped command is a zig test run, read off argv before it
# runs: the basename of $1 is `zig` (or a path to it) and some later word
# is `test` or `test-sanitize`, or names the test filter
# (`-Dtest-filter=...`, or the spaced `-Dtest-filter` whose value is the
# next word). The filter spelling matters: `zig build -Dtest-filter=test`
# promises a test run with no step word at all, and reading only whole
# `test` words let a shim printing nothing pass this wrapper green over
# zero binaries -- the no-work pass the refusal below exists to refuse.
# A generic command (`sh -c ...`) never matches, so the refusal below
# cannot turn a non-zig command's output into a verdict about tests it
# never ran.
is_zig_test=0
case "${1##*/}" in
zig | zig.exe)
  for _word in "$@"; do
    case "$_word" in
    test | test-sanitize | -Dtest-filter | -Dtest-filter=*) is_zig_test=1 ;;
    esac
  done
  ;;
esac

missing=
for tool in rg ast-grep; do
  command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done

tmp="$(mktemp)"
trap 'rm -f "$tmp" "$tmp.reasons"; rm -f "$tmp.timed"' EXIT

status=0
if "$@" > "$tmp" 2>&1; then status=0; else status=$?; fi
cat "$tmp"

# One pass over the run's output for every fact this wrapper reads off it:
# the skipped lines, the cached count, the timed `run test` lines, the
# summary's presence, and whether any line named tests or only zeros.
# Reading the whole file once per fact (nine greps before) re-read the
# largest output the gate produces that many times over bytes unchanged
# since the run ended. The pass is plain shell pattern matching over the
# file's lines -- no new tool, so the minimal PATH this script already
# tolerates (see the self-test: `grep`, `cat`, and no `awk` or `sed`)
# needs nothing new, and the scan reads the file once rather than nine
# greps reading it each. A scan that cannot read the file whole fails
# its exit, which refuses exactly as a failed grep refused before,
# rather than being zeroed into "no skips", the silent full-coverage
# verdict this wrapper exists to prevent. The counts are taken from the
# same pass that holds the lines beside them, so they can never disagree
# the way nine separate reads could when one grep died midway.
: > "$tmp.reasons"
: > "$tmp.timed"
skips=0
cached=0
has_steps=0
has_zero=0
has_work=0
scan_rc=0
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
  'skipped: '*)
    skips=$((skips + 1))
    printf '%s\n' "$line" >> "$tmp.reasons"
    ;;
  esac
  case "$line" in
  *'run test cached'*) cached=$((cached + 1)) ;;
  esac
  case "$line" in
  '+'*'run test '*)
    printf '%s\n' "$line" >> "$tmp.timed"
    ;;
  '|'*'run test '*)
    printf '%s\n' "$line" >> "$tmp.timed"
    ;;
  '+'*'run test')
    printf '%s\n' "$line" >> "$tmp.timed"
    ;;
  '|'*'run test')
    printf '%s\n' "$line" >> "$tmp.timed"
    ;;
  esac
  case "$line" in
  *'steps succeeded'*) has_steps=1 ;;
  *'run test 0 pass (0 total)'*) has_zero=1 ;;
  *'run test cached'* | *'run test success'*) has_work=1 ;;
  *'run test '*[1-9]*' pass'*) has_work=1 ;;
  esac
done < "$tmp" || scan_rc=$?
if [ "$scan_rc" -ne 0 ]; then
  echo "tests: the skipped count could not be taken (scan failed), so this run decides nothing about skips" >&2
  exit 2
fi
case "$skips" in
'' | *[!0-9]*)
  echo "tests: the skipped count could not be read ($skips), so this run decides nothing about skips" >&2
  exit 2
  ;;
esac
case "$cached" in
'' | *[!0-9]*)
  echo "tests: the cached count could not be read ($cached), so this run decides nothing about cache coverage" >&2
  exit 2
  ;;
esac

if [ "$skips" -gt 0 ]; then
  echo "tests: $skips skipped"
  if [ -s "$tmp.reasons" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      printf '  %s\n' "$line"
    done < "$tmp.reasons"
  fi
  if [ -n "$missing" ]; then
    echo "tests: not on PATH:$missing, so the delegation tests for those tools ran nothing; install them (see 'make preflight') and rerun to cover those paths"
  else
    echo "tests: the skips above name a host feature this machine lacks; they are counted here so the run does not read as full coverage"
  fi
fi

# A cached run prints no per-test line at all, skips included, so the count
# above over a cached run covers the log this run holds, which is empty of
# skips. The summary says which happened, so a warm cache's silence is not
# mistaken for a counted zero. The count is of `run test cached` lines, one
# per test binary this invocation ran: the suite has several, and a binary
# whose inputs all hit is cached while its neighbour re-ran and printed its
# skips, so naming "cached" without how many hid which half was reused.
if [ "$cached" -gt 0 ]; then
  echo "tests: $cached run(s) cached, so no per-test output was produced for those; this run says nothing about skips after the last uncached execution of a cached binary"
fi
# The test step keeps its own records the same way `make check` does: each
# binary's line carries its wall time, the field after the step's totals, so
# a cache hit (no time at all) and a re-run that grew are read off the same
# line. Naming the cached count above is what keeps a missing time from
# reading as a zero-second step that was compared against nothing.
#
# Refuse a zig test run with no verdict behind it before trusting
# `status` (see the header): a passing zig invocation whose output holds
# no `steps succeeded` summary ran no test step this wrapper can name
# (a shim `zig`, a wrong subcommand, an empty capture), and one whose
# summary names no `run test` binary line ran none either. Exit 2 is the
# wrapper's own refusal, distinct from the run's status, so a no-work
# pass cannot merge as a measured pass. A non-zig command keeps the
# wrapped status and the skip counting above, as the self-test drives.
#
# A failing zig run keeps its own status instead: it already decided
# fail, and replacing it with 2 both loses which failure it was and
# reads, beside the refusals above, as this wrapper's undecided run
# rather than the suite's verdict. So the no-work refusal applies only
# where the run passed (`status` 0); a red run exits red whatever its
# summary held. The one exception is a passing run whose every
# `run test` line names zero tests (`run test 0 pass (0 total)`): a
# filter matching nothing still prints a binary line and a succeeded
# summary and exits 0, so the line check above passes it while zero
# cases ran -- fewer results than cases. It is refused, but only on
# that exact spelling: a cached line carries no count and proves a
# binary ran in an earlier invocation, and `run test success` carries
# no count either, so neither is read as zero. A run mixing a zero line
# with a counted or cached line ran work and keeps its verdict.
if [ "$is_zig_test" -eq 1 ]; then
  if [ "$status" -ne 0 ]; then
    # A failing run decides fail on its own; the timed-line repeat
    # below still follows a succeeded summary, and the exit stays the
    # run's.
    :
  else
    # `has_steps` and the timed lines are the one-pass facts above: the
    # summary's presence was read in the same pass as every other fact,
    # so these branches are indexed checks, not fresh reads of the file.
    if [ "$has_steps" != 1 ]; then
      echo "tests: this zig test run printed no 'steps succeeded' summary, so it ran no test step this wrapper can name and decides nothing" >&2
      exit 2
    fi
    if [ ! -s "$tmp.timed" ]; then
      echo "tests: the summary names no 'run test' binary line, so no test binary ran and this run decides nothing" >&2
      exit 2
    fi
    # Zero tests on every line: at least one `run test` line exists
    # (checked above), so require no uncounted line beside the zeros.
    if [ "$has_zero" = 1 ] && [ "$has_work" != 1 ]; then
      echo "tests: this zig test run names no test on any 'run test' line (0 pass of 0 total), so it ran no test and decides nothing" >&2
      exit 2
    fi
  fi
fi
if [ "$has_steps" = 1 ]; then
  # No line matched: the empty file above is read correctly as no
  # per-binary time lines, same as before.
  timed="$tmp.timed"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    *' run test cached'*) continue ;;
    esac
    printf 'tests: %s\n' "$line"
  done < "$timed"
  rm -f "$timed"
fi

exit "$status"
