#!/bin/sh
# That run-test.sh counts its skips out loud, keeps the run's own exit
# status, and names its cache, asked over synthetic commands rather than
# over the suite.
#
# The wrapper exists because a SkipZigTest passes and a cached run prints
# no per-test line at all, so a green run could say nothing about how many
# tests ran nothing. The way that regresses is a wrapper that keeps the
# passing path and drops one of the loud paths: the summary line, the
# per-reason repeat, the cached line, or the exit status. Each case below
# pins one of them, over the same three facts the real run gives: output
# lines, a status, and whether PATH held the delegated tools.
set -eu

# because: CDPATH= is a per-command environment prefix, not an assignment
# shellcheck disable=SC1007
here="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
gate="$here/scripts/run-test.sh"
test -f "$gate" || { echo "run-test-selftest: no $gate, so there is nothing to perturb" >&2; exit 1; }

fail() { echo "run-test-selftest: $1" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT INT TERM

# 1. a passing run with no skip keeps its status and prints no skip count.
out="$(sh "$gate" sh -c 'printf "all good\n"')"
case "$out" in
*skipped*) fail "a run with no skip printed a skip count: $out" ;;
esac

# 2. a failing run keeps its own status, and its skip count prints beside
# the failure rather than after a success that never came.
set +e
out="$(sh "$gate" sh -c 'printf "boom\nskipped: rg is not on PATH\n"; exit 3' 2>&1)"
status=$?
set -e
test "$status" -eq 3 || fail "a failing run exited $status, not the run's own 3: $out"
case "$out" in
*'tests: 1 skipped'*) ;;
*) fail "a skipped failing run printed no skip count: $out" ;;
esac
case "$out" in
*'skipped: rg is not on PATH'*) ;;
*) fail "the skip reason was not repeated beside the count: $out" ;;
esac

# 3. a cached run names itself, so its empty skip count is not read as a
# counted zero.
out="$(sh "$gate" sh -c 'printf "run test cached\n"')"
case "$out" in
*'tests: run test cached'*) ;;
*) fail "a cached run did not name itself cached: $out" ;;
esac

# 4. with rg and ast-grep absent from PATH the summary names them, so the
# cause is read from the environment rather than guessed from the log.
minbin="$work/minbin"
mkdir -p "$minbin"
for tool in sh grep cat mktemp rm printf; do
  src="$(command -v "$tool" 2>/dev/null || true)"
  test -n "$src" && ln -s "$src" "$minbin/$tool"
done
set +e
out="$(PATH="$minbin" sh "$gate" sh -c 'printf "skipped: error: ast-grep is not on PATH\n"' 2>&1)"
status=$?
set -e
test "$status" -eq 0 || fail "a passing run without rg or ast-grep exited $status, not 0: $out"
case "$out" in
*'not on PATH: rg'*) ;;
*) fail "the summary did not name the absent delegated tools: $out" ;;
esac
case "$out" in
*'not on PATH: rg ast-grep'*) ;;
*) fail "the summary did not name ast-grep beside rg as absent: $out" ;;
esac

# 5. no command is a usage error, not a silent pass.
set +e
out="$(sh "$gate" 2>&1)"
status=$?
set -e
test "$status" -eq 2 || fail "a run with no command exited $status, not 2: $out"

echo "run-test-selftest: 5 cases passed"
