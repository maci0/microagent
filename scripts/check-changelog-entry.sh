#!/bin/sh
# CONTRIBUTING.md says every change that lands gets a CHANGELOG.md entry under
# [Unreleased], and nothing asked. `check-unreleased` reads the shape of the
# entry that is there: the five headings, once each, in order. A tree whose
# sources moved and whose changelog did not still passes it, because an empty
# [Unreleased] section is a well-formed one, and the requirement was discovered
# by a reviewer rather than by the command the contributor ran.
#
# The question is whether this tree differs from its base in a file a release
# note describes, and whether [Unreleased] holds an entry for it. The base is
# the upstream of the branch, which is where a pull request is reviewed from,
# and HEAD when there is no upstream to ask: a checkout of the default branch
# is its own base, so the check passes there without an entry that describes
# nothing. A change to the changelog itself, to the prose, or to the review
# notes is not a change a release note describes, and is not what this refuses.
#
# Usage: check-changelog-entry.sh
set -eu

# because: CDPATH= is a per-command environment prefix, not an assignment
# shellcheck disable=SC1007
root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$root"

upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)"
if [ -n "$upstream" ]; then
	base="$(git merge-base HEAD "$upstream")"
else
	base="$(git rev-parse HEAD)"
fi

# The files a release note describes. CHANGELOG.md is excluded because it is the
# answer, and the prose and the review notes describe the tree rather than a
# behavior a consumer meets. What is left is the program, the build, the gates
# and the workflows. config.example.toml is in the list rather than beside the
# prose: build.zig embeds it into the binary and the first run writes it out, so
# an edit to the template reaches a consumer the way an edit under src/ does,
# and a list that left it out is one an edit to it passes with no entry.
#
# The list is handed to both commands below as one word-split value, so the two
# read the same paths: a second spelling is the one a path is added to.
# because: the pathspec list has to arrive as several words, one per path
# shellcheck disable=SC2086
paths='src build.zig build.zig.zon Makefile scripts bench integrations .github
	ruff.toml .yamllint lint-requirements.in lint-requirements.txt config.example.toml'

# A rename prints the name the file arrived under and not the one it left, so
# `git mv src/a.zig docs/a.md` reaches this as a documentation path that is not
# read, and a file leaving the sources passes with no entry. --no-renames is
# what names both ends.
#
# `git diff` reads what git holds, and a file a contributor has written and not
# staged yet is in neither half of the comparison, so a change made of new
# files used to pass here with no entry. `--others --exclude-standard` is the
# untracked half the Makefile's TRACKED list is built from, over these same
# pathspecs: a new source file is a change before it is staged, which is when
# `make check` is run.
# because: the pathspec list has to arrive as several words, one per path
# shellcheck disable=SC2086
committed="$(git diff --name-only --no-renames "$base" -- $paths)"
# because: the pathspec list has to arrive as several words, one per path
# shellcheck disable=SC2086
untracked="$(git ls-files --others --exclude-standard -- $paths)"
# The two reads above and the changelog read below are one snapshot or the
# verdict describes no tree that ever stood: a source file landing between
# the diff and the ls-files (or between the ls-files and the awk) was
# invisible to the first and judged by an entry written for the tree
# before it, so the gate passed a tree owing an entry (reproduced with a
# git shim holding ls-files while a file landed). The re-reads prove the
# first two still hold at the verdict, and refuse a tree that moved under
# the check rather than describing both halves of two trees: the next run
# reads the settled tree. Same shape lint-lock.sh guards its manifest/lock
# pair with, and placed where lint-lock.sh places its own: after the
# reads that decide, immediately before the verdict lines. Placed only
# here, before them, a file landing between this check and the empty-exit
# or the awk below was invisible to both re-reads and judged by an entry
# written for the tree before it -- the same torn pair, one read later.
# because: the pathspec list has to arrive as several words, one per path
# shellcheck disable=SC2086
committed_now="$(git diff --name-only --no-renames "$base" -- $paths)"
# because: the pathspec list has to arrive as several words, one per path
# shellcheck disable=SC2086
untracked_now="$(git ls-files --others --exclude-standard -- $paths)"
if [ "$committed_now" != "$committed" ] || [ "$untracked_now" != "$untracked" ]; then
	echo "check-changelog-entry: the tree changed while this check ran, so no single tree was checked; run it again" >&2
	exit 1
fi

# Read apart and put together without a pipe, because no pipeline here runs
# under `set -o pipefail`: a command substitution's status is its pipeline's
# last command, so a git that failed would be read as an empty list and this
# would pass a tree it never read.
changed="$committed"
if [ -n "$untracked" ]; then
	changed="$changed
$untracked"
fi

if [ -z "$changed" ]; then
	# Named rather than silent: an empty diff is also what a base read wrong
	# looks like, and a gate line that says what was skipped and why is the
	# only sign in the log that the question was asked at all. The re-read
	# below proves no file landed between the lists above and this exit:
	# without it the empty answer was printed for the tree the lists read,
	# over a tree that had already grown the file that owes the entry.
	# because: the pathspec list has to arrive as several words, one per path
	# shellcheck disable=SC2086
	committed_now="$(git diff --name-only --no-renames "$base" -- $paths)"
	# because: the pathspec list has to arrive as several words, one per path
	# shellcheck disable=SC2086
	untracked_now="$(git ls-files --others --exclude-standard -- $paths)"
	if [ "$committed_now" != "$committed" ] || [ "$untracked_now" != "$untracked" ]; then
		echo "check-changelog-entry: the tree changed while this check ran, so no single tree was checked; run it again" >&2
		exit 1
	fi
	echo "check-changelog-entry: no file a release note describes differs from $base, so no [Unreleased] entry is owed"
	exit 0
fi

# A bullet is the entry. A heading with nothing under it is the shape
# `check-unreleased` already accepts, and it is exactly the tree this refuses:
# the section was edited and still describes no change. A fenced block is not
# the section: a template showing the heading or a bullet inside ``` fences
# describes no change, so fences are tracked (any run of 3+ backticks or
# tildes opens one, and only a run of the same character alone, at least as
# long, closes it) and their lines are never read as a heading or an entry.
# A changelog that is not there decides nothing, and the awk below
# failing on it was the whole refusal: a gate that cannot read the file
# it judges says so in its own name, not as a bare tool error.
if [ ! -r CHANGELOG.md ]; then
	echo "check-changelog-entry: CHANGELOG.md is missing or unreadable, so whether an [Unreleased] entry exists cannot be read" >&2
	exit 1
fi

# The changelog is read into a snapshot and the awk runs over that snapshot,
# for the same reason the lists above are re-read after it: an entry bullet
# landing (or leaving) between the lists and the awk above was judged
# against a tree the lists never read, and a bullet leaving between the
# awk and the verdict lines below refused a tree carrying one. The
# snapshot is the one read; the re-read after the awk compares, it does
# not answer. Command substitution strips trailing newlines, which the
# awk cannot see: it reads lines, and the printf below puts the last
# line's ending back whether the file carried one or not.
changelog_text="$(cat CHANGELOG.md)"

entry="$(printf '%s\n' "$changelog_text" | awk '
	# The line past a fence indent of at most three spaces, the same indent
	# lint-md.sh reads a fence at. A fence indented one to three spaces is a
	# fence to a renderer, so a template bullet under one describes no
	# change; reading it only at column one counted that bullet as the
	# entry and passed a tree with none, and its indented closing line
	# never closed the phantom block a column-one reading opened for the
	# lines after it. The stripped line and its leading run come back in
	# the one walk below and the caller keeps the run in a variable it
	# asks once, where fence_sub copied the line per leading space and
	# fence_len walked it again, twice on a closing line.
	function fence_scan(line,   s, n, i, c) {
		s = line
		n = 0
		while (substr(s, 1, 1) == " " && n < 4) { s = substr(s, 2); n++ }
		if (n == 4) { stripped = ""; run = 0; core = ""; return }
		stripped = s
		run = 0
		if (s == "") { core = ""; return }
		c = substr(s, 1, 1)
		for (i = 1; substr(s, i, 1) == c; i++) run++
		# A closing fence may carry trailing spaces or tabs and nothing
		# else (CommonMark), compared here against the line with that
		# trailing whitespace removed: requiring the run to be the whole
		# line read a padded closing line as never closing, so the entry
		# bullet after it was hidden inside a fence a renderer has closed
		# and this gate refused a tree carrying an entry. A CR goes first,
		# for the same reason lint-md.sh strips one: a CRLF closing line
		# kept its CR in `core`, never matched the run, and left the block
		# open over prose a renderer shows outside it, so the entry bullet
		# after it was hidden and this gate refused a tree carrying one.
		core = s
		sub(/\r$/, "", core)
		sub(/[ \t]+$/, "", core)
	}
	{
		fence_scan($0)
		if (in_fence) {
			if (substr(stripped, 1, 3) == fence_char fence_char fence_char && run == length(core) && run >= fence_n) in_fence = 0
			next
		}
		if (substr(stripped, 1, 3) == "```" || substr(stripped, 1, 3) == "~~~") {
			fence_char = substr(stripped, 1, 1); fence_n = run; in_fence = 1; next
		}
	}
	# A heading indented up to three spaces is a heading to a renderer,
	# the same indent fence_scan strips above (four or more is a code
	# block, whose stripped line is empty): reading it only at column
	# one refused a tree carrying its entry under an indented heading.
	index(stripped, "## [Unreleased]") == 1 { inside = 1; next }
	stripped ~ /^## / { inside = 0 }
	# A bullet is a list marker at the head of the line once up to three
	# spaces of indent are taken off -- the indent a fence is read at
	# above, and the one CommonMark allows a list to carry. Reading only
	# a column-one "- " refused a tree carrying an entry spelled [*] or
	# indented, which is a failing verdict on a tree that did the work:
	# the gate stops crediting an entry nobody wrote anew.
	inside && /^ {0,3}[-*][ \t]/ { print "entry"; exit }
')"

# A pair of lists and a changelog rewritten while the awk above ran is a
# tree these verdicts do not describe: refuse it rather than pass or fail
# a snapshot the tree no longer holds, which is the torn read the
# snapshot above exists to close, from the other side. The re-read is a
# comparison, not a second answer: nothing below reads either again.
# because: the pathspec list has to arrive as several words, one per path
# shellcheck disable=SC2086
committed_now="$(git diff --name-only --no-renames "$base" -- $paths)"
# because: the pathspec list has to arrive as several words, one per path
# shellcheck disable=SC2086
untracked_now="$(git ls-files --others --exclude-standard -- $paths)"
changelog_now="$(cat CHANGELOG.md)"
if [ "$committed_now" != "$committed" ] || [ "$untracked_now" != "$untracked" ] || [ "$changelog_now" != "$changelog_text" ]; then
	echo "check-changelog-entry: the tree changed while this check ran, so no single tree was checked; run it again" >&2
	exit 1
fi

if [ -n "$entry" ]; then
	echo "check-changelog-entry: the changed files carry an [Unreleased] entry"
fi

if [ -z "$entry" ]; then
	echo "this tree changes files a release note describes, and CHANGELOG.md has no entry under [Unreleased]:" >&2
	printf '%s\n' "$changed" >&2
	echo "CONTRIBUTING.md asks for one in the Keep a Changelog sections already in use; a change that describes nothing a consumer meets is the exception, and it says so in the pull request" >&2
	exit 1
fi
