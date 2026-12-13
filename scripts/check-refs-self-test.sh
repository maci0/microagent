#!/bin/sh
# check-refs.sh's own behaviour, pinned.
#
# The gate reads a citation out of prose, so the two ways it used to read that
# prose wrongly are silent when they regress. A qualified symbol was not read as
# a pair at all, and a bare citation landing on a line with no code on it was
# accepted. Both let a control name a line that is not the code it claims, and
# the real citation list passed while a third of its entries had drifted onto
# comments: the gate agreed with the drift. Running the gate over docs/ alone
# would have reported green then, because the gate is the thing that was wrong.
#
# Each case asserts a finding and a non-finding against the real tree, so the
# expectation is about the gate's reading and not about a fixture that would
# have to be kept in step with the sources. The symbols are real and are the
# ones the threat model cites, so a rename shows up here as a failure rather
# than as a gate that quietly stops matching.
set -eu

repo_dir=${0%/*}
# because: a bare invocation name carries no slash, so its directory is the cwd
case "$repo_dir" in
"$0") repo_dir=. ;;
esac
# because: CDPATH= is a per-command environment prefix, not an assignment
# shellcheck disable=SC1007
repo="$(CDPATH= cd -- "$repo_dir/.." && pwd -P)"
gate="$repo/scripts/check-refs.sh"
# A scratch directory outside the repository, where every other script in the
# gate puts its temporary files. This one wrote into the checkout root, which
# is a place two things read the tree from: a run cut short between `mkdir` and
# the trap leaves a `.check-refs-self-test.<pid>` holding Markdown full of
# deliberately stale citations, it is not in .gitignore, and the next
# `make check-refs` passes it to check-refs.sh through the same
# `git ls-files --cached --others --exclude-standard` list the tracked files
# come from. The gate then reports a fix it never made, in a file that is not
# the one being edited. check-refs.sh resolves its own root and rewrites
# relative to it, so the scratch directory is passed as a real path and the
# fixtures are read and written by absolute path.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# This self-test writes fixtures into the real tree and resolves citations
# against it, and a concurrent `make check-refs` (or a second self-test) on
# the same tree interleaves fixture writes with the gate's read: serialize
# whole runs with an advisory lock, failing closed if flock is unavailable
# rather than running unlocked on shared files. The lock lives in the system
# temp dir, not beside the tree: a lock file in the tree is an untracked
# file `git ls-files --cached --others --exclude-standard` hands the very
# gate (and lint-md, over MD_SOURCES) this test runs, so the lock itself
# became a spurious finding or lint error and a run cut short left it
# behind. Keyed on a hash of the canonical tree path under the temp dir,
# not its basename: the same tree reached through a symlinked spelling
# (or from two checkouts sharing a basename) must contend for one lock --
# a basename key split the first case into two locks that never
# contended, so two runs on one tree interleaved.
# Opening it there (never in the tree, and never via a predictable
# mktemp -u name another local user could pre-create) is the lock; the
# second trap only removes this run's scratch dir, and the lock file in
# $TMPDIR is left for the next run -- removing it while another run holds
# it would let a third run lock a fresh inode underneath both. Opened
# append-only, never truncating: `9>` on a predictable name in a shared
# $TMPDIR follows a pre-planted symlink and empties its target before
# flock is even asked. A symlink already at the lock path is refused
# outright, and the wait is bounded: a wedged holder (stopped, or hung in
# the gate) must fail closed with this message, not hang every later run
# forever behind it.
lock_key="$(printf '%s' "$repo" | cksum)"
lock_key=${lock_key%% *}
lock_file="${TMPDIR:-/tmp}/microagent-check-refs-self-test.$lock_key.lock"
if [ -L "$lock_file" ]; then
    echo "check-refs-self-test: $lock_file is a symlink, refusing to lock through it" >&2
    exit 1
fi
exec 9>>"$lock_file"
if ! flock -w "${MICROAGENT_LOCK_TIMEOUT:-120}" 9; then
    echo "check-refs-self-test: could not lock $lock_file within ${MICROAGENT_LOCK_TIMEOUT:-120}s" >&2
    exit 1
fi

fail() { echo "check-refs-self-test: $1" >&2; exit 1; }
# Counted cases, so the success line names only cases that ran: an
# unconditional claim would print the same verdict after a case block was
# dropped, and a gate that stopped checking a drift would read green on
# fewer proofs than it claims. Each case increments this where it starts;
# a failure exits through fail() above and never reaches the count.
cases_ran=0
# The status and the words are kept apart, and the cases below read both. The
# message alone cannot tell a gate that reports a finding from a gate that
# reports one and exits 0: that run is green in `make check-refs` while printing
# the drift it exists to refuse, and every case here would pass on it. The
# answer is left in a variable rather than returned, so no case calls the gate
# in a condition, where `set -e` is suspended.
status=0
out=
run() {
  status=0
  out="$(sh "$gate" "$1" 2>&1)" || status=$?
}
line_of() { sed -n "\\#$1#{=;q;}" "$repo/$2"; }

alpha_at="$(line_of '^pub fn safeText' src/chat.zig)"
beta_at="$(line_of '^pub const max_tool_output' src/chat.zig)"
if [ -z "$alpha_at" ] || [ -z "$beta_at" ]; then
  fail "could not find the symbols this test pins; a rename means these lines need updating"
fi

cases_ran=$((cases_ran + 1))
# 1. a qualified symbol is read as a pair: a wrong line for it is a finding.
#    The threat model writes `config.parse` and `net.urlCarriesKey`, which the
#    gate used to take for a bare citation and never check.
cat > "$tmp/qualified.md" <<EOF
The control lives in \`config.parse\`, \`src/config.zig:1\`, and nowhere else.
EOF
run "$tmp/qualified.md"
test "$status" -eq 1 ||
  fail "a qualified citation on the wrong line exited $status, not 1: $out"
printf '%s' "$out" | grep -q 'cites parse at src/config.zig:1' ||
  fail "a qualified symbol was not read as a pair, so its line was never checked: $out"

cases_ran=$((cases_ran + 1))
# 2. the repair moves it onto the definition and keeps the qualifier the prose
#    used, so the sentence still reads as it was written
parse_at="$(line_of '^pub fn parse' src/config.zig)"
prompt_at="$(line_of '^noinline fn replPrompt' src/main.zig)"
printf '%s\n' "\`replPrompt\`, \`src/main.zig:1\`" >> "$tmp/qualified.md"
sh "$gate" -f "$tmp/qualified.md" >/dev/null
moved="$(cat "$tmp/qualified.md")"
grep -q "replPrompt.*src/main.zig:$prompt_at" "$tmp/qualified.md" || fail "noinline citation was not repaired"
grep -q "\`config.parse\`, \`src/config.zig:$parse_at\`" "$tmp/qualified.md" ||
  fail "the repair did not move a qualified citation onto its definition: $moved"

cases_ran=$((cases_ran + 1))
# 3. a bare citation on a line with no code on it is a finding. The line here
#    is a doc comment in the source, which is where a drifted bare citation
#    lands: the control moved and the line stayed, pointing at prose.
doc_line="$(line_of '^/// What a finished .git. call assembles' src/tool.zig)"
cat > "$tmp/bare.md" <<EOF
A control is enforced at \`src/tool.zig:$doc_line\`, which is a comment.
EOF
run "$tmp/bare.md"
test "$status" -eq 1 ||
  fail "a bare citation on a comment exited $status, not 1: $out"
printf '%s' "$out" | grep -q 'no code on it' ||
  fail "a bare citation on a comment was accepted, which is how a drift hides: $out"

cases_ran=$((cases_ran + 1))
# 4. a bare citation on real code is not a finding, so the check above is not
#    just refusing every bare citation
cat > "$tmp/ok.md" <<EOF
A control is enforced at \`src/chat.zig:$beta_at\`, which is a real definition.
EOF
run "$tmp/ok.md"
test "$status" -eq 0 ||
  fail "a bare citation on real code was refused with status $status: $out"
printf '%s' "$out" | grep -q 'no code on it' &&
  fail "a bare citation on real code was refused: $out"

cases_ran=$((cases_ran + 1))
# 5. a pair that is correct says nothing
cat > "$tmp/good.md" <<EOF
The control lives in \`safeText\`, \`src/chat.zig:$alpha_at\`, and nowhere else.
EOF
run "$tmp/good.md"
test "$status" -eq 0 ||
  fail "a correct pair was reported with status $status: $out"
printf '%s' "$out" | grep -q "$tmp/good.md: cites" &&
  fail "a correct pair was reported as a finding: $out"

cases_ran=$((cases_ran + 1))
# 6. the failure report names the finding it is reporting. It used to print one
#    fixed citation whatever the run found, so a reader of a red gate was walked
#    to a line that was not wrong and the gate read as disagreeing with itself.
cat > "$tmp/drift.md" <<EOF
The control lives in \`safeText\`, \`src/chat.zig:1\`, which is not its line.
EOF
run "$tmp/drift.md"
test "$status" -eq 1 ||
  fail "a drifted pair exited $status, not 1: $out"
printf '%s' "$out" | grep -q "cites safeText at src/chat.zig:1" ||
  fail "the report did not name the finding it reported, so the line to fix has to be found again by hand: $out"
printf '%s' "$out" | grep -q 'toolCallLine' &&
  fail "the report named a citation that was not a finding: $out"

cases_ran=$((cases_ran + 1))
# 7. a pair the Markdown wraps across a line break is still a pair. The pattern
#    asked for the name and the path adjacent, so a citation broken between them
#    was never read, never checked and never repaired: ten of the threat model's
#    were in that shape and every one had drifted onto unrelated code.
cat > "$tmp/wrapped.md" <<EOF
The control lives in \`safeText\`,
\`src/chat.zig:1\`, and nowhere else.
EOF
run "$tmp/wrapped.md"
test "$status" -eq 1 ||
  fail "a wrapped drifted pair exited $status, not 1: $out"
printf '%s' "$out" | grep -q 'cites safeText at src/chat.zig:1' ||
  fail "a pair wrapped across a line break was not read, so a drifted one passed: $out"
sh "$gate" -f "$tmp/wrapped.md" >/dev/null
moved="$(cat "$tmp/wrapped.md")"
grep -q "\`src/chat.zig:$alpha_at\`" "$tmp/wrapped.md" ||
  fail "the repair did not move a wrapped pair onto its definition: $moved"

cases_ran=$((cases_ran + 1))
# 8. a line two citations share is repaired one symbol at a time, and the repair
#    converges. The rewrite used to match the path span on its own, which is not
#    unique in a document: the threat model cites `optionalCeiling` at one line
#    in five table rows and three prose paragraphs, so a single pass stamped
#    every one of them with the line of whichever symbol it reached first and
#    the pairs traded places on the next pass. `make check-refs FIX=1` never
#    reached a clean run, so the 59 stale citations could not be repaired by the
#    repair the gate prints for them.
cat > "$tmp/shared.md" <<EOF
The ceiling is \`optionalCeiling\`, \`src/main.zig:1\`, as is \`displayUrl\`,
\`src/main.zig:1\`, and the budget one too (\`displayUrl\`, \`src/main.zig:1\`).
EOF
# Two passes, because the second is the one that never converged: it is asked
# to move a pair off a line the other pair is still on.
sh "$gate" -f "$tmp/shared.md" >/dev/null 2>&1 || true
sh "$gate" -f "$tmp/shared.md" >/dev/null 2>&1 || true
# The opening parenthesis is in both patterns, so `optionalCeiling` does not
# match the definition of `optionalCeilingFromEnv` above it: the same definitions
# stream the gate reads has one definition per name, and a prefix match would
# pin the test to a different symbol than the one it repairs.
ceiling_at="$(line_of '^fn optionalCeiling(' src/main.zig)"
url_at="$(line_of '^fn displayUrl(' src/main.zig)"
test -n "$ceiling_at" && test -n "$url_at" ||
  fail "could not find the symbols this test pins; a rename means these lines need updating"
moved="$(cat "$tmp/shared.md")"
grep -q "\`optionalCeiling\`, \`src/main.zig:$ceiling_at\`" "$tmp/shared.md" ||
  fail "the repair did not move the first of two citations sharing a line onto its own definition: $moved"
grep -q "\`displayUrl\`, \`src/main.zig:$url_at\`" "$tmp/shared.md" ||
  fail "the repair stamped both citations sharing a line with one symbol's line, so the pairs trade places between runs: $moved"
run "$tmp/shared.md"
test "$status" -eq 0 ||
  fail "a converged repair exited $status, not 0: $out"
printf '%s' "$out" | grep -q "$tmp/shared.md: cites" &&
  fail "a converged repair still reads as a finding, so FIX=1 has to be run twice: $out"

# Refuse a shrinkage, as lint-versions-selftest.sh does for its cases: a
# dropped case block must fail the run rather than shorten it silently
# behind the same verdict line.
test "$cases_ran" -eq 8 ||
  fail "ran $cases_ran cases, expected 8, so a case was dropped"
echo "check-refs-self-test: $cases_ran cases passed (1 qualified, 2 repair, 3 bare-comment, 4 bare-code, 5 clean-pair-silent, 6 named-report, 7 wrapped, 8 shared-line-converges)"
