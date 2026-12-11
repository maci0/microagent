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
set -u

test "${1:-}" != "" || { echo "usage: run-test.sh <command...>" >&2; exit 2; }

missing=
for tool in rg ast-grep; do
  command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done

tmp="$(mktemp)"
trap 'rm -f "$tmp" "$tmp.reasons" "$tmp.count"; rm -f "$tmp.cached"' EXIT

status=0
if "$@" > "$tmp" 2>&1; then status=0; else status=$?; fi
cat "$tmp"

grep -c '^skipped: ' "$tmp" > "$tmp.count" || true
skips=0
IFS= read -r skips < "$tmp.count" || skips=0
case "$skips" in
'' | *[!0-9]*) skips=0 ;;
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
# mistaken for a counted zero.
if grep -q 'run test cached' "$tmp"; then
  echo "tests: run test cached, so no per-test output was produced this run; this run says nothing about skips after the last uncached execution"
fi

exit "$status"
