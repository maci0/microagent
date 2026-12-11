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
set -eu

test "${1:-}" != "" || { echo "usage: run-test.sh <command...>" >&2; exit 2; }

missing=
for tool in rg ast-grep; do
  command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done

tmp="$(mktemp)"
trap 'rm -f "$tmp" "$tmp.reasons" "$tmp.count"; rm -f "$tmp.cached"; rm -f "$tmp.timed"' EXIT

status=0
if "$@" > "$tmp" 2>&1; then status=0; else status=$?; fi
cat "$tmp"

# `|| grep_rc=$?` keeps the zero-match exit 1 from killing the script
# under `set -e` before the count is read: a grep that finds nothing
# still prints its zero, and only an exit past 1 is a failed count.
grep_rc=0
grep -c '^skipped: ' "$tmp" > "$tmp.count" || grep_rc=$?
# grep exits 1 when the count is zero and still prints that zero, and 2 on
# an error. Only the printed zero is a count: a failed grep that left the
# file empty -- or, worse, a partial count from a grep that died midway --
# must refuse here rather than be zeroed below into "no skips", which is
# the silent full-coverage verdict this wrapper exists to prevent.
if [ "$grep_rc" -gt 1 ] || [ ! -s "$tmp.count" ]; then
  echo "tests: the skipped count could not be taken (grep failed), so this run decides nothing about skips" >&2
  exit 2
fi
skips=0
IFS= read -r skips < "$tmp.count" || skips=0
case "$skips" in
'' | *[!0-9]*)
  echo "tests: the skipped count could not be read ($skips), so this run decides nothing about skips" >&2
  exit 2
  ;;
esac

if [ "$skips" -gt 0 ]; then
  echo "tests: $skips skipped"
  if grep '^skipped: ' "$tmp" > "$tmp.reasons"; then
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
grep_rc=0
grep -c 'run test cached' "$tmp" > "$tmp.cached" || grep_rc=$?
if [ "$grep_rc" -gt 1 ] || [ ! -s "$tmp.cached" ]; then
  echo "tests: the cached count could not be taken (grep failed), so this run decides nothing about cache coverage" >&2
  exit 2
fi
cached=0
IFS= read -r cached < "$tmp.cached" || cached=0
case "$cached" in
'' | *[!0-9]*)
  echo "tests: the cached count could not be read ($cached), so this run decides nothing about cache coverage" >&2
  exit 2
  ;;
esac
if [ "$cached" -gt 0 ]; then
  echo "tests: $cached run(s) cached, so no per-test output was produced for those; this run says nothing about skips after the last uncached execution of a cached binary"
fi
# The test step keeps its own records the same way `make check` does: each
# binary's line carries its wall time, the field after the step's totals, so
# a cache hit (no time at all) and a re-run that grew are read off the same
# line. Naming the cached count above is what keeps a missing time from
# reading as a zero-second step that was compared against nothing.
if grep -q 'steps succeeded' "$tmp"; then
  # No pipeline here runs under pipefail, so the grep's status is read by
  # holding its lines first and walking the file: a grep that found nothing
  # is an empty file to walk, and one that failed is the same empty array, so
  # neither prints a timed line this run never had.
  timed="$tmp.timed"
  grep_rc=0
  grep -E '^[+|].*run test( |$)' "$tmp" > "$timed" || grep_rc=$?
  if [ "$grep_rc" -gt 1 ]; then
    echo "tests: the timed lines could not be read whole (grep failed), so this run decides nothing about step times" >&2
    exit 2
  fi
  if [ "$grep_rc" -eq 1 ] && [ -s "$timed" ]; then
    # grep found nothing yet wrote lines: the read is torn, so the lines
    # held are not the whole set and must not be printed as if they were.
    echo "tests: the timed lines could not be read whole (grep failed), so this run decides nothing about step times" >&2
    exit 2
  fi
  # No line matched: grep's no-match is the empty file above, read
  # correctly as no per-binary time lines, same as before.
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    *' run test cached'*) continue ;;
    esac
    printf 'tests: %s\n' "$line"
  done < "$timed"
  rm -f "$timed"
fi

exit "$status"
