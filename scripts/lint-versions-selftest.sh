#!/bin/sh
# That lint-versions.sh refuses the drift it exists to catch, asked by moving
# each input in turn and requiring the gate to go red.
#
# lint-versions.sh is a set of refusals, and the way a refusal rots is a later
# edit that keeps the passing path and drops one of the failing ones: the gate
# stays green on a tree it should refuse, and nothing in the run says so. That
# happened once already. The interpreter floor was compared against the Harbor
# manifest alone, so ruff.toml's target-version was checked against a lock the
# linters never come from and a floor raised in lint-requirements.in went
# unobserved, and lint-versions was green on it. Nothing failed, because a check
# that never runs cannot fail. The same shape has one more record now: the
# interpreter setup-linters builds the venv the gate runs in, which a local run
# never sees and which every one of the other three would have to be bumped
# with.
#
# So this asks the question the other targets cannot: for each input the script
# reads, does moving it make the gate red? Every file is copied before it is
# touched and restored from that copy afterwards, so a run leaves the tree as it
# found it even when a case fails partway, and the trap restores again if the
# target is interrupted. Nothing is written to the tree: every temporary lives
# under a directory the script removes on the way out.
#
# RUFF_VERSION and YAMLLINT_VERSION arrive the way lint-versions gets them, from
# the Makefile, and the Harbor manifest arrives as an argument for the same
# reason: one spelling of each, in the one file that has it.
set -eu

# Serialize against a concurrent run on this tree: every case below rewrites
# shared files in place and restores them, so two runs interleaved restore
# each other's backups and can leave a moved pin behind (or pass on a tree
# the other run moved). The perturbations below happen in a private copy
# ($sandbox), never on the shared files, and the lock stays held across every
# invocation of the script under test, so a nested run and a concurrent
# self-test -- which also perturbs only its copy, under the same lock --
# cannot interleave a write with a read of the shared tree. The lock is
# anchored at the tree root (this script's parent directory), not at the
# caller's cwd: the cases below name files relative to the root, so a run
# launched from elsewhere must lock -- and perturb -- the tree it was pointed
# at, never a same-named file in the caller's directory. It exits only when
# this run finishes; a missing flock fails closed, never silently unlocked.
# The lock lives in the system temp dir rather than beside the tree: a lock
# file in the tree is untracked state `git ls-files --cached --others
# --exclude-standard` hands other gates this run perturbs beside, and a
# cut-short run leaves it behind. It is never unlinked while runs may hold
# it: removing it would let a later run lock a fresh inode underneath a
# holder.
# because: CDPATH= is a per-command environment prefix, not an assignment
# shellcheck disable=SC1007
repo="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)"
# Keyed on a hash of the canonical tree path, not its basename: the same
# tree reached through a symlinked spelling (or from two checkouts sharing
# a basename) must contend for one lock -- a basename key split the first
# case into two locks that never contended, so two runs on one tree
# interleaved. Opened append-only, never truncating: `9>` on a predictable
# name in a shared $TMPDIR follows a pre-planted symlink and empties its
# target before flock is even asked. A symlink already at the lock path is
# refused outright. The wait is bounded: a wedged holder (stopped, or hung
# in the gate) must fail closed with this message, not hang every later
# run forever behind it.
lock_key="$(printf '%s' "$repo" | cksum)"
lock_key=${lock_key%% *}
lock_file="${TMPDIR:-/tmp}/microagent-lint-versions-selftest.$lock_key.lock"
if [ -L "$lock_file" ]; then
    echo "lint-versions-selftest.sh: $lock_file is a symlink, refusing to lock through it" >&2
    exit 1
fi
exec 9>>"$lock_file"
if ! flock -w "${MICROAGENT_LOCK_TIMEOUT:-120}" 9; then
    echo "lint-versions-selftest.sh: could not lock $lock_file within ${MICROAGENT_LOCK_TIMEOUT:-120}s" >&2
    exit 1
fi

: "${1:?usage: lint-versions-selftest.sh <path to the Harbor requirements.txt>}"
: "${RUFF_VERSION:?RUFF_VERSION is required}"
: "${YAMLLINT_VERSION:?YAMLLINT_VERSION is required}"
: "${SHELLCHECK_VERSION:?SHELLCHECK_VERSION is required}"
: "${ZIG_VERSION:?ZIG_VERSION is required}"

manifest="$1"
# Every file a case below edits, named here once and iterated by the backup, the
# restore and the guard. Each is named by the Makefile and read by
# lint-versions.sh, and the list is spelled out rather than derived, because a
# file derived from the script under test is a list that changes with the bug.
# An earlier version of this held three of them and let the fourth, the lock a
# pin is read back out of, be edited and never restored: the run left the pin
# behind, and the next run failed on a tree it had broken itself.
linter_manifest="lint-requirements.in"
linter_lock="lint-requirements.txt"
ruff_config="ruff.toml"
# The interpreter floor CI builds the lint venv for, a fourth file
# lint-versions.sh reads and this list did not name. It is backed up and
# restored like the rest, because a case that edits it and leaves it behind is
# the defect the list above records having had once already.
linter_action=".github/actions/setup-linters/action.yml"
# The interpreter the benchmark's own venv is built for, a fifth file
# lint-versions.sh reads: the `uv venv --python` in the README beside the
# manifest. CI never sees it, so nothing but the self-test would notice a case
# that stopped being refused.
harbor_readme="${manifest%/*}/README.md"
# The Zig version the README and CONTRIBUTING tell a contributor to install,
# two more files lint-versions.sh reads. The root README.md shares its basename
# with the Harbor one above, so the backup copies below cannot key on basename
# alone: they carry the file's position in $files, which is unique whatever
# two paths are later added.
project_readme="README.md"
project_contributing="CONTRIBUTING.md"
# The mise/asdf spelling of both pins, a ninth file lint-versions.sh reads:
# nothing perturbed it, so a check that stopped reading it stayed green on a
# drifted toolchain a contributor would have installed from it.
tool_versions=".tool-versions"
files="$linter_manifest $linter_lock $ruff_config $manifest $linter_action $harbor_readme $project_readme $project_contributing $tool_versions"
for file in $files; do
  test -f "$file" || { echo "no $file, so there is nothing to perturb" >&2; exit 1; }
done

work="$(mktemp -d)"
# The private copy every perturbation lands in, with the same relative
# layout the real files have, so the script under test reads the sandbox
# exactly as it reads the tree -- it takes its inputs by bare name and by
# the manifest path it is handed, both resolved under the sandbox (see
# lint_versions below). Nothing a case perturbs is ever written to the
# shared file, so a gate, linter or editor reading the tree alongside this
# run (`make -j lint`) never sees a staged refusal as the tree, and an
# interrupted run has nothing to put back: the copy is removed with $work.
# The backups the cases restore from are made from these sandbox copies
# before any case runs and are never perturbed themselves, so the same
# bytes serve as the restore source the shared files once did.
# Every path a case edits is repointed at its sandbox copy first, manifest
# and its README included, so an edit naming the old spelling cannot reach
# the shared file by mistake.
sandbox="$work/sandbox"
mkdir -p "$sandbox"
# Parameter expansion, not a `dirname` spawn per file: the directory of a
# bare name is `.`, which `mkdir -p` on the sandbox itself below already
# covers, so only a name carrying a slash pays for its directory.
for file in $files; do
  case "$file" in
    */*) mkdir -p "$sandbox/${file%/*}" ;;
  esac
  cp "$file" "$sandbox/$file"
done
linter_manifest="$sandbox/$linter_manifest"
linter_lock="$sandbox/$linter_lock"
ruff_config="$sandbox/$ruff_config"
manifest="$sandbox/$manifest"
linter_action="$sandbox/$linter_action"
harbor_readme="$sandbox/$harbor_readme"
project_readme="$sandbox/$project_readme"
project_contributing="$sandbox/$project_contributing"
tool_versions="$sandbox/$tool_versions"
files="$linter_manifest $linter_lock $ruff_config $manifest $linter_action $harbor_readme $project_readme $project_contributing $tool_versions"
# The backup copy of one file in $files, named by its position there rather
# than its basename: two files in the list share a basename now, and a copy
# keyed on that alone would restore one file's bytes over the other. The
# basename is a parameter expansion, not a `basename` spawn: this is asked
# once per restore and once per backup, so the spawn was paid dozens of
# times a run to spell what the expansion spells in-process.
backup_of() {
  index=0
  for candidate in $files; do
    index=$((index + 1))
    if [ "$candidate" = "$1" ]; then
      printf '%s/%s-%s\n' "$work" "$index" "${1##*/}"
      return 0
    fi
  done
  return 1
}
# Put a file back where its copy in $work holds it. Split from the cleanup
# below because the cases between them still need $work: a case restores
# its own file so the next one starts from what was found. Each restore is
# staged beside its target and renamed over it, so a reader (a concurrent
# lint-versions run) never sees a half-copied pin, and a kill mid-restore
# leaves either the old bytes or the restored ones whole. Restoring only
# the file a case perturbed is not a shortcut around that guarantee:
# `expect` perturbs exactly that one file, so the other eight are already
# byte-identical to their backups and re-copying them 14 times over was
# eight ninths of the restore syscalls for no state change. A file with
# no backup (cleanup already ran, or the interrupt landed before the
# backup loop finished) is skipped rather than copied from a missing
# source over the live file.
restore_one() {
  backup="$(backup_of "$1")"
  test -f "$backup" || return 0
  staged="$1.restore.$$"
  cp "$backup" "$staged" && mv -f "$staged" "$1"
}
restore() {
  restore_one "$1"
}
# The exit path, on an interrupt as well as a normal finish, so no
# temporary is left behind. Nothing a case perturbed needs putting back:
# every perturbation lands in the sandbox under $work, so discarding
# $work is the whole of the cleanup and the tree was never written to.
# Idempotent, and the signal traps exit: a plain `trap cleanup INT TERM`
# resumes after the trap, so cleanup would run again on EXIT over a $work
# it had already removed -- and one signal handler that does not exit lets
# the script keep perturbing a tree the operator just interrupted.
cleanup() {
  rm -rf "$work"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
for file in $files; do
  backup="$(backup_of "$file")"
  cp "$file" "$backup"
done

# lint-versions.sh as the Makefile runs it, spelled once here because every case
# below asks the same question of it. It runs with its cwd at the sandbox,
# which now holds every file it reads, so the bare names it opens
# (lint-requirements.in and the rest) and the manifest it is handed resolve
# there and nowhere else; the script itself is named from the tree. The
# answer is left in a variable rather than returned, so no case has to call it in a condition: `set -e` is suspended
# for the duration of a function called in an `if`, which would mean a case that
# thought it was checking a failure was running with the exit-on-error off.
# lint-versions.sh is run with its output discarded because the reason it refused
# is what each case prints when it does not.
refused=
lint_versions() {
  if ZIG_VERSION="$ZIG_VERSION" SHELLCHECK_VERSION="$SHELLCHECK_VERSION" RUFF_VERSION="$RUFF_VERSION" YAMLLINT_VERSION="$YAMLLINT_VERSION" \
    sh -c 'cd "$1" && shift && exec sh "$@"' sh "$sandbox" "$repo/scripts/lint-versions.sh" "$manifest" >/dev/null 2>&1; then
    refused=no
  else
    refused=yes
  fi
}

bad=0
# Counted refusals, so the success line below names every case it ran: a run
# that silently reached fewer of them (a dropped expect call) would otherwise
# print the same verdict as the full run, and the count is the only evidence
# the cases named in that line ran at all.
expect_ran=0
# The three foreign-tool cases are counted beside expect_ran for the same
# reason: they prove the gate refuses an installed shellcheck, ruff or
# yamllint that is not the pin, and a dropped call to one of them would
# otherwise leave bad=0 and expect_ran=14 behind a verdict line claiming
# all three ran. Each increments this where it starts; a refusal it fails
# to get sets bad=1 and the run already fails.
foreign_ran=0
# The pin the lock currently carries, read before anything is perturbed, for the
# reason the case that uses it says. An empty read is refused rather than matched
# against nothing: a sed matching no line edits nothing, lint-versions passes on
# the unchanged tree, and the case would report a refusal it did not cause.
ruff_pin_seen="$(sed -n 's/^ruff==\([^ ]*\).*/\1/p' "$linter_lock")"
test -n "$ruff_pin_seen" || { echo "no ruff pin in $linter_lock, so there is nothing to perturb" >&2; exit 1; }
yamllint_pin_seen="$(sed -n 's/^yamllint==\([^ ]*\).*/\1/p' "$linter_lock")"
test -n "$yamllint_pin_seen" || { echo "no yamllint pin in $linter_lock, so there is nothing to perturb" >&2; exit 1; }

# The starting state, asked before anything is perturbed: a check that refuses
# every tree including the correct one is not a check.
lint_versions
if [ "$refused" = yes ]; then
  echo "lint-versions refused the tree as it stands, so nothing below says anything" >&2
  exit 1
fi
echo "the tree as it stands: accepted, as it should"

# One case: the gate must go red with $file edited as the rest is.
expect() {
  label="$1"
  file="$2"
  expect_ran=$((expect_ran + 1))
  shift 2
  "$@" || { echo "$label: the perturbation itself failed, so the tree was never moved and a refusal here would prove nothing" >&2; bad=1; restore "$file"; return; }
  # A perturbation that edited nothing proves nothing either: a sed matching
  # no line (a floor since bumped past the literal this case spells) leaves
  # the tree as it stood, lint-versions accepts it, and the case below would
  # report the gate passing a tree it should refuse when in fact nothing was
  # asked. The file has to differ from its backup before the verdict is read.
  # Asked outside the `if` so `set -e` is not suspended for the function call
  # inside the command substitution, which is what left backup_of's failure
  # unreadable as anything but a comparison that matched.
  backup_path="$(backup_of "$file")"
  if cmp -s "$backup_path" "$file"; then
    echo "$label: $file was not changed by its perturbation, so nothing was asked of the gate" >&2
    bad=1
    restore "$file"
    return
  fi
  lint_versions
  if [ "$refused" = yes ]; then
    echo "$label: refused, as it should"
  else
    echo "$label: lint-versions passed on a tree it should have refused" >&2
    echo "  $file carries the edit, and the gate did not notice it" >&2
    bad=1
  fi
  restore "$file"
}

# Edit a file in place, POSIX sh and POSIX sed on either platform. `sed -i`
# is a GNU extension: BSD sed reads the backup suffix as its first operand, so
# on macOS `sed -i 's/x/y/' file` rewrites the file named `s/x/y/` and reports
# "can't open s/x/y/", leaving `file` untouched and the case below reading a
# tree the perturbation never reached. The rewrite goes through a file in the
# scratch directory and is renamed over the original. The rename takes the
# mode the redirect gave the new file rather than the one the old one had,
# which is why `restore` puts the backup back rather than this being the last
# write: every case ends with the file as the tree found it. The staged copy
# is beside the target, not in $work: a rename across filesystems is a copy
# followed by a remove, which a concurrent reader can catch half-written,
# and $work is under the system temp dir while the tree may be mounted
# elsewhere. A unique suffix keeps two cases from staging over each other.
edit_in_place() {
  target="$1"
  shift
  edited="$target.lint-versions-edited.$$"
  sed "$@" "$target" > "$edited" || return 1
  mv -f "$edited" "$target"
}

# The interpreter floors. Each manifest is moved on its own, because a floor
# raised in one and not the other is exactly the drift the loop over both was
# written to catch: with only one manifest read, one of these two cases passes
# the gate, and which one is the question this target exists to answer.
drop_linter_floor() { edit_in_place "$linter_manifest" 's/--python-version 3\.12/--python-version 3.11/'; }
drop_harbor_floor() { edit_in_place "$manifest" 's/--python-version 3\.12/--python-version 3.11/'; }
drop_ruff_target() { edit_in_place "$ruff_config" 's/^target-version = "py312"/target-version = "py311"/'; }
# The fourth record of the same floor: the interpreter setup-linters builds the
# venv the gate runs in. Nothing else in the tree names it, so a bump to the
# three above that missed this line left the gate green on a runner running it
# on an interpreter the linter was not checked against.
drop_venv_floor() { edit_in_place "$linter_action" 's/uv venv --python 3\.12/uv venv --python 3.11/'; }
expect "the linter manifest's interpreter floor" "$linter_manifest" drop_linter_floor
expect "the Harbor manifest's interpreter floor" "$manifest" drop_harbor_floor
expect "ruff.toml's target-version" "$ruff_config" drop_ruff_target
expect "the lint venv's interpreter" "$linter_action" drop_venv_floor
# The fifth record of the same floor: the interpreter the benchmark venv is
# built for, which lint-versions gained after the README's `uv venv` line was
# found naming none, so it took whichever interpreter the host had first on
# PATH.
drop_harbor_venv_floor() { edit_in_place "$harbor_readme" 's/uv venv --python 3\.12/uv venv --python 3.11/'; }
expect "the benchmark venv's interpreter" "$harbor_readme" drop_harbor_venv_floor
# The sixth record of the same floor, and the other pin beside it: the
# python and zig lines .tool-versions hands a mise/asdf contributor. Each
# moves on its own, because checking one line and not the other leaves the
# unobserved one free to drift exactly as the two manifests above did.
drop_tool_versions_python() { edit_in_place "$tool_versions" 's/^python 3\.12/python 3.11/'; }
expect "the .tool-versions python" "$tool_versions" drop_tool_versions_python
drop_tool_versions_zig() { edit_in_place "$tool_versions" "s/^zig $ZIG_VERSION/zig 0.0.1/"; }
expect "the .tool-versions zig" "$tool_versions" drop_tool_versions_zig

# The ShellCheck pin CI installs, read out of the same action the venv floor
# above is read out of. The action reads the Makefile pin and builds its URL
# from that value, so there is no literal version to bump: what has to be
# refused instead is the read going away, or the URL taking a literal of its
# own, either of which leaves CI gating with a different shellcheck than
# the Makefile names and nothing else in the tree saying so.
drop_shellcheck_source() { edit_in_place "$linter_action" "s|required-shellcheck-version|required-shellcheck-broken|"; }
expect "the shellcheck Makefile read in setup-linters" "$linter_action" drop_shellcheck_source
# because: the sed program matches the action's literal ${version}, escaped for sed, in single quotes on purpose
# shellcheck disable=SC2016
drop_shellcheck_url() { edit_in_place "$linter_action" 's|shellcheck/releases/download/v\${version}/|shellcheck/releases/download/v0.0.1/|'; }
expect "the shellcheck download URL in setup-linters" "$linter_action" drop_shellcheck_url

# The installed shellcheck itself, against the Makefile pin the script is
# handed. Ruff and yamllint are asked of the installed tool as well as of every
# file that records them; shellcheck was asked only of the action that installs
# it in CI, so a contributor running a different shellcheck locally gated with
# a checker CI never runs and nothing said so. A fake on PATH answering a
# foreign version is what has to be refused here.
drop_shellcheck_version() {
  foreign_ran=$((foreign_ran + 1))
  printf '%s\n' '#!/bin/sh' 'printf "ShellCheck - shell script analysis tool\nversion: 0.0.1\n"' > "$work/shellcheck"
  chmod +x "$work/shellcheck"
  if PATH="$work:$PATH" ZIG_VERSION="$ZIG_VERSION" SHELLCHECK_VERSION="$SHELLCHECK_VERSION" RUFF_VERSION="$RUFF_VERSION" YAMLLINT_VERSION="$YAMLLINT_VERSION" sh -c 'cd "$1" && shift && exec sh "$@"' sh "$sandbox" "$repo/scripts/lint-versions.sh" "$manifest" > "$work/out" 2>&1; then
    echo "installed shellcheck version: accepted, as it should not be" >&2
    bad=1
  else
    grep -q "shellcheck 0.0.1, the gate runs" "$work/out" || { cat "$work/out" >&2; bad=1; }
    echo "the installed shellcheck version: refused, as it should"
  fi
  # Removed whichever way the case went, as the ruff and yamllint fakes
  # below are: a fake left on $work's PATH by a case the gate refused
  # correctly, then dropped by a later failure, would answer every
  # subsequent case's version reads and turn its refusal into this
  # one's, so the verdict would name the wrong drift.
  rm -f "$work/shellcheck"
}
drop_shellcheck_version

# The installed ruff and yamllint themselves, against the Makefile pins the
# script is handed, for the reason the shellcheck case above gives: a
# contributor running a different ruff or yamllint locally gated with a checker
# CI never runs and nothing said so. Fakes on PATH answering foreign versions
# are what have to be refused here.
drop_ruff_version() {
  foreign_ran=$((foreign_ran + 1))
  printf '%s\n' '#!/bin/sh' 'printf "ruff 0.0.1\n"' > "$work/ruff"
  chmod +x "$work/ruff"
  if PATH="$work:$PATH" ZIG_VERSION="$ZIG_VERSION" SHELLCHECK_VERSION="$SHELLCHECK_VERSION" RUFF_VERSION="$RUFF_VERSION" YAMLLINT_VERSION="$YAMLLINT_VERSION" sh -c 'cd "$1" && shift && exec sh "$@"' sh "$sandbox" "$repo/scripts/lint-versions.sh" "$manifest" > "$work/out" 2>&1; then
    echo "installed ruff version: accepted, as it should not be" >&2
    bad=1
  else
    grep -q "ruff 0.0.1, the gate runs" "$work/out" || { cat "$work/out" >&2; bad=1; }
    echo "the installed ruff version: refused, as it should"
  fi
  rm -f "$work/ruff"
}
drop_ruff_version
drop_yamllint_version() {
  foreign_ran=$((foreign_ran + 1))
  printf '%s\n' '#!/bin/sh' 'printf "yamllint 0.0.1\n"' > "$work/yamllint"
  chmod +x "$work/yamllint"
  if PATH="$work:$PATH" ZIG_VERSION="$ZIG_VERSION" SHELLCHECK_VERSION="$SHELLCHECK_VERSION" RUFF_VERSION="$RUFF_VERSION" YAMLLINT_VERSION="$YAMLLINT_VERSION" sh -c 'cd "$1" && shift && exec sh "$@"' sh "$sandbox" "$repo/scripts/lint-versions.sh" "$manifest" > "$work/out" 2>&1; then
    echo "installed yamllint version: accepted, as it should not be" >&2
    bad=1
  else
    grep -q "yamllint 0.0.1, the gate runs" "$work/out" || { cat "$work/out" >&2; bad=1; }
    echo "the installed yamllint version: refused, as it should"
  fi
  rm -f "$work/yamllint"
}
drop_yamllint_version

# The version pins, the other thing the script refuses. RUFF_VERSION names the
# version the gate runs and the four places that have to agree with it are the
# Makefile, lint-requirements.in, lint-requirements.txt and ruff.toml, so the file
# the script reads the compiled pin back out of is what moves here.
drop_ruff_pin() { edit_in_place "$linter_lock" "s/^ruff==$ruff_pin_seen/ruff==0.0.1/"; }
expect "the ruff pin in lint-requirements.txt" "$linter_lock" drop_ruff_pin
# The yamllint pin beside it, moved on its own: perturbing only the ruff pin
# leaves a gate that stopped comparing the yamllint pin (or read the wrong file
# back) green on a yamllint drift, and nothing else in the tree says so.
drop_yamllint_pin() { edit_in_place "$linter_lock" "s/^yamllint==$yamllint_pin_seen/yamllint==0.0.1/"; }
expect "the yamllint pin in lint-requirements.txt" "$linter_lock" drop_yamllint_pin

# The uv setup-linters installs the hashed linters with, the one pin in that
# action an install can move on its own: a `version:` naming a literal, or none
# at all, leaves setup-uv installing whichever release is newest, so the program
# that resolves lint-requirements.txt changes on a push that changed no file and
# the hashes are read by a resolution nobody reviewed. The version is the
# Makefile's, asked for through `required-uv-version`, so a case that stopped
# being refused here is a runner picking its own uv again.
drop_uv_pin() { edit_in_place "$linter_action" 's/^        version: .*steps\.uv\.outputs\.version }}$/        version: latest/'; }
expect "the uv version setup-linters installs" "$linter_action" drop_uv_pin

# The Zig version the README and CONTRIBUTING name, read out of build.zig.zon
# through ZIG_VERSION rather than a literal here, so a bump to
# .minimum_zig_version that missed either file is refused and the case moves
# with the pin it perturbs. The version is read back out of the file before
# anything is perturbed, for the reason the ruff case above gives: an empty
# read edits nothing and the case would report a refusal it did not cause.
readme_zig_lines="$(grep -i 'zig' "$project_readme" || true)"
readme_zig_versions="$(printf '%s\n' "$readme_zig_lines" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || true)"
readme_zig_seen="$(printf '%s\n' "$readme_zig_versions" | grep -x "$ZIG_VERSION" | head -n 1 || true)"
test -n "$readme_zig_seen" || { echo "no Zig $ZIG_VERSION named in $project_readme, so there is nothing to perturb" >&2; exit 1; }
drop_readme_zig() { edit_in_place "$project_readme" "s/Zig $readme_zig_seen/Zig 0.0.1/"; }
expect "the Zig version in README.md" "$project_readme" drop_readme_zig
contributing_zig_lines="$(grep -i 'zig' "$project_contributing" || true)"
contributing_zig_versions="$(printf '%s\n' "$contributing_zig_lines" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || true)"
contributing_zig_seen="$(printf '%s\n' "$contributing_zig_versions" | grep -x "$ZIG_VERSION" | head -n 1 || true)"
test -n "$contributing_zig_seen" || { echo "no Zig $ZIG_VERSION named in $project_contributing, so there is nothing to perturb" >&2; exit 1; }
drop_contributing_zig() { edit_in_place "$project_contributing" "s/Zig $contributing_zig_seen/Zig 0.0.1/"; }
expect "the Zig version in CONTRIBUTING.md" "$project_contributing" drop_contributing_zig

test "$bad" -eq 0
# Refuse a shrinkage: the fourteen expect cases above plus the three foreign-tool cases (shellcheck, ruff, yamllint fed from PATH fakes) are the refusals this verdict claims, so a dropped case must fail the run rather than shorten it silently.
test "$expect_ran" -eq 14 || { echo "lint-versions-selftest: ran $expect_ran expect cases, expected 14, so a case was dropped" >&2; exit 1; }
test "$foreign_ran" -eq 3 || { echo "lint-versions-selftest: ran $foreign_ran foreign-version cases, expected 3, so a case was dropped" >&2; exit 1; }
echo "lint-versions refuses every tree it is asked to refuse ($expect_ran expect cases plus the $foreign_ran shellcheck, ruff and yamllint foreign-version cases), and accepts the one it should"
