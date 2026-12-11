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
# lines, a status, and whether PATH held the delegated tools. Case 3 and
# case 5 also pin the timed-line repeat: a summary's per-binary seconds are
# the only record of where this gate's minutes went, and dropping them left
# a cached neighbour's silence standing for the whole suite's time.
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
# The repeat is indented two spaces (run-test.sh prints '  %s'); the raw
# line the inner command printed starts in column zero and is echoed by
# the gate either way, so an unindented pattern matched the raw line and
# passed with the repeat block removed.
*'  skipped: rg is not on PATH'*) ;;
*) fail "the skip reason was not repeated beside the count: $out" ;;
esac

# 3. a cached run names itself and how many of this invocation's binaries
# were cached, so its empty skip count is not read as a counted zero and a
# binary that re-ran beside a cached neighbour is not taken for the whole
# suite. The two lines a real cached summary prints are both counted: one
# binary cached, one re-ran with its time.
out="$(sh "$gate" sh -c 'printf "Build Summary: 7/7 steps succeeded\n+- run test cached\n+- run test 3 pass (3 total) 5ms MaxRSS:5M\n"')"
case "$out" in
*'tests: 1 run(s) cached'*) ;;
*) fail "a cached run did not name its cached count: $out" ;;
esac
case "$out" in
*'tests: +- run test 3 pass (3 total) 5ms MaxRSS:5M'*) ;;
*) fail "a summary with a cached binary did not repeat the re-ran binary's timed line: $out" ;;
esac
# Both binaries cached: the count is two, and no timed line follows it, so a
# fully cached run cannot be read as a suite that ran in zero steps.
out="$(sh "$gate" sh -c 'printf "Build Summary: 7/7 steps succeeded\n+- run test cached\n+- run test cached\n"')"
case "$out" in
*'tests: 2 run(s) cached'*) ;;
*) fail "a fully cached run did not count both binaries: $out" ;;
esac
case "$out" in
*'tests: +- run test'*) fail "a fully cached run repeated a timed line it never had: $out" ;;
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

# 5. a summary whose every binary re-ran repeats each timed line and prints
# no cached count, so a zero cached line is not a count the wrapper failed
# to print.
out="$(sh "$gate" sh -c 'printf "Build Summary: 7/7 steps succeeded\n+- run test 3 pass (3 total) 5ms MaxRSS:5M\n+- run test success 4ms MaxRSS:4M\n"')"
case "$out" in
*'run(s) cached'*) fail "a run with no cached binary printed a cached count: $out" ;;
esac
case "$out" in
*'tests: +- run test 3 pass (3 total) 5ms MaxRSS:5M'*) ;;
*) fail "a summary with no cached binary did not repeat the first timed line: $out" ;;
esac
case "$out" in
*'tests: +- run test success 4ms MaxRSS:4M'*) ;;
*) fail "a summary with no cached binary did not repeat the second timed line: $out" ;;
esac

# 6. no command is a usage error, not a silent pass.
set +e
out="$(sh "$gate" 2>&1)"
status=$?
set -e
test "$status" -eq 2 || fail "a run with no command exited $status, not 2: $out"

echo "run-test-selftest: 6 cases passed"
