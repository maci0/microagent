#!/bin/sh
# The linter versions the gate runs are pinned in the Makefile, and this checks
# that every other record of a pin agrees with them: the installed tools, the
# manifest CI compiles its hashed install from, the version ruff itself reads,
# the interpreter each lock is compiled to resolve for, the interpreter CI
# builds the venv the gate runs in, and the Zig version the README and
# CONTRIBUTING name. A disagreement here is a green run CI
# disagrees with, or a pin that names one version in one file and another in the
# next.
#
# The versions are passed in rather than read from the Makefile, so the Makefile
# stays the one place a version is written down. The Harbor manifest arrives as
# an argument for the same reason scripts/lint-lock.sh takes one: the directory
# is written down in the Makefile, and a second spelling of it in a script is a
# path that goes on disagreeing with the one the rest of the gate passes. The
# linter manifest is read by bare name, as lint-requirements.in and
# lint-requirements.txt already are below, since it lives at the root rather than
# in a directory and the Makefile passes the same bare name to lint-lock.sh.
# A version mismatch is reported by name rather than surfacing later as a
# formatting diff no one can explain, so the message says what to install.
set -eu

: "${1:?usage: lint-versions.sh <path to the Harbor requirements.txt>}"
: "${RUFF_VERSION:?RUFF_VERSION is required}"
: "${YAMLLINT_VERSION:?YAMLLINT_VERSION is required}"
: "${SHELLCHECK_VERSION:?SHELLCHECK_VERSION is required}"
: "${ZIG_VERSION:?ZIG_VERSION is required}"

manifest="$1"
test -f "$manifest" || { echo "no $manifest, so the interpreter the Harbor lock resolves for cannot be checked" >&2; exit 1; }
# The README beside that manifest, derived from the path rather than spelled
# again: the Harbor directory is written down in the Makefile and arrives here
# as this one argument, and a second spelling of the same path in this file is
# the spelling that goes on disagreeing with it.
harbor_readme="$(dirname "$manifest")/README.md"
test -f "$harbor_readme" || { echo "no $harbor_readme, so the interpreter the benchmark venv is built for cannot be checked" >&2; exit 1; }

# The `newline` word below backs `single_line`; it is spelled here, before
# the banner reads that use it to cut a multi-line banner at its first line.
newline='
'
# The version word of each tool's one-line banner, read in shell expansions
# rather than a `printf | awk` fork per tool: the banner is one short line
# and the expansions below are awk's own fields ($2 for ruff, $NF for
# yamllint, the word after `version:` for shellcheck). A banner with no
# such word reads empty, as the awk printed nothing over it.
have_ruff="$(ruff --version)"
case "$have_ruff" in
  *" "*) have_ruff="${have_ruff#* }"; have_ruff="${have_ruff%% *}" ;;
  *) have_ruff="" ;;
esac
have_yamllint="$(yamllint --version)"
case "$have_yamllint" in
  *" "*) have_yamllint="${have_yamllint##* }" ;;
  *) have_yamllint="" ;;
esac
_sc_banner="$(shellcheck --version)"
# The `version:` line's second word, as the awk printed it: walk the banner
# a line at a time rather than pattern-matching across a newline, which a
# case pattern cannot do portably. No such line reads empty.
have_shellcheck=""
_sc_rest="$_sc_banner"
while [ -n "$_sc_rest" ]; do
  case "$_sc_rest" in
    *"$newline"*) _sc_line="${_sc_rest%%"$newline"*}"; _sc_rest="${_sc_rest#*"$newline"}" ;;
    *) _sc_line="$_sc_rest"; _sc_rest="" ;;
  esac
  case "$_sc_line" in
    "version: "*)
      have_shellcheck="${_sc_line#version: }"
      have_shellcheck="${have_shellcheck%% *}"
      break ;;
  esac
done
bad=0
[ "$have_ruff" = "$RUFF_VERSION" ] || {
  echo "ruff $have_ruff, the gate runs $RUFF_VERSION: install it with 'uv tool install ruff@$RUFF_VERSION'" >&2; bad=1; }
[ "$have_yamllint" = "$YAMLLINT_VERSION" ] || {
  echo "yamllint $have_yamllint, the gate runs $YAMLLINT_VERSION: install it with 'uv tool install yamllint==$YAMLLINT_VERSION'" >&2; bad=1; }
[ "$have_shellcheck" = "$SHELLCHECK_VERSION" ] || {
  echo "shellcheck ${have_shellcheck:-no version read}, the gate runs $SHELLCHECK_VERSION: install it as setup-linters does, from the v$SHELLCHECK_VERSION release assets" >&2; bad=1; }
single_line() {
  case "$1" in
    *"$newline"*) printf '' ;;
    *) printf '%s' "$1" ;;
  esac
}
# One scan of the lock for both pins: the two seds above each walked the
# whole file to print one line, so one pass prints both, tagged, and the
# tag split below reads the same values the two scans printed.
pins="$(sed -n 's/^ruff==\([^ ;\\]*\).*/ruff \1/p; s/^yamllint==\([^ ;\\]*\).*/yamllint \1/p' lint-requirements.txt)"
# The tagged lines the one scan printed, split in shell expansions rather
# than a `printf | sed` fork per pin: a second matching line stays on its
# own tagged line, which `single_line` blanks below.
ruff_pin_raw=""
yamllint_pin_raw=""
_pins_rest="$pins"
while [ -n "$_pins_rest" ]; do
  case "$_pins_rest" in
    *"$newline"*) _pins_line="${_pins_rest%%"$newline"*}"; _pins_rest="${_pins_rest#*"$newline"}" ;;
    *) _pins_line="$_pins_rest"; _pins_rest="" ;;
  esac
  case "$_pins_line" in
    "ruff "*) ruff_pin_raw="${ruff_pin_raw:+$ruff_pin_raw$newline}${_pins_line#ruff }" ;;
    "yamllint "*) yamllint_pin_raw="${yamllint_pin_raw:+$yamllint_pin_raw$newline}${_pins_line#yamllint }" ;;
  esac
done
ruff_pin="$(single_line "$ruff_pin_raw")"
yamllint_pin="$(single_line "$yamllint_pin_raw")"
{ [ "$ruff_pin" = "$RUFF_VERSION" ] && [ "$yamllint_pin" = "$YAMLLINT_VERSION" ]; } || {
  echo "lint-requirements.txt pins ruff==$ruff_pin and yamllint==$yamllint_pin, not $RUFF_VERSION and $YAMLLINT_VERSION: CI installs that file, so a bump here has to bump the Makefile too, and the file is recompiled from lint-requirements.in with: uv pip compile --generate-hashes --python-version 3.12 --universal -o lint-requirements.txt lint-requirements.in" >&2; bad=1; }
# The manifest the lock is compiled from is read too. Every other record of a pin
# is checked, and a bump that stops at this file is the one drift left standing:
# the compiled lock still installs the old version, so the gate stays green, and
# the recompile someone runs next month then lands a linter bump nobody reviewed.
# Both files are read by bare name, as the one above is.
for source in lint-requirements.in lint-requirements.txt; do
  test -f "$source" || { echo "no $source, so the linter pins cannot be checked" >&2; exit 1; }
done
source_pins="$(sed -n 's/^ruff==\([^ ;\\]*\).*/ruff \1/p; s/^yamllint==\([^ ;\\]*\).*/yamllint \1/p' lint-requirements.in)"
ruff_source_raw=""
yamllint_source_raw=""
_pins_rest="$source_pins"
while [ -n "$_pins_rest" ]; do
  case "$_pins_rest" in
    *"$newline"*) _pins_line="${_pins_rest%%"$newline"*}"; _pins_rest="${_pins_rest#*"$newline"}" ;;
    *) _pins_line="$_pins_rest"; _pins_rest="" ;;
  esac
  case "$_pins_line" in
    "ruff "*) ruff_source_raw="${ruff_source_raw:+$ruff_source_raw$newline}${_pins_line#ruff }" ;;
    "yamllint "*) yamllint_source_raw="${yamllint_source_raw:+$yamllint_source_raw$newline}${_pins_line#yamllint }" ;;
  esac
done
ruff_source="$(single_line "$ruff_source_raw")"
yamllint_source="$(single_line "$yamllint_source_raw")"
{ [ -n "$ruff_source" ] && [ -n "$yamllint_source" ] && [ "$ruff_source" = "$ruff_pin" ] && [ "$yamllint_source" = "$yamllint_pin" ] && [ "$ruff_source" = "$RUFF_VERSION" ] && [ "$yamllint_source" = "$YAMLLINT_VERSION" ]; } || {
  echo "lint-requirements.in names ruff==$ruff_source and yamllint==$yamllint_source, where lint-requirements.txt names ruff==$ruff_pin and yamllint==$yamllint_pin, and the gate runs $RUFF_VERSION and $YAMLLINT_VERSION: the manifest uv compiles from has to name the versions CI installs, or the next recompile lands a linter bump no run gated" >&2;
  echo "a bump to either has to bump RUFF_VERSION or YAMLLINT_VERSION, lint-requirements.in, and lint-requirements.txt, in the same change" >&2; bad=1; }
# One scan of ruff.toml for both facts it records (the required-version and
# target-version pins): the two seds below each walked the whole file, so one
# pass prints both, tagged, and the tag split reads the same values they
# printed. A second matching line stays on its own tagged line, which
# `single_line` blanks below.
ruff_facts="$(sed -n 's/^required-version = "\(.*\)"/required \1/p; s/^target-version = "\(py[0-9]*\)"/target \1/p' ruff.toml)"
ruff_required_raw=""
ruff_target_raw=""
_pins_rest="$ruff_facts"
while [ -n "$_pins_rest" ]; do
  case "$_pins_rest" in
    *"$newline"*) _pins_line="${_pins_rest%%"$newline"*}"; _pins_rest="${_pins_rest#*"$newline"}" ;;
    *) _pins_line="$_pins_rest"; _pins_rest="" ;;
  esac
  case "$_pins_line" in
    "required "*) ruff_required_raw="${ruff_required_raw:+$ruff_required_raw$newline}${_pins_line#required }" ;;
    "target "*) ruff_target_raw="${ruff_target_raw:+$ruff_target_raw$newline}${_pins_line#target }" ;;
  esac
done
ruff_required="$(single_line "$ruff_required_raw")"
[ "$ruff_required" = "$RUFF_VERSION" ] || {
  echo "ruff.toml requires ruff $ruff_required, not $RUFF_VERSION: a contributor running 'ruff check --config ruff.toml' directly is told nothing by the gate, and 'required-version' is the one pin ruff reads there" >&2;
  echo "a bump to RUFF_VERSION has to bump required-version, and lint-requirements.txt, in the same change" >&2; bad=1; }
# The interpreter each lock resolves for, against the target-version ruff
# checks against. There are two manifests here, and both are checked: ruff
# lints the Python in this tree, and the pin that lints it is ruff in
# lint-requirements.txt, compiled from lint-requirements.in. Reading the floor
# out of the Harbor manifest alone left a bump to the linter manifest's
# --python-version unobserved, so the two locks could resolve for different
# interpreters and the gate stayed green, which is the drift this whole script
# exists to catch. A manifest with no --python-version line is reported rather
# than skipped, so a reworded comment cannot silently turn the check off.
ruff_target="$(single_line "$ruff_target_raw")"
# A lock's --python-version is X.Y[.Z]; ruff's target is pyXY. Dropping every
# dot made 3.1.2 read as py312 (a false accept against a py312 target) and
# 3.12.1 as py3121 (a false refusal of a 3.12 lock). Keep only major.minor:
# uv resolves 3.12.1 to the 3.12 series ruff checks against, and 3.1.2 stays 3.1.
python_py() {
  # `py<major><minor>` from `X.Y[.Z]`, in shell expansions rather than a
  # `printf | sed` fork per call: the value is one short spelling, and the
  # expansions below are the sed's own groups. Anything else keeps the
  # sed's verdict (no match, printed unchanged), so a spelling no lock
  # writes -- `3.12x`, `3.12-foo` -- never reads as the py312 it merely
  # starts with: the leading-digit run alone accepted those, and a floor
  # spelled that way passed against a py312 target nobody declared.
  case "$1" in
    *.*)
      _major="${1%%.*}"
      _rest="${1#*.}"
      # The minor is the leading digit run of what follows the major's dot,
      # and what follows it may only be a patch tail (`3.12.1`): digits and
      # one further dot-separated digit run, nothing past that.
      _minor="${_rest%%[!0-9.]*}"
      case "$_rest" in
        "$_minor") ;;
        *) printf '%s' "$1"; return ;;
      esac
      case "$_minor" in
        *.*.*|*.|.*) printf '%s' "$1"; return ;;
      esac
      case "$_major" in
        *[!0-9]*|'') printf '%s' "$1" ;;
        *)
          if [ -n "$_minor" ]; then
            printf 'py%s%s' "$_major" "${_minor%%.*}"
          else
            printf '%s' "$1"
          fi
          ;;
      esac
      ;;
    *) printf '%s' "$1" ;;
  esac
}
# One record per pin: a second matching line (a commented example beside the
# real command, a duplicated pin) makes an extraction multi-line; every read
# through `single_line` above is blanked then, so the empty checks below
# refuse it by name rather than trusting the first line sed printed.
for source in lint-requirements.in "$manifest"; do
  lock_target_raw="$(sed -n 's/.*uv pip compile.*--python-version[= ]["'"'"']*\([0-9][0-9.]*\).*/\1/p' "$source")"
  lock_target="$(single_line "$lock_target_raw")"
  lock_py="$(python_py "$lock_target")"
  { [ -n "$ruff_target" ] && [ -n "$lock_target" ] && [ "$ruff_target" = "$lock_py" ]; } || {
    echo "ruff.toml checks against $ruff_target and $source resolves its lock for $lock_target: a py target raised here without the floor raised there lints against an interpreter the lock does not resolve for" >&2;
    echo "a bump to either has to bump the other, and the 'uv pip compile' at the top of that manifest with it" >&2; bad=1; }
done
# The interpreter CI builds the venv the gate runs in, which is a fourth record
# of the same floor and the only one a local run cannot see. setup-linters
# creates it with `uv venv --python <version>` and then installs the lock the
# manifests above are compiled for, so a bump to ruff.toml and both manifests
# that missed this line left `lint-versions` green on a runner building a venv
# an interpreter older than the one the linters are checked against: the
# checkout passes and CI runs the gate on something nobody declared. It is read
# by the same `sed` shape as the two manifests, so a reworded line is reported
# rather than skipped.
venv_action=".github/actions/setup-linters/action.yml"
# The action is read once, for every fact below it answers: which
# interpreter its venv is built for, which step the uv install reads its
# version from, whether it asks the Makefile for the uv and ShellCheck
# versions, which step ids it declares, and the ShellCheck release URL's
# version. Each fact was its own sed scan of the same file -- six scans
# of one small file per run -- and the scans share nothing but the path,
# so one awk pass prints them all as `key<TAB>value` lines, one line per
# match as the seds printed them, and the assignments below append under
# the same key with the newline a second match carries, which is what
# single_line blanks. The patterns are the seds' own, spelled in awk:
# the version: line's `}}` and the URL's slashes need no escaping here.
venv_target_raw=
uv_step_raw=
uv_asked=
uv_ids=
sc_asked=
sc_url_raw=
facts=$(awk '
  /uv venv --python[= ]["'"'"']*[0-9][0-9.]*/ {
    line = $0
    sub(/.*uv venv --python[= ]["'"'"']*/, "", line)
    sub(/[^0-9.].*$/, "", line)
    printf "venv\t%s\n", line
  }
  /^[ \t]*version:[ \t]*["'"'"']*.*steps\.[A-Za-z0-9_-]*\.outputs\.version }}["'"'"']*[ \t]*$/ {
    line = $0
    sub(/.*steps\./, "", line)
    sub(/\.outputs\.version.*$/, "", line)
    printf "uvstep\t%s\n", line
  }
  /make --no-print-directory required-uv-version/ { printf "uvasked\trequired-uv-version\n" }
  /^[ \t]*id: [A-Za-z0-9_-]*$/ {
    line = $0
    sub(/^[ \t]*id: /, "", line)
    printf "uvids\t%s\n", line
  }
  /make --no-print-directory required-shellcheck-version/ { printf "scasked\trequired-shellcheck-version\n" }
  /shellcheck\/releases\/download\/v[^\/]*\// {
    line = $0
    sub(/.*shellcheck\/releases\/download\/v/, "", line)
    sub(/\/.*$/, "", line)
    printf "scurl\t%s\n", line
  }
' "$venv_action")
# The awk pass runs on its own assignment line rather than inside the
# heredoc below, so its failure is not masked by the last command of the
# loop it feeds (SC2312): a missing or unreadable action fails here under
# `set -e` instead of reading as an empty fact set the comparisons below
# then refuse for the wrong reason.
# The separator is a literal tab in the source below, named once, so reading
# the facts back forks no `printf` per run as `IFS="$(printf '\t')"` did.
while IFS='	' read -r _fact _value; do
  case "$_fact" in
    venv) venv_target_raw="${venv_target_raw:+$venv_target_raw
}$_value" ;;
    uvstep) uv_step_raw="${uv_step_raw:+$uv_step_raw
}$_value" ;;
    uvasked) uv_asked="${uv_asked:+$uv_asked
}$_value" ;;
    uvids) uv_ids="${uv_ids:+$uv_ids
}$_value" ;;
    scasked) sc_asked="${sc_asked:+$sc_asked
}$_value" ;;
    scurl) sc_url_raw="${sc_url_raw:+$sc_url_raw
}$_value" ;;
  esac
done <<EOF
$facts
EOF
venv_target="$(single_line "$venv_target_raw")"
venv_py="$(python_py "$venv_target")"
{ [ -n "$ruff_target" ] && [ -n "$venv_target" ] && [ "$ruff_target" = "$venv_py" ]; } || {
  echo "ruff.toml checks against $ruff_target and $venv_action builds its venv for $venv_target: the gate runs on an interpreter nobody declared, so a bump to the floor has to bump this venv with it" >&2;
  echo "a bump to any of the three has to bump the other three: ruff.toml, the 'uv pip compile' at the top of each manifest, and the 'uv venv --python' in setup-linters" >&2; bad=1; }
# The interpreter the benchmark's own venv is built for, a fifth record of the
# same floor. setup-linters is the only venv the three above covered, and it is
# the one CI builds; the venv a contributor's score is measured in is created by
# the README's own `uv venv` line and by nothing else, so that line named no
# interpreter at all and this check had no reason to fail on it. `uv venv`
# without `--python` takes whichever interpreter it finds first on PATH, so a
# host whose default is 3.11 builds the Harbor lock -- a lock compiled with
# `--universal --python-version 3.12` -- into an interpreter one release below
# the floor the manifest states, and the adapter's own `from datetime import UTC`
# is a 3.11 name: the run fails at the first summarize, after the containers
# have already been paid for, rather than at the install. Read by the same `sed`
# shape as the venv above, so a reworded line is reported rather than skipped.
harbor_venv_target_raw="$(sed -n 's/.*uv venv --python[= ]["'"'"']*\([0-9][0-9.]*\).*/\1/p' "$harbor_readme")"
harbor_venv_target="$(single_line "$harbor_venv_target_raw")"
harbor_venv_py="$(python_py "$harbor_venv_target")"
{ [ -n "$ruff_target" ] && [ -n "$harbor_venv_target" ] && [ "$ruff_target" = "$harbor_venv_py" ]; } || {
  echo "ruff.toml checks against $ruff_target and $harbor_readme creates its venv for ${harbor_venv_target:-no interpreter at all}: a benchmark is then measured in whatever interpreter uv finds on PATH rather than the one its lock resolves for" >&2;
  echo "a bump to the floor has to bump the 'uv venv --python' there with ruff.toml, the 'uv pip compile' in each manifest, and setup-linters" >&2; bad=1; }
# The mise/asdf spelling of the same two pins, in .tool-versions: a
# contributor who installs through either gets the interpreter that file
# names, so a bump to build.zig.zon or to ruff.toml's target that missed it
# left `mise install` handing out a compiler build.zig refuses for optimized
# builds, or an interpreter below the floor the locks resolve for, with the
# gate green. Nothing read the file back, though its own header says this
# target checks it. Read by the same sed shape, so a reworded or duplicated
# pin is reported rather than skipped.
test -f .tool-versions || { echo "no .tool-versions, so the mise/asdf toolchain pins cannot be checked" >&2; exit 1; }
# One scan of .tool-versions for both pins it records (zig and python): the
# two seds below each walked the whole file, so one pass prints both,
# tagged, and the tag split reads the same values they printed.
tool_facts="$(sed -n 's/^zig[[:space:]]\{1,\}\([^[:space:]#]*\).*/zig \1/p; s/^python[[:space:]]\{1,\}\([^[:space:]#]*\).*/python \1/p' .tool-versions)"
tool_zig_raw=""
tool_py_raw=""
_pins_rest="$tool_facts"
while [ -n "$_pins_rest" ]; do
  case "$_pins_rest" in
    *"$newline"*) _pins_line="${_pins_rest%%"$newline"*}"; _pins_rest="${_pins_rest#*"$newline"}" ;;
    *) _pins_line="$_pins_rest"; _pins_rest="" ;;
  esac
  case "$_pins_line" in
    "zig "*) tool_zig_raw="${tool_zig_raw:+$tool_zig_raw$newline}${_pins_line#zig }" ;;
    "python "*) tool_py_raw="${tool_py_raw:+$tool_py_raw$newline}${_pins_line#python }" ;;
  esac
done
tool_zig="$(single_line "$tool_zig_raw")"
[ "$tool_zig" = "$ZIG_VERSION" ] || {
  echo ".tool-versions installs zig ${tool_zig:-none}, not $ZIG_VERSION, the version build.zig.zon declares and setup-zig installs: a contributor following it builds with a compiler no release was built with, and nothing else in the gate reads the line" >&2;
  echo "a bump to .minimum_zig_version has to bump the zig line in .tool-versions with it" >&2; bad=1; }
tool_py_target="$(single_line "$tool_py_raw")"
tool_py="$(python_py "$tool_py_target")"
{ [ -n "$ruff_target" ] && [ -n "$tool_py_target" ] && [ "$ruff_target" = "$tool_py" ]; } || {
  echo "ruff.toml checks against $ruff_target and .tool-versions installs python ${tool_py_target:-none}: a contributor following it builds the lint venv for an interpreter the locks do not resolve for" >&2;
  echo "a bump to the floor has to bump the python line in .tool-versions with ruff.toml, the 'uv pip compile' in each manifest, and setup-linters" >&2; bad=1; }
# The uv setup-linters installs the linters with. It is the only pin in that
# action nothing read back, and the one an install can move on its own: a step
# that names no `version:` makes setup-uv install the newest release it can
# find, so the program that resolves and installs lint-requirements.txt becomes
# a different one on a push that changed no file. The lock's hashes still decide
# what lands in the venv, so the artifacts do not move; which uv reads them
# does, and no diff says so. The version is the Makefile's UV_VERSION, asked for
# through `required-uv-version` rather than spelled into the action, so the
# check is that the action still asks: a `version:` carrying a literal, a step
# that stopped running `make`, or a `version:` naming an id no step declares is
# a second place the pin moves without the file that names it.
uv_step="$(single_line "$uv_step_raw")"
{ [ "$uv_asked" = required-uv-version ] && [ -n "$uv_step" ] && printf '%s\n' "$uv_ids" | grep -qx -- "$uv_step"; } || {
  echo "$venv_action installs no uv version the Makefile names: UV_VERSION is what 'make --no-print-directory required-uv-version' prints, and the step that installs uv reads no such output, its version: naming step '${uv_step:-none}', so setup-uv installs whichever release is newest and the program that resolves the hashed locks changes without a diff" >&2;
  echo "the step that installs uv has to read 'make --no-print-directory required-uv-version' into an output and pass that output as its version:" >&2; bad=1; }
sc_url="$(single_line "$sc_url_raw")"
# because: '${version}' is literal text in the action's URL, not a variable to expand here
# shellcheck disable=SC2016
{ [ "$sc_asked" = required-shellcheck-version ] && [ "$sc_url" = '${version}' ]; } || {
  echo "$venv_action does not install shellcheck from the Makefile pin" >&2;
  bad=1; }
# The Zig version the README and CONTRIBUTING tell a contributor to install.
# build.zig.zon names it once, and setup-zig installs that same value, so a
# prose copy that drifts is a contributor building with a compiler no release
# ever used while the gate stays green: the optimized-build refusal in
# build.zig catches it at build time, but only after the download. Both files
# are read by bare name like the manifests above. Older versions are named in
# history (CHANGELOG.md's 0.17.0 entry, the benchmark and performance notes
# dated to their runs), so only the two install instructions are asked, and on
# them only a line that names Zig: a version-shaped string elsewhere in either
# file is some other tool's pin.
for prose in README.md CONTRIBUTING.md; do
  test -f "$prose" || { echo "no $prose, so the Zig version it names cannot be checked" >&2; exit 1; }
  # One pass for the versions the Zig lines name: grep -i into grep -oE
  # forked twice per prose file to print what one awk prints -- every
  # version-shaped string on a line naming Zig, in file order, one per
  # line as the greps printed them.
  zig_versions="$(awk 'tolower($0) ~ /zig/ { line = $0; while (match(line, /[0-9]+\.[0-9]+\.[0-9]+/)) { print substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH) } }' "$prose" || true)"
  # A Zig line naming no version, or no Zig line at all, names no version to
  # check: the stale test below then reads empty and passes, so a contributor
  # is told nothing to install while the gate stays green. Require the pin
  # itself on a Zig line, as the prose-floor checks require their line.
  printf '%s\n' "$zig_versions" | grep -qx "$ZIG_VERSION" || {
    echo "$prose names no Zig $ZIG_VERSION on any Zig line: a contributor following it is told no version to install, and the stale-version check has nothing to read" >&2;
    echo "a bump to .minimum_zig_version has to bump the Zig version named here with it" >&2; bad=1; }
  stale="$(printf '%s\n' "$zig_versions" | grep -vx "$ZIG_VERSION" | sort -u || true)"
  test -z "$stale" || {
    echo "$prose names Zig $stale, not $ZIG_VERSION, the version build.zig.zon declares and setup-zig installs: a contributor following it builds with a compiler no release was built with, and nothing else in the gate reads the line" >&2;
    echo "a bump to .minimum_zig_version has to bump the Zig version named here with it" >&2; bad=1; }
done
test "$bad" -eq 0
