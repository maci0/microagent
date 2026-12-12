#!/bin/sh
# Both dependency sets here are a manifest and the lock uv compiles from it, and
# both answer the same four questions. A lock left behind from an earlier pin
# still installs, still hashes every artifact, and still runs, so the release a
# benchmark or a gate was measured against stops being the one the manifest
# names and nothing fails until a number is quietly incomparable. A lock is
# generated, so it is read here and never written: the checks are that every
# requirement in the manifest is pinned to one exact version, that every pin in
# the manifest is in the lock at the same version, that no lock entry arrives
# without a valid SHA-256 hash, which is what an artifact installed unverified
# would be, and that every lock entry is reachable from a manifest pin, so a
# lock carrying a package no requirement asks for is refused rather than
# installed into the venv a score or a gate is run in. The exactness question
# comes first because it is the one a digest cannot answer: a `>=` in a manifest
# resolves to whichever release the index offers at install time, so the lock
# beside it carries a digest for a version the gate never chose and the next
# machine installs a pair no reviewed artifact describes. Regenerating is the
# `uv pip compile` at the top of each manifest.
#
# The Harbor set is a lock nothing else in the tree regenerates, and the linter
# set is the one a contributor can hand-edit: it lives at the root rather than
# in a directory, and a linter bump that needs a package `uv` would not choose
# is a line typed into a file that looks generated. CI installs that file with
# `--require-hashes`, which refuses an unhashed entry there and nowhere else, so
# a laptop running `make check` is the run that catches a hand edit. Same
# questions, same answers, one script.
#
# Both paths arrive as arguments so the Makefile stays the one place each
# dependency set is written down, and so the Harbor directory is spelled once.
#
# One read of the lock answers its four questions below, so the tagged lines
# are separate streams by construction rather than by four reads of one file.
set -eu

: "${1:?usage: lint-lock.sh <manifest> <lock>}"
: "${2:?usage: lint-lock.sh <manifest> <lock>}"

manifest="$1"
lock="$2"
for file in "$manifest" "$lock"; do
  test -f "$file" || { echo "no $file, so this dependency set is undeclared" >&2; exit 1; }
done
bad=0
# Every requirement in the manifest, with or without its version: a `==` pin is
# the version the lock is asked to agree with, and anything else is a range, a
# marker or an unparsed line. A wildcard is not one either, so the version the
# pin pattern accepts carries no `*`: `ruff==0.16.*` is a range uv re-resolves
# at install time, and reading it as a pin would ask the lock for a version no
# manifest states. The manifest is read once into a snapshot and both seds
# run over that snapshot, because two reads of the path are two reads of
# whatever is there at two moments: a manifest rewritten between them (an
# editor saving, a concurrent checkout or regeneration) answers the exactness
# question from one file and the pin question from another, so the gate can
# pass a pair no single manifest ever described, or refuse a pair that matches.
# The two seds stay separate because a versionless line is not an error
# here: the version of a line nobody can parse is a pin whose lock entry is then
# neither verified against a pin nor reachable from a root, and the orphan check
# below reports that.
manifest_text="$(cat "$manifest")"
# The lock is read into a snapshot too, for the same reason one step wider:
# the manifest snapshot above is taken now and the lock was read from its
# path much later, at the awk below, so a manifest rewritten between the two
# reads (an editor saving, a concurrent checkout or regeneration) answered
# from the old manifest against a lock the new manifest was never checked
# against -- and the gate passed a pair no single pair of files ever
# described, at the exact moment a bump was landing. Reading both now
# narrows that to one pair, and the re-read before the verdicts below
# refuses a pair that changed under the check rather than reporting on a
# snapshot the tree no longer holds: a refusal to describe a moving pair
# is the honest answer, and the next run describes the settled one.
lock_text="$(cat "$lock")"
# The parse copies drop a trailing CR per line (a CRLF pair): uv reads a
# requirements file in text mode, where CRLF is a line ending, so a CRLF
# manifest pinning `ruff==1.0\r` is the same pin as its LF spelling.
# Reading the CR as part of the version refused that pair as unpinned
# (the exactness grep anchors at end of line) and the CRLF lock as
# rootless (its `-r` line never equalled the manifest path), verdicts
# over line endings no installer reads. The snapshots above stay raw
# for the torn-pair re-read below, and only the trailing CR goes: a CR
# mid-line is not a line ending in any text mode and stays to be
# refused as unread, where a blanket removal would have hidden it.
manifest_norm="$(printf '%s\n' "$manifest_text" | awk '{ sub(/\r$/, ""); print }')"
lock_norm="$(printf '%s\n' "$lock_text" | awk '{ sub(/\r$/, ""); print }')"
# A requirement name allows one optional extras bracket (`pkg[extra]==1.0`),
# which uv writes into a lock verbatim: a name pattern without the bracket
# read such a line as no pin at all, so the set was refused as undeclared, and
# in the lock the same miss skipped the entry whole -- no hash verdict and no
# orphan verdict either, so an unverified bracketed entry passed this gate
# while the identical unbracketed entry failed it. The bracket is spelled
# `\[[^]]*\]` because a `]` leading a bracket expression is not portable:
# the sed and awk here read `[]...]` as a class holding `]` and the letters
# after it rather than as a bracket opening, so that spelling matched no
# bracketed name at all and the fix it describes was invisible to both.
# The requirement read keeps the whole first word rather than a name carved
# out of it: the spelling it replaces ate the line's first character before
# its capture began (`[^#]`), so every unindented requirement reached the
# exactness check one letter short -- invisible while the check only asked
# whether the remainder still held a `==`, and a false refusal the moment
# the bracket is carved by pattern instead. One word, captured whole, asks
# the same question of the line uv reads.
# The pin read allows the same leading whitespace the requirement read
# allows: anchored at column one it dropped an indented pin whole, so the
# exactness check (which reads the trimmed first word) saw a valid pin no
# lock entry was ever asked for, and a manifest pinning a second package
# only off column one passed against a lock that never carried it. An
# empty version is not a pin either: `ruff==` asked the lock for an empty
# version and passed when the lock spelled one, though uv installs no such
# requirement, so the version carries one character at least on both reads.
pinned_lines="$(printf '%s\n' "$manifest_norm" | sed -nE 's/^[[:blank:]]*([A-Za-z0-9_.-]*(\[[^]]*\])?==[A-Za-z0-9_.!+-]+)(.*)/\1/p')"
requirement_lines="$(printf '%s\n' "$manifest_norm" | sed -nE 's/^[[:blank:]]*([^#[:blank:]][^[:blank:]]*)/\1/p')"
unexact="$(printf '%s\n' "$requirement_lines" | grep -vE '^[A-Za-z0-9_.-]+\[[^]]+\]==[A-Za-z0-9_.!+-]+$|^[A-Za-z0-9_.-]+==[A-Za-z0-9_.!+-]+$' || true)"
if [ -n "$unexact" ]; then
  echo "$manifest does not pin every requirement to an exact version:" >&2;
  printf '%s\n' "$unexact" | sed 's/^/  /' >&2;
  echo "a range lets uv resolve a release at install time, so the tree stops being the pair it was reviewed as:" >&2;
  echo "record one version per requirement, and regenerate the lock with the 'uv pip compile' at the top of $manifest" >&2;
  bad=1;
fi
pins="$pinned_lines"
test -n "$pins" || { echo "$manifest pins no package, so this dependency set is undeclared" >&2; exit 1; }
# One pass over the lock answers every lock question -- which pins are
# missing, whether the root comment is recorded, which entries carry no valid
# hash, and which entries no pin reaches -- rather than one awk per question
# re-reading the file: the Harbor lock is 2,339 lines, so a pass per question
# (and a fork per pass) read it four times to learn what one read holds. Each
# answer is one tagged stream, so the order below prints the same refusals in
# the same order the separate passes did, and a pin's absence is still only
# known at the end, which the one pass keeps.
lock_scan="$(printf '%s\n' "$lock_norm" | awk -v pins="$pins" -v manifest="$manifest" '
    function norm(s) { s = tolower(s); sub(/\[.*/, "", s); gsub(/[-._]+/, "-", s); return s }
    function finish() { if (name != "" && (hashes == 0 || malformed)) print "unverified=" name }
    BEGIN {
      npins = split(pins, pinlist, "\n")
      for (i = 1; i <= npins; i++) {
        split(pinlist[i], wanted, "==")
        wantname[i] = norm(wanted[1]); wantver[i] = wanted[2]; pinof[i] = pinlist[i]
      }
      # Roots are the pin names themselves, derived here from the pins this
      # pass already holds rather than in a forked awk over them: the root
      # set below reads wantname, and nothing else read the separate list.
      nr = npins
      for (i = 1; i <= nr; i++) { rootset[wantname[i]] = 1; r[i] = wantname[i] }
      # Index the pins by normalized name, so finding the pin a lock entry
      # answers is one hash lookup per entry rather than a scan of every pin
      # for it (entries * pins string compares, which was seconds on a lock
      # with thousands of either). A manifest naming one package twice at
      # different versions keeps every such pin: the scan below is over the
      # short list the name actually carries.
      for (i = 1; i <= npins; i++) pinidx[wantname[i]] = pinidx[wantname[i]] " " i
    }
    /^[A-Za-z0-9_.-]+(\[[^]]+\])?==[A-Za-z0-9_.!+-]/ {
      finish()
      name = $1; sub(/==.*/, "", name); hashes = 0; malformed = 0
      # A second entry under the name-plus-extras spelling the lock
      # already carries is a line no generated lock holds: uv writes one entry per
      # package, and a duplicate -- the same version twice, or a second
      # version beside it -- either installs twice under one name or makes
      # the install unsatisfiable, while every other question here still
      # answered it: the pin was found, its hash was valid, and
      # reachability read the shared name as seen. Refused as unread
      # rather than absorbed into either list, whose messages name a
      # package the duplicate may not spell. Keyed on the normalized name
      # the rest of this pass reads entry names by, not on the raw
      # spelling: `ruff` and `ruff[extra]` are one package to norm(), so
      # keying the raw spellings read them as two entries no duplicate
      # was ever charged to each other for, and both passed every other
      # question under the shared name -- a second same-name entry
      # beside the first, under an extras spelling, passed this gate
      # while the identical unbracketed duplicate above refused.
      if (norm(name) in entry_seen) print "unread=" $1
      entry_seen[norm(name)] = 1
      cur = norm(name); names[cur] = 1; seq[++nseq] = cur; multi = 0
      if (split($1, actual, "==") == 2) {
        an = norm(actual[1])
        nc = split(pinidx[an], cand, " ")
        # Versions compare as strings, not numbers: awk reads a split
        # field that spells a number as a numeric string, so `1.1` and
        # `1.10` compare equal as doubles though they are different
        # releases, and a lock left at 1.10 passed a manifest edited to
        # 1.1. Concatenating "" makes each side a plain string.
        for (ci = 1; ci <= nc; ci++) if (cand[ci] != "" && !found[cand[ci]] && (actual[2] "") == (wantver[cand[ci]] "")) found[cand[ci]] = 1
      }
      next
    }
    # A `--hash=` on a comment line counts for nothing: uv reads the line
    # as a comment, so a hash spelled only there verified no artifact, and
    # counting it passed an entry carrying no hash at all.
    /--hash=/ && $0 !~ /^[[:space:]]*#/ {
      for (i = 1; i <= NF; i++) if ($i ~ /^--hash=/) {
        digest = $i; sub(/^--hash=sha256:/, "", digest);
        if ($i !~ /^--hash=sha256:/ || length(digest) != 64 || digest ~ /[^0-9a-fA-F]/) malformed = 1;
        else hashes++;
      }
    }
    /^[[:space:]]*#/ {
      line = $0; sub(/^[[:space:]]*#[[:space:]]*/, "", line); sub(/^via[[:space:]]+/, "", line);
      if (line == "-r " manifest) root_found = 1;
      if ($0 ~ /^[[:space:]]*# via[[:space:]]*$/) { multi = 1; next }
      if ($0 ~ /^[[:space:]]*# via[[:space:]]+/) { multi = 0; for (i = 2; i <= NF; i++) if ($i != "-r") parents[cur] = parents[cur] " " norm($i); next }
      if ($0 ~ /^[[:space:]]*#   [^ ]/) { if (multi) for (i = 1; i <= NF; i++) parents[cur] = parents[cur] " " norm($i); next }
    }
    /^[ \t]+[^ \t#]/ && $0 !~ /^[ \t]+--hash=/ {
      # An indented line that is neither a comment nor a `--hash=` field is
      # read by uv as a requirement of its own and by this gate as nothing:
      # the unread rule below only fires at column one, so a stray token
      # indented under an entry passed every question while uv installs it.
      # The exemption is a `--hash=` field first on the line, not the token
      # anywhere: a stray requirement carrying a hash token later on the
      # line was exempted whole and passed, while uv reads it as a
      # requirement of its own and installs it.
      print "unread=" $1
    }
    /^[^ \t#]/ {
      # A line the entry pattern above did not take is one this gate cannot
      # read as an entry at all -- an extras spelling outside the bracket
      # the pattern carries, a name one character wide, a stray word -- and
      # until here it passed every question by being none of them: no pin
      # answered it, no hash was charged to it, and no orphan reachability
      # named it, while uv installs the line regardless. Said as its own
      # refusal rather than absorbed into either list, whose messages name
      # a package this line may not spell.
      print "unread=" $1
    }
    END {
      finish()
      for (i = 1; i <= npins; i++) if (!found[i]) print "missing=" pinof[i]
      if (!root_found) print "noroot="
      for (i = 1; i <= nr; i++) { rn = norm(r[i]); if (rn in names) { seen[rn] = 1; queue[++m] = rn } }
      for (i = 1; i <= nseq; i++) { c = seq[i]; k = split(parents[c], p, " "); for (j = 1; j <= k; j++) if (p[j] != "" && (p[j] in names)) rev[p[j]] = rev[p[j]] " " c }
      for (idx = 1; idx <= m; idx++) { c = queue[idx]; k = split(rev[c], ch, " "); for (j = 1; j <= k; j++) if (ch[j] != "" && !(ch[j] in seen)) { seen[ch[j]] = 1; queue[++m] = ch[j] } }
      for (i = 1; i <= nseq; i++) if (!(seq[i] in seen)) print "orphan=" seq[i]
    }
  ' -)"
# (the scan above reads the snapshot on stdin, so a lock line spelling any
# heredoc marker cannot truncate what the awk sees)
# A pair rewritten while the scan above ran is a pair these verdicts do not
# describe: refuse it as undeclared rather than pass or fail a snapshot the
# tree no longer holds, which is the torn read the snapshots above exist to
# close, from the other side. The re-read is a comparison, not a second
# answer: nothing below reads either path again.
manifest_now="$(cat "$manifest")"
lock_now="$(cat "$lock")"
if [ "$manifest_now" != "$manifest_text" ] || [ "$lock_now" != "$lock_text" ]; then
  echo "$manifest or $lock changed while this check ran, so no single pair was checked; run it again" >&2;
  exit 1;
fi
# The four lists below are empty exactly when the scan is, which is the
# passing case: reading it four times to learn that forked four passes over
# an empty stream on every clean run. Only a scan holding a verdict is
# sorted, and then four reads of it are the least of the run.
missing_pins=""
unread_lines=""
unverified=""
orphans=""
if [ -n "$lock_scan" ]; then
  missing_pins="$(printf '%s\n' "$lock_scan" | sed -n 's/^missing=//p')"
  unread_lines="$(printf '%s\n' "$lock_scan" | sed -n 's/^unread=//p')"
  unverified="$(printf '%s\n' "$lock_scan" | sed -n 's/^unverified=//p')"
  orphans="$(printf '%s\n' "$lock_scan" | sed -n 's/^orphan=//p')"
fi
if [ -n "$missing_pins" ]; then
  printf '%s\n' "$missing_pins" | while read -r pin; do
    echo "$manifest pins $pin, which $lock does not: the lock is older than the pin, so a run installs a release the manifest no longer names" >&2;
    echo "regenerate it with the 'uv pip compile' at the top of $manifest" >&2;
  done
  bad=1;
fi
nl='
'
case "$lock_scan" in
  *"$nl"noroot=*|noroot=*)
    echo "$lock records no root from $manifest, so it was not generated from it" >&2;
    bad=1;
    ;;
esac
if [ -n "$unread_lines" ]; then
  echo "$lock has lines this check cannot read as a pinned entry, so no hash or reachability verdict covers them:" >&2;
  echo "$unread_lines" >&2;
  bad=1;
fi
if [ -n "$unverified" ]; then
  echo "$lock has entries with missing or malformed --hash=sha256 digests:" >&2;
  echo "$unverified" >&2;
  bad=1;
fi
if [ -n "$orphans" ]; then
  echo "$lock carries packages no pin in $manifest needs, which uv installs into the venv anyway:" >&2;
  echo "$orphans" >&2;
  bad=1;
fi
test "$bad" -eq 0
