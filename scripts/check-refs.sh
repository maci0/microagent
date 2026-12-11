#!/bin/sh
# docs/threat-model.md names the function behind every control and cites it as
# `symbol`, `path:line`. The symbol is what a reader searches for; the line is
# what a reader jumps to, and it was written by hand next to a diff that moved
# the function. Nothing asked where it ended up, so a control could cite a line
# a hundred lines above its own body and a reader following the citation would
# be reading the wrong function. 0.2.0 fixed the references that were stale then
# and nothing has asked since.
#
# What is checked is the pair, not the prose: a citation that names a symbol and
# a file has to name the line that symbol is defined on, so a moved function
# fails the gate rather than the reader. The symbol may be written qualified with
# the module it is reached through, as the threat model writes it (`config.parse`,
# `net.urlCarriesKey`); the module is prose and the name after the dot is what the
# source defines. A citation with no symbol beside it is a line inside a body,
# which nothing in the file names, so the file and the range are asked, a line
# past the end of the file is refused, and a line with no code on it is reported:
# a bare citation is only right until something is inserted above it, and where
# the line lands on a comment is how a drifted one shows. Pair it and the pair is
# checked from then on.
#
# The definitions are read from the sources, so a symbol the source no longer
# has is a finding as well: a control citing a function that was deleted is a
# control describing nothing.
#
# Usage: check-refs.sh [-f] <file.md> [file.md ...]
#   -f  rewrite each stale citation to the line its symbol is defined on
set -eu

fix=0
if [ "${1:-}" = "-f" ] || [ "${1:-}" = "--fix" ]; then
  fix=1
  shift
fi
# A file literally named `-f` is read as the flag; `--` ends the flags, so a
# citation list naming one still reaches the reader below.
if [ "${1:-}" = "--" ]; then
  shift
fi

test "${1:-}" != "" || { echo "usage: check-refs.sh [-f] <file.md> [file.md ...]" >&2; exit 1; }

# because: CDPATH= is a per-command environment prefix, not an assignment
# shellcheck disable=SC1007
root="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$root"

tmp="$(mktemp)"
# A directory beside it for the per-file answers below: a citation list this
# size asks for the definitions in the same three files hundreds of times, and
# reading them again for each citation spent most of the gate's runtime on
# work it had already done. The answers are cached per file for the run.
defs_dir="$tmp.defs"
mkdir "$defs_dir"
trap 'rm -rf "$defs_dir"; rm -f "$tmp" "$tmp.refs" "$tmp.rewritten" "${stage:-}"' EXIT
unfixed=0
stage=

# Where each function and constant is defined, per file: the line whose last
# word is the name, and which is a declaration rather than a call. A Zig
# declaration opens with `fn name`, `pub fn name`, `const name`, `pub const
# name` or `pub var name`, indented or not, because a declaration inside a
# struct is the same declaration written inside one, and nothing else in the
# tree spells a name that way. So a line is a definition when it matches one of
# those and the name is a word on it.
# Answers for the most recently asked-about source stay in variables, so a
# repeat ask costs nothing; every source's answers stay in its cache file
# under $defs_dir for the whole run, and asking about another source
# repoints at its cache file rather than rebuilding it. Sources never
# change mid-run (this script writes citations, not sources), so a cache
# file read once stays true for the run.
# Citations interleave sources -- the threat model walks one source, then
# another, then the first again -- so holding only the last source's
# answer forked a printf|tr pair to name the cache file and an awk over
# that file for nearly every citation: 395 such switches and 853 lookups
# in one gated run, each re-deriving an answer the run had already
# printed. The lookups no longer fork at all: a definitions file holds one
# short line per definition in one source, and the shell reads it with its
# own loop where the forked awk read it before. The cache name is the
# source path under $defs_dir by concatenation, so naming it is not a
# fork either; the directory it needs is made once, when the file is.
defs_for=
defs_file=
lines_for=
lines=
got_for=
got_file=
got=

lookup() {
  if [ "$1" = "$got_for" ] && [ "$defs_file" = "$got_file" ]; then
    return
  fi
  got_for="$1"
  got_file="$defs_file"
  # The first definition only: a second same-named definition (a test local,
  # a second method) is a different symbol the name alone cannot intend,
  # and joining both lines made a correct first-definition citation read
  # as matching neither. The `break` keeps the scan from printing the rest.
  got=
  _sym="$1"
  while IFS= read -r _line || [ -n "$_line" ]; do
    if [ "${_line%% *}" = "$_sym" ]; then
      got="${_line#* }"
      break
    fi
  done < "$defs_file"
}

# The line count of $1 in $lines, counted once per source per run: bare and
# ranged citations ask for it, and they interleave sources the way the
# lookups above do, so counting it with a forked awk on every switch was
# 472 forks in the same run. The count is written beside the definitions
# cache and read back with the shell's own read, so later switches fork
# nothing.
lines_of() {
  if [ "$1" = "$lines_for" ]; then
    return
  fi
  lines_for="$1"
  _count_file="$defs_dir/$1.lines"
  if [ -f "$_count_file" ]; then
    IFS= read -r lines < "$_count_file" || true
  else
    lines="$(awk 'END { print NR }' "$1")"
    mkdir -p "${_count_file%/*}"
    printf '%s\n' "$lines" > "$_count_file"
  fi
}

defs() {
  # Read once per file per run: the same source answers every citation that
  # names it, and the list is what the whole run is asked for. The file is
  # read as it stands at the first citation that names it, which is where a
  # rewrite above (there is none: this script writes citations, not sources)
  # would have been a stale answer. Sets $defs_file for $1 instead
  # of printing the whole list: the caller reads the cache file directly,
  # so a citation pays one shell scan of the cache, not a forked helper.
  if [ "$1" = "$defs_for" ]; then
    return
  fi
  defs_for="$1"
  defs_file="$defs_dir/$1.defs"
  if [ ! -f "$defs_file" ]; then
    mkdir -p "${defs_file%/*}"
    awk '
      match($0, /^[ \t]*(pub )?(inline )?(fn|const|var) +[A-Za-z_][A-Za-z0-9_]*/) {
        rest = substr($0, RSTART, RLENGTH)
        if (match(rest, /[A-Za-z_][A-Za-z0-9_]*[ \t]*$/)) {
          name = substr(rest, RSTART, RLENGTH)
          sub(/[ \t]+$/, "", name)
          if (!(name in seen)) print name, FNR
          seen[name] = 1
        }
      }
    ' "$1" > "$defs_file.tmp"
    mv "$defs_file.tmp" "$defs_file"
  fi
}

for file in "$@"; do
  # Every `path:line` or `path:a-b` in the file, with the symbol in the
  # backticks immediately before it when there is one. The symbol is captured
  # from the same backtick run, so `foo`, `src/a.zig:1` yields the pair and
  # "checked at `src/a.zig:1`" yields the path alone. The symbol may be
  # qualified with the module it is reached through, as the threat model
  # writes it (`config.parse`, `net.urlCarriesKey`, `update.run`): the module
  # is prose and the name after the dot is what the source defines, so the
  # qualifier is dropped before the name is looked up. Without that the
  # qualified citations were read as bare ones and never checked at all, which
  # is how a control came to cite a line a hundred lines above its own body.
  status=0
  # A wrapped pair is read by flattening the line breaks first. Without that the
  # adjacency the pattern asks for was never met by a citation in a long table row
  # that breaks between `sym`, and the path naming its line: ten of the threat
  # model's citations were in that shape and every one had drifted onto unrelated
  # code, because a citation the gate cannot read is one it agrees with whatever it
  # happens to say. The rewrite below matches the path span on its own, so the
  # wrapped shape is repaired the same way as one written on a single line.
  # The status guard covers the read as well as the grep: `tr` is a producer in a
  # pipeline under `set -e`, so a missing file aborts the script before the
  # `|| status` can record it, and the gate's own fixture checks that a missing
  # input is refused rather than read as an empty citation list.
  test -r "$file" || {
    printf '%s: cannot be read, so its citations cannot be checked\n' "$file" >&2
    exit 1
  }
  # because: the backticks are literal Markdown code spans, not command substitution
  # shellcheck disable=SC2016
  { tr '\n' ' ' < "$file" || true; } |
    grep -oE '`[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*`[[:space:]]*,[[:space:]]*`src/[A-Za-z0-9_/.-]+\.zig:[0-9]+(-[0-9]+)?`|`src/[A-Za-z0-9_/.-]+\.zig:[0-9]+(-[0-9]+)?`' \
    > "$tmp.refs" || status=$?
  [ -f "$file" ] || {
    printf '%s: is not in the tree\n' "$file" >&2
    exit 1
  }
  [ "$status" -le 1 ] || exit 1
  while read -r ref; do
    [ -n "$ref" ] || continue
    # because: the single quotes are the point, they carry the literal backtick
    # and bracket of the citation rather than a value from the environment
    # shellcheck disable=SC2016
    # The pair is read with shell pattern stripping rather than a grep and
    # two seds per citation: the refs file holds one citation per line, and
    # 873 citations forked four helpers each to split text the reader above
    # already matched. `written` is the text between the backticks before
    # the comma, `loc` the path:span between the backticks after it, and a
    # bare citation has no comma so it takes the else branch as before.
    bt='`'
    # because: the backticks are literal Markdown, not command substitution
    # shellcheck disable=SC2016
    # Positional, not a separator spelling: the text between the first two
    # backticks is the name (pair) or the location (bare), and what follows
    # decides which. A bare citation is followed by nothing (the match ends
    # at its closing backtick); a pair is followed by whitespace, a comma,
    # whitespace and the location. Naming one separator spelling here is
    # what let the double-space and wrapped shapes fall through to the bare
    # reading, where any code line passed.
    rest="${ref#"$bt"}"
    cand="${rest%%"$bt"*}"
    after="${rest#"$cand"}"
    after="${after#"$bt"}"
    leading="${after%%[![:space:]]*}"
    after="${after#"$leading"}"
    case "$after" in
      ','* )
        written="$cand"
        # The module qualifier is prose; the source defines the name after the dot.
        sym="${written##*.}"
        loc="${after#*"$bt"}"
        loc="${loc%"$bt"}"
        ;;
      *)
        written=""
        sym=""
        loc="$cand"
        ;;
    esac
    path="${loc%%:*}"
    span="${loc#"$path":}"
    want="${span%%-*}"

    if [ ! -f "$path" ]; then
      printf '%s: cites %s, which is not in the tree\n' "$file" "$path" >> "$tmp"
      unfixed=1
      continue
    fi

    if [ -n "$sym" ]; then
      defs "$path"
      lookup "$sym"
      if [ -z "$got" ]; then
        printf '%s: cites %s, which %s does not define\n' "$file" "$sym" "$path" >> "$tmp"
        unfixed=1
        continue
      fi
      if [ "$got" != "$want" ]; then
        if [ "$fix" = 1 ]; then
          # The citation keeps whatever the prose put in front of the name: the
          # name is matched as it is written, qualified or not, so a rewrite
          # leaves `config.parse` alone. Write and rename, portable to both seds.
          #
          # The rewrite matches the pair rather than the path span alone, which
          # is what makes a shared span safe, and it is not a nicety. A span is
          # not unique in a document: the threat model cites `optionalCeiling`
          # at one line in five table rows and three prose paragraphs, and a
          # rewrite that matched the span on its own replaced every one of them
          # with the line of whichever symbol the reader reached first. The pairs
          # then traded places between runs and `make check-refs FIX=1` never
          # converged: each pass moved one pair onto another's line and the next
          # pass moved it back, so the repair could not reach a clean run no
          # matter how many times it was asked. Only the citation naming this
          # symbol is rewritten, and the ones sharing its line keep what they had.
          #
          # The pair is matched across a line break as well as on one line. A
          # citation the Markdown wrapped puts `sym`, at the end of one line and
          # `src/foo.zig:N` on the next, which the reader above flattens before
          # it matches anything; a line-oriented rewrite never sees that shape
          # and reported the move without writing one.
          #
          # awk rather than sed, because the two shapes are one rewrite and sed
          # matches inside a line, so the shape spanning a break would need every
          # line of the file folded into the pattern space first.
          #
          # The name is passed as a literal and matched with index/substr rather
          # than as a regexp, so the `.` in a qualified `config.parse` is the
          # character it is rather than a wildcard that also matches the name of
          # some other symbol.
          # Staged beside the file it replaces: `mv` from the run's $tmp is a
          # copy across filesystems whenever $tmp is not on the file's own,
          # and a reader during that copy sees a half-written file. Beside
          # the target the rename is atomic, so a concurrent reader sees the
          # old citations or the new ones, never a torn file between them.
          stage="$(mktemp "$(dirname -- "$file")/.check-refs.XXXXXX")"
          awk -v sym="$written" -v path="$path" -v span="$span" -v got="$got" \
              'function replace(text, pattern, value,   pos) {
                 while ((pos = index(text, pattern)) > 0)
                   text = substr(text, 1, pos - 1) value substr(text, pos + length(pattern))
                 return text
               }
               function ends_with(text, tail) {
                 return length(text) >= length(tail) && substr(text, length(text) - length(tail) + 1) == tail
               }
               function fix_pair(text,   out, scan, pos, post, mid, tail, needle) {
                 # Every separator spelling the reader accepts is rewritten
                 # with the separator kept as written. The scan walks the
                 # line left to right copying into `out`, so a name whose
                 # separator does not lead to this span is kept verbatim and
                 # never re-found, and pairs sharing a span keep trading
                 # nothing. The canonical literal needs no special case: it
                 # is one spelling of the separator this walk accepts.
                 needle = "`" sym "`"
                 tail = "`" path ":" span "`"
                 out = ""
                 scan = text
                 while ((pos = index(scan, needle)) > 0) {
                   out = out substr(scan, 1, pos - 1) needle
                   post = substr(scan, pos + length(needle))
                   mid = post
                   sub(/^[ \t]*/, "", mid)
                   if (substr(mid, 1, 1) == ",") {
                     mid = substr(mid, 2)
                     sub(/^[ \t]*/, "", mid)
                     if (substr(mid, 1, length(tail)) == tail) {
                       out = out substr(post, 1, length(post) - length(mid)) "`" path ":" got "`"
                       scan = substr(mid, length(tail) + 1)
                       continue
                     }
                   }
                   scan = post
                 }
                 return out scan
               }
               # A pair the Markdown broke after the name has a line ending
               # between the comma and the path, so a line ending with the name
               # and its comma is held over and joined onto the next line before
               # the pair is matched, and written back out as the one line it was
               # read as. Only a break the prose wrote inside this citation is
               # taken; every other line ending is left where it is.
               {
                 trimmed = $0
                 sub(/[ 	]+$/, "", trimmed)
                 if (ends_with(trimmed, "`" sym "`,")) {
                   if (pending != "") print pending
                   pending = trimmed
                   next
                 }
                 rest = $0
                 sub(/^[ 	]+/, "", rest)
                 line = (pending == "" ? $0 : pending " " rest)
                 pending = ""
                 print fix_pair(line)
               }
               END { if (pending != "") print pending }' \
            "$file" > "$stage"
          mv "$stage" "$file"
          stage=
          printf '%s: moved %s from %s:%s to %s:%s\n' "$file" "$sym" "$path" "$want" "$path" "$got" >> "$tmp"
        else
          printf '%s: cites %s at %s:%s, where it is defined on line %s\n' \
            "$file" "$sym" "$path" "$want" "$got" >> "$tmp"
          unfixed=1
        fi
        continue
      fi
    fi

    # A paired citation whose line is already its definition and whose span
    # is that single line is in range by construction: got is a line of
    # $path (the definitions were read from it), so the range walk below
    # can only pass. Spans naming a range, and bare citations, keep it.
    # A qualified pair (`Servers.call`) is the exception: the name after the
    # dot was checked against the first definition of that name in the file,
    # and a later line defining the same name again (a test local, a second
    # method) or a same-named field passes on the first definition's line
    # alone. Only an unqualified name whose definition this line is skips
    # the walk; a qualified name still has its range checked, and a line
    # that is not the first definition was already refused above.
    if [ -n "$sym" ] && [ "$span" = "$want" ] && [ "$written" = "$sym" ]; then
      continue
    fi
    lines_of "$path"
    # The bounds check is arithmetic the shell already has: `want` and the
    # end of `span` are digits the reader above matched, so the only
    # coercion left is the enormous-reference refusal, which a length
    # comparison gives without shell integer overflow -- a line count is at
    # most seven digits in this tree, and a span wider than that is past
    # every file it could name. Forking an awk per bare or ranged citation
    # to add three numbers the shell holds was pure fork cost.
    end_span="${span##*-}"
    if [ "${#want}" -gt 7 ] || [ "${#end_span}" -gt 7 ] || [ "$want" -lt 1 ] || [ "$end_span" -lt "$want" ] || [ "$end_span" -gt "$lines" ]; then
      printf '%s: cites %s:%s and the file has %s lines\n' "$file" "$path" "$span" "$lines" >> "$tmp"
      unfixed=1
      continue
    fi

    # A citation with no symbol beside it is a line inside a body, and a body
    # line is code. The line a reader lands on being a comment or an empty one
    # means the citation drifted: the control it names moved and the line stayed.
    # The pair above cannot see that, because the pair is rewritten by hand next
    # to the diff, while a bare line is only ever right until something is
    # inserted above it. This is a finding rather than a rewrite, because the
    # gate has nothing to move a bare citation to: only the prose knows which
    # function the line belongs to now. Pair the citation and the check covers
    # it from then on.
    if [ -z "$sym" ]; then
      end="${span##*-}"
      body="$(awk -v a="$want" -v b="$end" 'BEGIN { code = 0 } FNR >= a && FNR <= b { line = $0; sub(/^[ \t]+/, "", line); if (line != "" && line !~ /^\/\//) code = 1 } END { print code }' "$path")"
      if [ "$body" != 1 ]; then
        # because: the backticks are literal Markdown in the message, not a command substitution
        # shellcheck disable=SC2016
        printf '%s: cites %s:%s, a line with no code on it; name the symbol with it (`sym`, `%s:<line>`) so the pair is checked\n' \
          "$file" "$path" "$span" "$path" >> "$tmp"
        unfixed=1
      fi
    fi
  done < "$tmp.refs"
  rm -f "$tmp.refs"
done

if [ -s "$tmp" ]; then
  sort -u "$tmp" >&2
  if [ "$fix" = 1 ] && [ "$unfixed" = 0 ]; then
    echo "citations rewritten; run the check again to see what is left" >&2
    exit 0
  fi
  # The list above is the whole report. A hint naming one fixed citation sent a
  # reader to a line that was not wrong, which made the gate read as disagreeing
  # with itself, so there is none past the repair command.
  echo "source citations are stale or invalid" >&2
  echo "  'make check-refs FIX=1' rewrites each to the line its symbol is on" >&2
  exit 1
fi
