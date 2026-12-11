#!/bin/sh
# That lint-shell-stale.sh refuses each stale directive it exists to catch, and
# accepts each live one, asked over synthetic files rather than over the tree.
#
# The script under test is a set of refusals, and the way a refusal rots is a
# later edit that keeps the passing path and drops one of the failing ones: the
# gate stays green on a tree it should refuse, and nothing in the run says so.
# lint-versions has the same shape and the same self-test for it, and the
# reason it needed one is on record there: a check that stopped running reads
# exactly like a check that passes.
#
# The tree itself is not perturbed. Every file here is written into a temporary
# directory that the trap removes, because the question is what the script says
# about a directive, not what a directive does to this checkout: perturbing a
# real script to make the gate go red would mean editing a file the gate reads
# and restoring it afterwards, and an interrupted run would leave the tree
# holding the perturbation. Two files are written instead of one, because the
# answer the script gives is about the whole set it is handed: a directive that
# silences something in one file is live even when the file it sits in no longer
# trips it, and a case that only ever wrote one file could not tell those two
# apart.
#
# SHELLCHECK_OPTS arrives the way lint-shell-stale.sh gets it, from the Makefile,
# so the options asked here are the ones the gate asks with.
set -eu

: "${SHELLCHECK_OPTS:?SHELLCHECK_OPTS is required}"

here="$(dirname "$0")"
stale="$here/lint-shell-stale.sh"
test -f "$stale" || { echo "no $stale, so there is nothing to perturb" >&2; exit 1; }

work="$(mktemp -d)"
cleanup() {
  rm -rf "$work"
}
# One trap per signal, not one trap for all three: a trap on INT or TERM that
# only cleans up and returns lets the signal handler finish and the script
# resume at the next command, so a killed self-test keeps running its (now
# deleted fixtures') cases and can even exit 0 after cleanup has run once.
# `cleanup` on EXIT still runs when the signal trap exits.
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# A script that trips one check the gate can see, so the file below has
# something for a directive to silence. SC2086 fires on an unquoted expansion,
# and the gate enables the checks that report it in default severity.
# because: the expansion is the finding this fixture has to carry, so it stays
# literal here: written in double quotes it would expand to this script's own
# empty positional parameters and the file would trip nothing
# shellcheck disable=SC2016
# The SC2086 directive is the live one: it silences the unquoted
# expansion below, a finding shellcheck still raises over the stripped
# copy. Without a directive this file proved only that the gate accepts
# a tree carrying none, so a gate refusing every directive passed.
printf '%s\n' '#!/bin/sh' 'set -eu' 'words=$*' '# because: planted live directive' '# shellcheck disable=SC2086' 'printf "%s\n" $words' > "$work/live.sh"

# The script under test as the Makefile runs it. The answer is left in a
# variable rather than returned, so no case calls it in a condition: `set -e` is
# suspended for the duration of a function called in an `if`, which would mean a
# case that thought it was checking a failure was running with the exit-on-error
# off.
refused=
run_stale() {
  # because: the script under test reads its file list as arguments, so the
  # split is the point
  if SHELLCHECK_OPTS="$SHELLCHECK_OPTS" sh "$stale" "$@" >/dev/null 2>&1; then
    refused=no
  else
    refused=yes
  fi
}

bad=0

# The starting state: a script whose directive does silence a finding is
# accepted. A check that refused every tree including the correct one is not a
# check.
run_stale "$work/live.sh"
if [ "$refused" = yes ]; then
  echo "lint-shell-stale refused a tree whose directive silences a live finding, so nothing below says anything" >&2
  exit 1
fi
echo "a directive over a finding the tree still raises: accepted, as it should"

# One case: the gate must refuse with the directive as described.
expect() {
  label="$1"
  file="$2"
  shift 2
  "$@"
  # The plant itself is checked before the gate is: a case file the plant
  # failed to write reaches the gate as a missing input, the gate refuses
  # it for that reason alone, and the case reads "refused, as it should"
  # over a directive nobody planted. A refusal over nothing is the false
  # green this self-test exists to close, so the planted directive has to
  # be on disk, naming the code the case is about, before the gate runs.
  # Naming is checked, not only existence: a plant that wrote the wrong
  # code (or a code the gate refuses for another reason) leaves a file
  # the gate refuses too, and existence alone would read that as the
  # case passing over a directive nobody planted.
  if [ ! -f "$work/case.sh" ] || ! grep -q 'shellcheck disable=' "$work/case.sh"; then
    echo "$label: the planted case file was never written, so the refusal below would say nothing" >&2
    exit 1
  fi
  case "$(cat "$work/case.sh")" in
  *"disable=SC2154"* | *"disable=SC2086,SC2154"*) ;;
  *)
    echo "$label: the planted case file names no planted code, so the refusal below would say nothing" >&2
    exit 1
    ;;
  esac
  run_stale "$work/live.sh" "$work/case.sh"
  if [ "$refused" = yes ]; then
    echo "$label: refused, as it should"
  else
    echo "$label: lint-shell-stale accepted a tree it should have refused" >&2
    echo "  $file carries the edit, and the gate did not notice it" >&2
    bad=1
  fi
  rm -f "$work/case.sh"
}

# A code the tree raises nowhere, which is what a directive naming it is
# silencing nothing over. SC2154 reads an unassigned variable as a typo of one
# the script never meant, and no script written here trips it.
plant_stale() {
  printf '%s\n' '#!/bin/sh' 'set -eu' '# because: planted' '# shellcheck disable=SC2154' 'printf "%s\n" hi' > "$work/case.sh"
}
expect "a directive naming a check the tree never raises" "$work/case.sh" plant_stale

# The same directive as a second entry on a line with a live one. The gate
# refuses the file for the dead name without dropping the live one, which is
# what makes reporting one name rather than the whole directive the useful
# behaviour: a contributor who added a real suppression to a file carrying an
# old one still learns about the old one.
plant_mixed() {
  printf '%s\n' '#!/bin/sh' 'set -eu' '# because: planted' '# shellcheck disable=SC2086,SC2154' 'printf "%s\n" hi' > "$work/case.sh"
}
expect "a live and a dead name on one directive" "$work/case.sh" plant_mixed

# The same stale file first and the live file second. The gate runs over
# every file it is handed, so a refusal decided by the last file alone
# would accept this ordering while still refusing the cases above, and
# would miss a stale directive in every file but the last of a real
# tree. Planting in both orders is what makes "over every file" a
# checked claim rather than the argument order the cases happen to use.
expect_stale_first() {
  rm -f "$work/case.sh"
  plant_stale
  # Naming, not only presence, as in expect above: a plant that wrote a
  # live code or no directive at all leaves a file the gate refuses for
  # another reason (or accepts for the live one), and presence alone
  # would read that refusal as this case passing.
  if [ ! -s "$work/case.sh" ] || ! grep -q 'disable=SC2154' "$work/case.sh"; then
    echo "a stale directive planted first: the planted case file was never written, so the refusal below would say nothing" >&2
    exit 1
  fi
  run_stale "$work/case.sh" "$work/live.sh"
  if [ "$refused" = yes ]; then
    echo "a stale directive planted first: refused, as it should"
  else
    echo "a stale directive planted first: lint-shell-stale accepted a tree it should have refused" >&2
    echo "  $work/case.sh carries the edit, and the gate did not notice it" >&2
    bad=1
  fi
}
expect_stale_first
# A checker that errors over the stripped copies (an enable name this
# checker does not have, exit past 1) never asked which checks fire, so
# the raised set is empty rather than judged. Without that refusal the
# cases above still pass -- the live file carries no directive to judge --
# while a directive the tree does raise elsewhere could be flagged stale
# over a tree never checked, or a clean tree accepted over one never read.
# Planted by asking run_stale with a bogus enable appended, so the refusal
# named is the checker's own failure, not a stale directive's.
if SHELLCHECK_OPTS="$SHELLCHECK_OPTS --enable=no-such-check-planted-here" sh "$stale" "$work/live.sh" >/dev/null 2>"$work/bad-opts.err"; then
  echo "a checker that errors over the stripped copies: lint-shell-stale accepted a tree whose raised set was never asked" >&2
  bad=1
elif ! grep -q 'which checks fire was never asked' "$work/bad-opts.err"; then
  echo "a checker that errors over the stripped copies: lint-shell-stale refused, but not for the checker failing" >&2
  cat "$work/bad-opts.err" >&2
  bad=1
else
  echo "a checker that errors over the stripped copies: refused, as it should"
fi

# No `.sh` copy was made of the inputs (a body handed over under another
# name), so the checker would judge an empty tree and flag every live
# directive over it. Planted with a non-`.sh` input, which the script
# copies yet never finds: deleting the empty-copies refusal makes the
# checker error over no files instead, and the message is what tells
# the two refusals apart.
printf '%s\n' '#!/bin/sh' 'set -eu' 'printf "%s\n" hi' > "$work/case.txt"
if SHELLCHECK_OPTS="$SHELLCHECK_OPTS" sh "$stale" "$work/case.txt" >/dev/null 2>"$work/no-copy.err"; then
  echo "no '.sh' copy of the inputs: lint-shell-stale accepted a tree it never copied" >&2
  bad=1
elif ! grep -q "no '.sh' copy was made" "$work/no-copy.err"; then
  echo "no '.sh' copy of the inputs: lint-shell-stale refused, but not for copying nothing" >&2
  cat "$work/no-copy.err" >&2
  bad=1
else
  echo "no '.sh' copy of the inputs: refused, as it should"
fi
rm -f "$work/case.txt"
test "$bad" -eq 0
echo "lint-shell-stale refuses every stale directive it is asked to refuse, and accepts the live ones"