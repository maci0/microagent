#!/bin/sh
# That check-changelog-entry.sh refuses a source change with no [Unreleased]
# entry, and accepts one that has one, asked over a synthetic repository rather
# than over this tree.
#
# The script under test reads `git diff` against the upstream of the branch, so
# the only way to know what it refuses is to hand it a repository whose upstream
# and working tree are both known. Perturbing this checkout would mean editing a
# tracked file and restoring it afterwards, and an interrupted run would leave
# the tree holding the perturbation. The repository here is created under a
# temporary directory the trap removes, with its own git identity, so nothing
# about the checkout this runs in decides the answer.
#
# The cases are the ten the gate can give a wrong answer to: a source change
# with no entry, the same change with an entry, a change to prose alone, a
# checkout of the base itself, a change to the config template the binary
# embeds, a file renamed out of the sources, a new source file that is not
# staged yet, a tracked source file deleted, a new bench file that is not
# staged yet, and a deleted bench file in a scratch copy the gate cannot read. Each one is the whole of what the script reads, so a later edit
# that keeps the passing path and drops a failing one goes red here rather than
# in a review. The last three are the paths the list of files a release note
# describes used to be read in a way that could not see: a template that was
# not in the list, a rename the diff reported under its destination alone, and
# an untracked file neither the index nor the working tree names in a diff.
# The last case also re-reads the tree after removing its untracked file: a
# removal that silently left the file behind would pass every case before it
# and leave a later one reading a tree dirty from a case nobody wrote.
#
# Every case asks the exit status as well as the words. A refusal is the status
# a caller acts on, and the message is only what a reader is given beside it: a
# run that reads the message alone calls a gate that prints its refusal and
# exits 0 a refusal, and the gate is then green on every tree it exists to
# refuse while this file reports every case passed. The same run cannot
# tell a pass from a run that ended early and printed nothing.
set -eu

# because: CDPATH= is a per-command environment prefix, not an assignment
# shellcheck disable=SC1007
repo="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
gate="$repo/scripts/check-changelog-entry.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT INT TERM

fail() { echo "check-changelog-entry-selftest: $1" >&2; exit 1; }

cases=0

git -C "$work" init -q
git -C "$work" config user.email a@b.c
git -C "$work" config user.name test
git -C "$work" config commit.gpgsign false
mkdir -p "$work/src" "$work/scripts"
printf 'const x = 1;\n' >"$work/src/main.zig"
printf 'key = "a"\n' >"$work/config.example.toml"
printf '# Changelog\n\n## [Unreleased]\n\n## [0.1.0]\n\n- the first\n' >"$work/CHANGELOG.md"
cp "$gate" "$work/scripts/check-changelog-entry.sh"
git -C "$work" add -A
git -C "$work" commit -qm base

# The upstream the gate asks for. A branch with none falls back to HEAD, which
# is the case this is not testing.
git -C "$work" checkout -q -b trunk
git -C "$work" checkout -q -b topic
git -C "$work" branch --set-upstream-to=trunk

# The status and the words are kept apart, and every case reads both. The
# answer is left in a variable rather than returned, so no case has to call the
# gate in a condition: `set -e` is suspended for the duration of a command in
# an `if`, which would mean a case that thought it was checking a failure was
# running with the exit-on-error off.
status=0
out=
run() {
	cases=$((cases + 1))
	status=0
	out="$(sh "$work/scripts/check-changelog-entry.sh" 2>&1)" || status=$?
}

# 1. a checkout of the base changes nothing, so it passes with no entry, and
# says so: a silent pass is indistinguishable from a base read wrong.
run
if [ "$status" -ne 0 ]; then
	fail "a tree that matches its base was refused (status $status): $out"
fi
printf '%s' "$out" | grep -q 'no file a release note describes differs' ||
	fail "a tree that matches its base passed without naming what it skipped: $out"

# 2. a source change with no entry is the case the gate exists for.
printf 'const x = 2;\n' >"$work/src/main.zig"
run
if [ "$status" -ne 1 ]; then
	fail "a source change with no changelog entry exited $status, not 1: $out"
fi
printf '%s' "$out" | grep -q 'no entry under \[Unreleased\]' ||
	fail "a source change with no changelog entry was not refused: $out"
printf '%s' "$out" | grep -q 'src/main.zig' ||
	fail "the refusal did not name the file that changed: $out"

# 3. the same change with an entry passes, and names the entry it read.
printf '# Changelog\n\n## [Unreleased]\n\n### Fixed\n\n- the value\n\n## [0.1.0]\n\n- the first\n' >"$work/CHANGELOG.md"
run
if [ "$status" -ne 0 ]; then
	fail "a source change that has an entry was refused (status $status): $out"
fi
printf '%s' "$out" | grep -q 'carry an \[Unreleased\] entry' ||
	fail "a source change that has an entry passed without naming it: $out"

# 4. prose alone is not a change a release note describes.
git -C "$work" checkout -q -- src CHANGELOG.md
printf 'the notes\n' >"$work/README.md"
run
if [ "$status" -ne 0 ]; then
	fail "a change to prose alone was refused (status $status): $out"
fi
printf '%s' "$out" | grep -q 'no file a release note describes differs' ||
	fail "a prose-only change passed without naming what it skipped: $out"

# 5. the config template is a build input: build.zig embeds it into the binary
# and the first run writes it out, so an edit to it reaches a consumer.
printf 'key = "b"\n' >"$work/config.example.toml"
run
if [ "$status" -ne 1 ]; then
	fail "a change to config.example.toml with no changelog entry exited $status, not 1: $out"
fi
printf '%s' "$out" | grep -q 'config.example.toml' ||
	fail "the refusal did not name the config template that changed: $out"
git -C "$work" checkout -q -- config.example.toml

# 6. a file renamed out of the sources still names the source path it left.
mkdir -p "$work/docs"
git -C "$work" mv src/main.zig docs/main.md
run
if [ "$status" -ne 1 ]; then
	fail "a source file renamed into the prose with no changelog entry exited $status, not 1: $out"
fi
printf '%s' "$out" | grep -q 'src/main.zig' ||
	fail "the refusal named only where the file arrived, not the source path it left: $out"
git -C "$work" reset -q --hard

# 7. a new source file that is not staged yet is a change like any other.
printf 'const y = 1;\n' >"$work/src/new.zig"
run
if [ "$status" -ne 1 ]; then
	fail "an untracked source file with no changelog entry exited $status, not 1: $out"
fi
printf '%s' "$out" | grep -q 'src/new.zig' ||
	fail "the refusal did not name the untracked source file: $out"
rm -f "$work/src/new.zig" ||
	fail "the untracked source file could not be removed after its case: $out"
# The removal is verified rather than assumed: a removal that left the file
# behind would leave `run` below reading a dirty tree as its base case, and a
# later case added after this one would pass or fail on a file nobody wrote.
run
if [ "$status" -ne 0 ]; then
	fail "the tree still differs after the untracked source file was removed (status $status): $out"
fi
printf '%s' "$out" | grep -q 'no file a release note describes differs' ||
	fail "a tree made clean again passed without naming what it skipped: $out"

# 8. a tracked source file deleted and not staged is a change like any other:
# the diff names it under the paths the list reads, so dropping `src` from
# that list, or reading only additions, goes red here.
rm "$work/src/main.zig" ||
	fail "the tracked source file could not be deleted for case 8"
run
if [ "$status" -ne 1 ]; then
	fail "a deleted source file with no changelog entry exited $status, not 1: $out"
fi
printf '%s' "$out" | grep -q 'src/main.zig' ||
	fail "the refusal did not name the deleted source file: $out"
git -C "$work" checkout -q -- src/main.zig ||
	fail "the deleted source file could not be restored after case 8"
run
if [ "$status" -ne 0 ]; then
	fail "the tree still differs after the deleted source file was restored (status $status): $out"
fi

# 9. an untracked file under bench/ is a change like any other, the same
# untracked reading as case 7 over the other directory the list names: a
# pathspec list that kept src and lost bench reads this tree as unchanged.
mkdir -p "$work/bench"
printf 'x = 1;\n' >"$work/bench/new.py"
run
if [ "$status" -ne 1 ]; then
	fail "an untracked bench file with no changelog entry exited $status, not 1: $out"
fi
printf '%s' "$out" | grep -q 'bench/new.py' ||
	fail "the refusal did not name the untracked bench file: $out"
rm -f "$work/bench/new.py" ||
	fail "the untracked bench file could not be removed after its case: $out"
run
if [ "$status" -ne 0 ]; then
	fail "the tree still differs after the untracked bench file was removed (status $status): $out"
fi

# 10. the same deleted-bench-file case against a scratch copy of the gate
# whose tree it cannot read (chmod 000 on the copy root): a gate that reads
# its own root wrong, or a selftest that cannot tell a run that stopped
# before asking from a refusal, passes here. The gate must refuse loudly
# (nonzero, naming the unreadable tree), never exit 0 in silence. chmod is
# skipped where the OS ignores it for root, which is not this selftest to
# hear about: there the copy stays readable and the case is a no-op pass.
# Named rather than silent, so a green run on such a host does not read as
# case 10 exercised: it decided nothing here, and says so on the same
# lines the pass is read from. The closing line carries the same naming, so
# a pass line that says only "$cases gate runs passed" cannot be read as
# ten cases decided when this one decided nothing -- the count alone was
# that claim, in nine runs' worth of units.
mkdir -p "$work/tree/src" "$work/tree/scripts"
printf 'const x = 1;\n' >"$work/tree/src/main.zig"
printf '# Changelog\n\n## [Unreleased]\n' >"$work/tree/CHANGELOG.md"
cp "$gate" "$work/tree/scripts/check-changelog-entry.sh"
chmod 000 "$work/tree" 2>/dev/null || true
case10_skipped=0
if [ -r "$work/tree/src/main.zig" ]; then
	case10_skipped=1
	echo "check-changelog-entry-selftest: case 10 is skipped on this host (chmod 000 leaves the copy readable, as it does for root): it decides nothing here" >&2
	chmod 755 "$work/tree" "$work/tree/src" "$work/tree/scripts" 2>/dev/null || true
	rm -rf "$work/tree" || fail "the scratch tree could not be removed after case 10"
else
	gate_status=0
	gate_out="$(sh "$work/tree/scripts/check-changelog-entry.sh" 2>&1)" || gate_status=$?
	chmod 755 "$work/tree" "$work/tree/src" "$work/tree/scripts" 2>/dev/null || true
	if [ "$gate_status" -eq 0 ]; then
		fail "a gate run over a tree it cannot read exited 0: $gate_out"
	fi
	# The refusal is the shell's, not the gate's: the copy root is 000, so
	# `sh` cannot open the script at all and the gate never starts. Any
	# nonzero refusal naming the unreadable path is the case deciding; a
	# refusal naming nothing else is a run that stopped before asking.
	printf '%s' "$gate_out" | grep -q 'Permission denied' ||
		fail "a gate run over a tree it cannot read refused without naming the unreadable path: $gate_out"
	rm -rf "$work/tree" || fail "the scratch tree could not be removed after case 10"
fi
test ! -e "$work/tree" || fail "the scratch tree survived its removal after case 10"

# Fewer gate runs than the cases above is a truncated selftest, not a
# pass: a case deleted or skipped past its `run` left `$cases` short
# while every remaining case still passed, and the line below then
# reported that short count as the whole suite. Cases 1-9 run the gate
# once each, and the clean-tree re-reads after cases 7, 8 and 9 run it
# once more each: twelve runs. Case 10 never reaches `run`.
if [ "$cases" -ne 12 ]; then
	fail "the selftest ran $cases gate runs, not the 12 its cases issue: a case was deleted or stopped before asking"
fi

if [ "$case10_skipped" -eq 1 ]; then
	echo "check-changelog-entry-selftest: $cases gate runs passed, case 10 skipped on this host (decides nothing here)"
else
	echo "check-changelog-entry-selftest: $cases gate runs passed"
fi
