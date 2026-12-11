#!/bin/sh
# The Markdown is the largest surface in the tree and the only one no linter
# reads: zig fmt has no opinion on a prose file, and ruff, shellcheck and
# yamllint each cover one language that is not this one. These files carry
# the install command, the configuration surface, the threat model and every
# claim a contributor checks a change against, and a defect in one of them is
# a wrong instruction rather than a red test.
#
# What is checked here is the set of facts a renderer and a diff both care
# about and no reader can see: a hard tab or a trailing space is invisible in
# a paragraph and shows up as a changed line in every edit that touches it, an
# unclosed fence swallows the rest of the file into a code block, and a file
# with no final newline makes the next diff report the last line as changed.
# None of it is a style preference, and none of it is checked anywhere else, so
# this is the whole of the Markdown gate rather than a proxy for one.
#
# The file list is the Makefile's, taken from git, so a Markdown file added
# outside the paths there is checked and a deleted one is not.
#
# Usage: lint-md.sh <file.md> [file.md ...]
set -eu

test "${1:-}" != "" || { echo "usage: lint-md.sh <file.md> [file.md ...]" >&2; exit 1; }

# A name that is not a regular file is refused with this script's own
# message: awk and tail each die on it with a bare "cannot open" or
# "read error" and no lint finding, so a renamed or deleted Markdown
# file reads as a tool failure rather than a refusal, and a directory
# named beside real files aborts the pass before the rest are checked.
for file in "$@"; do
  test -f "$file" || { echo "lint-md.sh: $file: not a regular file" >&2; exit 1; }
  # A regular file this user cannot read (`test -f` passes on it) died in
  # awk with a bare "cannot open" and exit 2: no finding named it, the
  # rest of the set was never checked, and findings the first pass had
  # already written sat unprinted in the temp that `set -e` abandoned.
  # Refusing here names the file and the reason in this script's own
  # words, before either pass starts, as the not-a-file refusal above.
  test -r "$file" || { echo "lint-md.sh: $file: not readable, so no line of it was checked" >&2; exit 1; }
done

tmp="$(mktemp)"
# INT and TERM too: an EXIT trap alone does not run when the shell is
# killed by a signal it has no handler for, so the temp file (one finding
# per line over every markdown file) outlived every interrupted lint in
# $TMPDIR. The signal traps exit, which still runs the EXIT cleanup.
trap 'rm -f "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# One pass over every file, and one finding per line, so a file with three
# problems is reported three times rather than stopping at the first. A fence
# is a line whose first non-space characters, after at most three leading
# spaces, are three or more backticks or tildes -- CommonMark's indent, so a
# ``` line indented four spaces is an indented code block's content rather
# than a fence, and reading it as one invented an unclosed fence over the
# rest of a file that had none; it opens a block only a run of the same character at least as long
# closes, so a ``` line inside a ```` block is content, not a second toggle
# that would leave the file looking closed while the renderer still shows
# code, and a ~~~ block hides its tabs the way a ``` block does. The state it
# tells a code block from prose, and a hard tab inside a shell transcript is
# content the author chose while one in a paragraph is a tab stop nobody
# asked for.
awk '
  function say(what) { printf "%s:%d: %s\n", FILENAME, FNR, what }
  function unbalanced(name) { printf "%s: a fence that is never closed, so the rest of the file renders as code\n", name }
  # The leading run of one repeated character, counted on the line past
  # its fence indent in the same walk: fence_sub copied the line once per
  # leading space and fence_run copied it again and walked it a second
  # time on every fence line, and the closing-fence test below asked for
  # that run twice. One pass returns both the stripped line and its run,
  # and the caller keeps the run in a variable it asks once.
  function fence_scan(line,   n, i, c, s) {
    # One index walk names the indent and the run in place, where this
    # copied the line once per leading space and then walked the copy
    # again for the run -- two whole-line copies and the same bytes
    # scanned twice on every line of every Markdown file. `stripped` is
    # the same slice the copy held, taken once at the end here.
    # The copy itself is taken only for a fence candidate now: the caller
    # reads `stripped` only to test its first three bytes for ```/~~~
    # (and, past that test, its first byte and the bytes after the run),
    # and reads `run`/`core` only inside that test, so a prose line --
    # the bulk of every file -- needs neither the whole-line slice nor
    # the run walk over its first character. Its first byte past the
    # indent answers the candidate test alone, and the slice and the
    # walk are taken, on `line` itself rather than on a copy, only when
    # that byte is a fence character.
    n = 0
    while (substr(line, n + 1, 1) == " " && n < 4) n++
    if (n == 4) { stripped = ""; run = 0; core = ""; return }
    c = substr(line, n + 1, 1)
    if (c == "") { stripped = ""; run = 0; core = ""; return }
    if (c != "`" && c != "~") { stripped = c; run = 1; core = c; return }
    s = substr(line, n + 1)
    stripped = s
    run = 0
    i = 1
    while (substr(s, i, 1) == c) { run++; i++ }
    # A closing fence may carry trailing spaces or tabs and nothing else
    # (CommonMark), so the run is compared against the line with that
    # trailing whitespace removed rather than the whole line: requiring the
    # run to be the whole line read a closing line padded with a space as
    # never closing the block, and the rest of the file was reported as
    # code while a renderer shows it as prose. A CR goes first, for the
    # same reason: a CRLF closing line kept its CR in `core`, never matched
    # the run, and left the block open over prose a renderer shows outside
    # it -- unchecked for the tabs and trailing spaces the gate exists for,
    # and reported as an unclosed fence the file does not have. The CRLF
    # itself is still refused on its own line below. The stripping runs
    # only on a fence candidate (a run of three or more backticks or
    # tildes): `core` is read only by the closing test, which is itself
    # reached only past that candidate check, so the two substitutions
    # over every line of every file -- the bulk of this pass -- bought
    # nothing on the lines that were never candidates.
    core = s
    if (run >= 3 && (c == "`" || c == "~")) {
      sub(/\r$/, "", core)
      sub(/[ \t]+$/, "", core)
    }
  }
  # The fence state belongs to one file. Left to run from the file before, an
  # unclosed fence in one file is cancelled by the first fence in the next, and
  # a tree where two files each have one passes with both of them unbalanced:
  # the rest of each file renders as a code block and the gate says nothing.
  # So the file that is ending is named, and the one starting is reset. The
  # last file is the one END still has, and the same line closes it -- except
  # a trailing empty file, which has no first line for FNR==1 to fire on:
  # FILENAME at END is then that empty file, and naming it blamed an unclosed
  # fence in the file before it on a file with no fence at all, so the report
  # sent the reader to the wrong file. `name` still holds the file that opened
  # the fence, which is the one END names.
  FNR == 1 { if (NR > 1 && infence) unbalanced(name); name = FILENAME; infence = 0; blanks = 0 }
  {
    if (/\r$/) say("a CRLF line ending; .gitattributes writes LF, and git hands a script one that dies on set -u")
    fence_scan($0)
    is_fence = 0
    if (substr(stripped, 1, 3) == "```" || substr(stripped, 1, 3) == "~~~") {
      if (infence) {
        # Only a run of the fence character alone closes: a closing fence
        # carries no info string in CommonMark, so a ```rust line inside the
        # block is content. Closing on it read the rest of the block as
        # prose and the real closing line as a new opening, so everything
        # after it went unchecked inside a fence the gate thought was open.
        if (substr(stripped, 1, 1) == fence_char && run == length(core) && run >= fence_n) { infence = 0; is_fence = 1 }
      } else {
        # A backtick fence whose info string carries a backtick is no fence
        # at all (CommonMark): the line is prose, so the tabs and trailing
        # space on it are checked like prose and the lines after it are not
        # hidden inside a block the renderer never opened. A tilde fence
        # carries no such ban, so only the backtick run is refused here. The
        # inline code span such a line opens is not tracked, so a lone fence
        # line after it reads as an opening fence rather than a span close:
        # a false unclosed report on that stray shape, preferred to
        # hiding prose tabs inside a block no renderer opened.
        if (!(substr(stripped, 1, 1) == "`" && index(substr(stripped, run + 1), "`") > 0)) {
          fence_char = substr(stripped, 1, 1); fence_n = run; infence = 1; is_fence = 1
        }
      }
    }
    if (is_fence) blanks = 0
    if (!infence || is_fence) {
      if ($0 ~ /[ \t]+$/) say("trailing whitespace; it is invisible in the rendered page and rewrites the line in every diff")
      if (index($0, "\t") > 0) say("a hard tab outside a code fence; use spaces, which is what the rest of the file is")
    }
    if (is_fence) next
    if (infence) next
    if ($0 ~ /^[[:space:]]*$/) {
      blanks++
      if (blanks > 1) say("two blank lines in a row; one is a paragraph break, two is a paragraph and a half")
    } else {
      blanks = 0
    }
  }
  END {
    if (infence) unbalanced(name)
  }
' "$@" > "$tmp"

# The last line and the newline after it, which the line pass above cannot
# see: a file whose last line is blank carries a trailing blank line, and one
# whose last byte is not a newline makes every later diff report that line as
# rewritten. One awk process asks it of every file, where the shell loop this
# replaced forked two `tail`s per file -- 34 processes for the tracked set,
# each a fork and exec to read one byte or one line. The record separator is
# a byte the text never carries in practice (SOH, \001), so each file arrives
# as one record holding its whole bytes, final newline included, and the last
# byte and last line are read off it directly. A SOH inside a file splits it
# into fragments that are rejoined with the separator, restoring the bytes;
# the one shape this cannot see is a file whose last byte is the separator
# itself after a newline, which awk reports as ending at that newline. Files
# in ARGV are walked in order so an empty file -- no record at all -- is still
# named: its last line is blank, as `tail -n 1` of it read.
awk '
  function emit(file, rec,   len, ends_nl, blank) {
    if (file == "") return
    len = length(rec)
    ends_nl = (len > 0 && substr(rec, len, 1) == "\n")
    if (len > 0 && !ends_nl)
      printf "%s: no newline at the end of the file; the next diff reports the last line as changed\n", file
    if (len == 0) { printf "%s: a blank line at the end of the file\n", file; return }
    # The last line alone decides the blank check, and it is blank exactly
    # when the body (the record minus its trailing newline) is empty or
    # ends with a newline: two single-byte reads at the tail. The split
    # this replaced allocated one array element per line of every
    # Markdown file to answer a two-byte question about its tail, and
    # kept only the last two elements it built.
    blank = (len == ends_nl)
    if (!blank && substr(rec, len - ends_nl, 1) == "\n") blank = 1
    if (blank) printf "%s: a blank line at the end of the file\n", file
  }
  BEGIN {
    RS = sprintf("%c", 1)
    SOH = RS
    # A name passed twice is walked once: the second occurrence has no
    # record of its own (awk hands its bytes to the first), so the walk
    # below emitted it from an empty record and reported a blank line at
    # its end over a file that ends in a newline. The set the Makefile passes has
    # no duplicates, so this shapes only a hand-passed list.
    nfiles = 0
    for (i = 1; i < ARGC; i++) {
      dup = 0
      for (j = 1; j <= nfiles; j++) if (files[j] == ARGV[i]) dup = 1
      if (!dup) files[++nfiles] = ARGV[i]
    }
    idx = 1; cur = ""; rec = ""
  }
  {
    # A later fragment of the file already in hand (a SOH inside it split
    # the record) rejoins before the walk below: asked first, a fragment
    # would read as the next file still to come, skip past files never
    # started, and name them blank from empty records they never gave.
    if (FILENAME == cur) { rec = rec SOH $0; next }
    while (idx <= nfiles && FILENAME != files[idx]) { emit(files[idx], ""); idx++ }
    emit(cur, rec); cur = FILENAME; rec = $0; idx++
  }
  END {
    emit(cur, rec)
    while (idx <= nfiles) { emit(files[idx], ""); idx++ }
  }
' "$@" >> "$tmp"

if [ -s "$tmp" ]; then
  sort "$tmp" >&2
  echo "every markdown file is checked for tabs, trailing whitespace, unclosed fences and a final newline:" >&2
  echo "  README.md:42: trailing whitespace; it is invisible in the rendered page" >&2
  exit 1
fi
