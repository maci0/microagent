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
trap 'rm -rf "$defs_dir"; rm -f "$tmp" "$tmp.refs" "$tmp.rewritten" "$tmp.resolved" "$tmp.defiles" "$tmp.defiles.paths" "$tmp.fixes" "${stage:-}"' EXIT
unfixed=0
stage=
# The field separator for the bare-citation rows below, spelled once here
# rather than as a command substitution on every row the loop reads: the
# loop runs once per bare citation, and a per-row command substitution
# forked a printf for a constant the whole run shares.
TAB="$(printf '\t')"

# Where each function and constant is defined, per file: the line whose last
# word is the name, and which is a declaration rather than a call. A Zig
# declaration opens with `fn name`, `pub fn name`, `const name`, `pub const
# name` or `pub var name`, indented or not, because a declaration inside a
# struct is the same declaration written inside one, and nothing else in the
# tree spells a name that way. So a line is a definition when it matches one of
# those and the name is a word on it.
# Every source's answers stay in its cache file under $defs_dir for the
# whole run, built once by defs() below. Sources never change mid-run
# (this script writes citations, not sources), so a cache file read once
# stays true for the run.
# Citations interleave sources -- the threat model walks one source, then
# another, then the first again -- and a paired citation used to rescan
# its source's whole cache file in the shell to find one name: 405 source
# switches and 864 lookups in one gated run, each scan walking up to a
# couple of thousand short lines to re-derive an answer the cache already
# held. Instead the citations of one checked file are resolved in one
# awk pass (see the per-file resolution below): the pass loads every
# cited source's cache into a hash keyed by path and name and prints, per
# citation in the order read, the line that name is defined on (empty for
# a bare or undefined one), and the loop below consumes that answer per
# citation from fd 3. First definition only, as the cache holds it: a
# second same-named definition (a test local, a second method) is a
# different symbol the name alone cannot intend, and joining both lines
# made a correct first-definition citation read as matching neither.
defs_for=
defs_file=
lines_for=
lines=

# The line count of $1 in $lines, counted once per source per run: bare and
# ranged citations ask for it, and they interleave sources the way
# citations do, so counting it with a forked awk on every switch was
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
  # would have been a stale answer. Sets $defs_file for $1: the per-file
  # resolution pass below reads the cache files, so a citation pays no
  # scan of its own.
  if [ "$1" = "$defs_for" ]; then
    return
  fi
  defs_for="$1"
  defs_file="$defs_dir/$1.defs"
  if [ ! -f "$defs_file" ]; then
    mkdir -p "${defs_file%/*}"
    awk '
      match($0, /^[ \t]*(pub )?(inline |noinline )?(fn|const|var) +[A-Za-z_][A-Za-z0-9_]*/) {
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
  # Resolve every paired citation in this file in one pass before the
  # loop below checks any of them. The pass loads the cached definitions
  # of the sources this file cites -- built here by defs(), once per
  # source per run as they were when the loop asked one at a time -- and
  # prints one line per citation in read order: the definition line for
  # its symbol, empty for a bare citation (no symbol beside it) and for
  # a symbol its source does not define. The loop consumes those answers
  # from fd 3 in citation order, so a citation pays one read instead of
  # a rescan of its source's cache. The pass reads the refs file first
  # and the caches after it, keyed by the path each citation named; a
  # citation naming a source that is not in the tree has no cache and
  # resolves empty, and the loop reports it before it asks. The cache
  # lines are `name line` over a space, and the staging list carries one
  # `path<TAB>cachefile` pair per cited source, so the key the hash is
  # loaded under is the path the citation named, never a filename the
  # pass had to guess from. A source cited only by bare citations needs
  # no cache and builds none: its line count and body checks below read
  # the source itself, as they did.
  : > "$tmp.defiles"
  if [ -s "$tmp.refs" ]; then
    # One awk pass prints the distinct cited sources that are in the tree,
    # so building their definition caches costs one sort in place of a
    # shell loop that re-read every citation (a paired citation re-read was
    # one read plus a `[ -f ]` test per citation, ~900 of them on the
    # threat model) and then sorted the same lines it had just appended.
    # The pass reads the refs, never the sources: the `[ -f ]` test it
    # replaces is dropped because defs() covers a missing source the same
    # way the awk build below covers it -- an empty cache read as either
    # an undefined symbol or an absent file, both findings the reader
    # loop reports -- and the loop below tests `[ ! -f "$path" ]` before
    # it asks, so a cited source that is not there is named there and
    # never reaches a cache. awk's `seen` keeps each source printed once,
    # so no sort follows it.
    awk '
      {
        rest = $0
        comma = index(rest, ",")
        if (!comma) next
        rest = substr(rest, comma + 1)
        bt = index(rest, "`")
        if (!bt) next
        rest = substr(rest, bt + 1)
        sub(/`$/, "", rest)
        colon = index(rest, ":")
        path = substr(rest, 1, colon - 1)
        if (path in seen) next
        seen[path] = 1
        print path
      }
    ' "$tmp.refs" > "$tmp.defiles.paths"
    : > "$tmp.defiles"
    while IFS= read -r _path; do
      [ -n "$_path" ] || continue
      [ -f "$_path" ] || continue
      defs "$_path"
      printf '%s\t%s\n' "$_path" "$defs_file" >> "$tmp.defiles"
    done < "$tmp.defiles.paths"
    awk -v refs="$tmp.refs" -v stage="$tmp.defiles" '
      BEGIN {
        while ((getline row < stage) > 0) {
          tab = index(row, "\t")
          src[substr(row, 1, tab - 1)] = substr(row, tab + 1)
        }
        close(stage)
      }
      FILENAME == refs {
        if ($0 == "") { print ""; next }
        # The name is the text between the first two backticks, when a
        # comma follows it; without the comma the citation is bare and
        # resolves empty, as the loop below reads it.
        rest = substr($0, 2)
        end = index(rest, "`")
        cand = substr(rest, 1, end - 1)
        after = substr(rest, end + 1)
        sub(/^[ \t]+/, "", after)
        if (substr(after, 1, 1) != ",") { print ""; next }
        bt = index(after, "`") + 1
        loc = substr(after, bt)
        sub(/`$/, "", loc)
        colon = index(loc, ":")
        path = substr(loc, 1, colon - 1)
        sym = cand
        while ((dot = index(sym, ".")) > 0) sym = substr(sym, dot + 1)
        cache = src[path]
        if (cache == "") { print ""; next }
        # The cache is loaded lazily on its first citation naming this
        # path, straight from the staged file: getline reads it in this
        # pass, so no second staging of its lines is needed.
        if (!(path in loaded)) {
          loaded[path] = 1
          while ((getline row < cache) > 0) {
            sp = index(row, " ")
            got = substr(row, sp + 1)
            defs_seen[path SUBSEP substr(row, 1, sp - 1)] = got
          }
          close(cache)
        }
        key = path SUBSEP sym
        print (key in defs_seen ? defs_seen[key] : "")
        next
      }
    ' "$tmp.refs" > "$tmp.resolved"
  else
    : > "$tmp.resolved"
  fi
  : > "$tmp.fixes"
  : > "$tmp.bare"
  exec 3< "$tmp.resolved"
  while read -r ref; do
    # The resolution for this citation, in read order: read even for an
    # empty ref, which the loop skips, so the two streams stay paired.
    # `IFS=` keeps a leading empty answer empty; a bare citation's
    # answer is empty by construction and never asked below.
    IFS= read -r got <&3 || got=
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
    # The line the citation names, at its value: padding to a fixed width
    # (`:0000000001`) is the same line `got` spells without padding, so the
    # symbol compare below reads numbers rather than spellings. `span`
    # itself keeps the prose's spelling, which the rewrite matches on.
    want=${want#"${want%%[!0]*}"}; want=${want:-0}

    if [ ! -f "$path" ]; then
      printf '%s: cites %s, which is not in the tree\n' "$file" "$path" >> "$tmp"
      unfixed=1
      continue
    fi

    if [ -n "$sym" ]; then
      if [ -z "$got" ]; then
        printf '%s: cites %s, which %s does not define\n' "$file" "$sym" "$path" >> "$tmp"
        unfixed=1
        continue
      fi
      if [ "$got" != "$want" ]; then
        if [ "$fix" = 1 ]; then
          # The rewrite is staged, not run per citation here: one awk pass
          # after this file's loop (below) applies every staged pair in a
          # single read of the file. Running the rewrite per stale citation
          # rescanned and rewrote the whole file per citation -- 64 stale
          # citations on the threat model meant 64 full-file awk passes and
          # renames for one repair run. The tuple carries the name as
          # written, the path, the span as written and the definition line:
          # the batch pass matches the pair (name, path:span), never the
          # span alone, which is what makes a shared span safe. A span is
          # not unique in a document: the threat model cites
          # `optionalCeiling` at one line in five table rows and three prose
          # paragraphs, and a rewrite that matched the span on its own
          # replaced every one of them with the line of whichever symbol
          # the reader reached first, so the pairs traded places between
          # runs and the repair never converged. Only the citation naming
          # this symbol is rewritten, and the ones sharing its line keep
          # what they had. The batch pass also matches a pair the Markdown
          # wrapped across a line break, as the per-citation pass did.
          printf '%s\t%s\t%s\t%s\n' "$written" "$path" "$span" "$got" >> "$tmp.fixes"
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
    # most seven digits in this tree, and a span whose significant digits
    # run wider than that is past every file it could name. Forking an awk
    # per bare or ranged citation to add three numbers the shell holds was
    # pure fork cost. Leading zeros are stripped before the length is
    # measured, so padding a citation to a fixed width (`:0000000001`)
    # reads at its value rather than as an enormous reference, and peeled
    # off the copies the comparisons below read so a padded spelling is
    # also compared decimally rather than as octal in `$(( ))` contexts.
    end_span="${span##*-}"
    want=${want#"${want%%[!0]*}"}; want=${want:-0}
    end_span=${end_span#"${end_span%%[!0]*}"}; end_span=${end_span:-0}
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
      # Staged, not scanned here: one pass after this file's loop answers
      # every bare citation, loading each cited source once, in place of
      # an awk fork plus a full-file scan per citation (15 bare citations
      # on the threat model, five of them into the 14959-line main.zig).
      # The tuple is (path, span as written, want, end_span); the pass
      # below appends the finding this branch used to append inline, and
      # the findings are sorted at the end of the run, so deferring the
      # append past the loop changes no output.
      printf '%s\t%s\t%s\t%s\n' "$path" "$span" "$want" "$end_span" >> "$tmp.bare"
    fi
  done < "$tmp.refs"
  exec 3<&-
  if [ -s "$tmp.bare" ]; then
    awk -F '\t' '
      function answer(path,   n, line, rest) {
        if (!(path in loaded)) {
          loaded[path] = 1
          n = 0
          while ((getline line < path) > 0) {
            n += 1
            rest = line
            sub(/^[ \t]+/, "", rest)
            iscode[path SUBSEP n] = (rest != "" && rest !~ /^\/\//)
          }
          close(path)
        }
      }
      {
        answer($1)
        code = 0
        for (ln = $3; ln <= $4; ln++) if (iscode[$1 SUBSEP ln]) { code = 1; break }
        print $0 "\t" code
      }' "$tmp.bare" > "$tmp.bare.out"
    while IFS="$TAB" read -r _bpath _bspan _bwant _bend _bbody; do
      [ -n "$_bpath" ] || continue
      if [ "$_bbody" != 1 ]; then
        # because: the backticks are literal Markdown in the message, not a command substitution
        # shellcheck disable=SC2016
        printf '%s: cites %s:%s, a line with no code on it; name the symbol with it (`sym`, `%s:<line>`) so the pair is checked\n' \
          "$file" "$_bpath" "$_bspan" "$_bpath" >> "$tmp"
        unfixed=1
      fi
    done < "$tmp.bare.out"
  fi
  # One rewrite pass for every stale citation staged above, replacing a
  # full-file awk scan plus rename per citation. The tuples are
  # (written, path, span, got) and the pass matches each pair by literal
  # index/substr, so the `.` in a qualified `config.parse` is the
  # character it is rather than a wildcard. Staged beside the file it
  # replaces: `mv` from the run's $tmp is a copy across filesystems
  # whenever $tmp is not on the file's own, and a reader during that copy
  # sees a half-written file; beside the target the rename is atomic.
  if [ "$fix" = 1 ] && [ -s "$tmp.fixes" ]; then
    stage="$(mktemp "$(dirname -- "$file")/.check-refs.XXXXXX")"
    awk -v fixes="$tmp.fixes" '
      BEGIN {
        nsym = 0
        while ((getline row < fixes) > 0) {
          split(row, f, "\t")
          if (!(f[1] in seen)) {
            seen[f[1]] = 1
            nsym += 1
            symlist[nsym] = f[1]
            cnt[f[1]] = 0
          }
          cnt[f[1]] += 1
          key = f[1] SUBSEP cnt[f[1]]
          tail[key] = "`" f[2] ":" f[3] "`"
          repl[key] = "`" f[2] ":" f[4] "`"
        }
        close(fixes)
      }
      function ends_with(text, tail) {
        return length(text) >= length(tail) && substr(text, length(text) - length(tail) + 1) == tail
      }
      function fix_sym(text, sym,   needle, out, scan, pos, post, mid, i, t, matched) {
        needle = "`" sym "`"
        out = ""
        scan = text
        while ((pos = index(scan, needle)) > 0) {
          out = out substr(scan, 1, pos - 1) needle
          post = substr(scan, pos + length(needle))
          mid = post
          sub(/^[ \t]*/, "", mid)
          matched = 0
          if (substr(mid, 1, 1) == ",") {
            mid = substr(mid, 2)
            sub(/^[ \t]*/, "", mid)
            for (i = 1; i <= cnt[sym]; i++) {
              t = tail[sym SUBSEP i]
              if (substr(mid, 1, length(t)) == t) {
                out = out substr(post, 1, length(post) - length(mid)) repl[sym SUBSEP i]
                scan = substr(mid, length(t) + 1)
                matched = 1
                break
              }
            }
          }
          if (!matched) scan = post
        }
        return out scan
      }
      function fix_all(text,   i) {
        for (i = 1; i <= nsym; i++) text = fix_sym(text, symlist[i])
        return text
      }
      # A pair the Markdown broke after the name has a line ending between
      # the comma and the path, so a line ending with a staged name and its
      # comma is held over and joined onto the next line before the pair is
      # matched, and written back out as the one line it was read as. Only a
      # break the prose wrote inside this citation is taken; every other
      # line ending is left where it is.
      {
        trimmed = $0
        sub(/[ \t]+$/, "", trimmed)
        held = 0
        for (i = 1; i <= nsym; i++) {
          if (ends_with(trimmed, "`" symlist[i] "`,")) { held = 1; break }
        }
        if (held) {
          if (pending != "") print pending
          pending = trimmed
          next
        }
        rest = $0
        sub(/^[ \t]+/, "", rest)
        line = (pending == "" ? $0 : pending " " rest)
        pending = ""
        print fix_all(line)
      }
      END { if (pending != "") print pending }' \
        "$file" > "$stage"
    mv "$stage" "$file"
    stage=
  fi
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
