#!/bin/sh
# The names a release asset carries, pinned against the list this tree publishes
# and against the Harbor adapter that looks the `make musl` binary up by one of
# them.
#
# `RELEASE_TARGETS` in the Makefile and `assetName` in src/update.zig are
# separate files, and a rename in either one breaks a user the same way: an
# asset published under a name no `microagent update` asks for is dead weight,
# and a target it asks for that nothing publishes is an update that fails on
# that platform the moment it runs. `zig build test` pins `assetName` against
# literals, so a rename there fails a test; this pins those literals against the
# list `release-assets` builds, which nothing else compares. Building every
# target proves the triples still compile; it says nothing about the names.
#
# The third name is the Harbor adapter's. It spells the binary it uploads as an
# f-string and the Makefile spells the one `make musl` writes as a make
# expansion, so neither file mentions the other, and a rename in one leaves a
# benchmark that cannot find a binary sitting beside it. Both arrive here as a
# shape with the architecture replaced by `%s`, which is the whole of the shared
# spelling.
#
# The published list arrives as arguments rather than being read out of the
# Makefile, for the reason `release-targets` exists: a second reading of the
# list is a second spelling of it, and two spellings can disagree.
LC_ALL=C
TZ=UTC
export LC_ALL TZ
set -eu

: "${1:?usage: check-targets.sh <update.zig> <adapter.py> <musl binary shape> <target>...}"
update_zig="$1"
adapter="$2"
musl_shape="$3"
shift 3

test "$#" -gt 0 || {
	echo "no published target was named, so there is no list to pin the names against" >&2
	exit 1
}
for target in "$@"; do
	case "$target" in
	'' | -* | *[!a-z0-9_.-]*)
		echo "'$target' is not a target triple this check can compare with an asset name" >&2
		exit 1
		;;
	esac
done

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

printf '%s\n' "$@" | sort >"$work/published"
repeated="$(uniq -d "$work/published")"
test -z "$repeated" || {
	echo "the published target list names a target more than once, so one asset has two rows:" >&2
	printf '  %s\n' "$repeated" >&2
	exit 1
}

# The asset names `update` asks for are the literals its own tests assert
# `assetName` produces. Nothing else in that file names one, so a change that
# leaves the tests naming the old spelling fails the suite rather than this.
names=""
if ! names="$(grep -h 'assetName(arena, "v' "$update_zig")"; then
	echo "$update_zig has no test asserting the asset name it builds, so the names it asks for cannot be read" >&2
	exit 1
fi
printf '%s\n' "$names" >"$work/names"
sed -n 's/.*"microagent-v[0-9][0-9.]*-\([^"]*\)".*/\1/p' "$work/names" >"$work/asked_names"
# Deduped before the compare, as the published list is refused on a repeat
# above: a test line asserting an asset twice (a second test block naming
# the same four) asks for the same four names, and the compare below read
# the repeats as extra asked-for targets nothing publishes, failing a tree
# whose spellings agree.
sort -u "$work/asked_names" >"$work/asked"
test -s "$work/asked" || {
	echo "the asset tests in $update_zig name no 'microagent-vX.Y.Z-<target>' asset, so there is nothing to compare" >&2
	exit 1
}

if ! cmp -s "$work/published" "$work/asked"; then
	echo "the targets this tree publishes and the asset names src/update.zig asks for are not the same list:" >&2
	comm -23 "$work/published" "$work/asked" >"$work/only_published"
	sed 's/^/  published, but no update asks for it: /' "$work/only_published" >&2
	comm -13 "$work/published" "$work/asked" >"$work/only_asked"
	sed 's/^/  asked for, but nothing publishes it: /' "$work/only_asked" >&2
	exit 1
fi

adapter_shape="$(sed -n 's/^BINARY_NAME = f"\(.*\)"$/\1/p' "$adapter")"
test -n "$adapter_shape" || {
	echo "$adapter declares no BINARY_NAME f-string, so the name it uploads cannot be read" >&2
	exit 1
}
# Every occurrence, not the first: the placeholder is spelled once today, and
# a second one left standing made its shape read as a rename that never
# happened, failing a tree whose two spellings agree. Deduped before the
# compare, as the asked-for list is above: a repeated line spelling the same
# shape twice asks for that one shape, and the compare read the repeat as a
# second shape nothing publishes, failing a tree whose spellings agree. Two
# different shapes still compare as two and refuse below.
printf '%s\n' "$adapter_shape" >"$work/adapter_raw"
sed 's/{HOST_ARCH}/%s/g' "$work/adapter_raw" >"$work/adapter_subst"
adapter_shape="$(sort -u "$work/adapter_subst")"
test "$musl_shape" = "$adapter_shape" || {
	echo "the Harbor adapter uploads '$adapter_shape', and 'make musl' writes '$musl_shape':" >&2
	echo "one of the two was renamed and the other was not, so the adapter cannot find the binary beside it" >&2
	exit 1
}

# The keys are the machine spellings the adapter folds, and amd64/arm64 are
# the two of them (`uname -m` on Darwin and some Linux images, the spellings
# the Makefile's MUSL_ARCH_amd64/MUSL_ARCH_arm64 and the Harbor README name):
# a key renamed to the spelling it maps to (amd64 -> x86_64) left every value
# published, so the loop below passed, while a host answering amd64 fell
# through the adapter's .get fallback to a binary name make musl never writes.
# Adding a machine spelling is a line here and in the adapter together; losing
# one is refused here rather than discovered on that host.
# Every alias the adapter resolves has to name an architecture the release
# publishes a musl asset for, since that is the file `make musl` produces and
# the one it uploads.
sed -n 's/^_ARCH_ALIASES = {\(.*\)}$/\1/p' "$adapter" >"$work/aliases_line"
tr ',' '\n' <"$work/aliases_line" >"$work/aliases_pairs"
sed -n 's/^[[:space:]]*"[^"]*":[[:space:]]*"\([^"]*\)"[[:space:]]*$/\1/p' "$work/aliases_pairs" >"$work/aliases"
sed -n 's/^[[:space:]]*"\([^"]*\)":[[:space:]]*"[^"]*"[[:space:]]*$/\1/p' "$work/aliases_pairs" >"$work/alias_keys"
alias_keys="$(cat "$work/alias_keys")"
for key in amd64 arm64; do
	case "
$alias_keys
" in
	*"
$key
"*) ;;
	*)
		echo "the Harbor adapter does not fold '$key' onto a published architecture, so a host answering '$key' looks for a binary make musl never writes" >&2
		exit 1
		;;
	esac
done
# The fold's values matter as much as its keys, and membership in the
# published list below cannot check them: both musl assets are published, so
# swapping the two values (amd64 -> aarch64, arm64 -> x86_64) left every
# resolved name published and this gate passed, while an amd64 host's
# container was handed the aarch64 binary it refuses to run. The spelling
# each key folds onto is the one the adapter's own table documents, so it is
# pinned here pair by pair.
for expected in 'amd64 x86_64' 'arm64 aarch64'; do
	key="${expected%% *}"
	want="${expected#* }"
	got="$(sed -n "s/^[[:space:]]*\"$key\":[[:space:]]*\"\([^\"]*\)\"[[:space:]]*\$/\1/p" "$work/aliases_pairs")"
	if [ "$got" != "$want" ]; then
		echo "the Harbor adapter folds '$key' onto '$got', not '$want', so that host is handed a binary for the wrong architecture" >&2
		exit 1
	fi
done
aliases="$(cat "$work/aliases")"
test -n "$aliases" || {
	echo "$adapter declares no architecture alias, so the name it resolves cannot be checked" >&2
	exit 1
}
# One scan of the published list for every alias, rather than a `grep` process
# per alias: the list is respelled from "$@" once here, and each alias is a
# shell test against it. Two aliases today, so the saving is two process
# starts on a gate that runs on every push; the shape is the one that holds
# when the alias table grows.
published="$(printf '%s\n' "$@")"
for arch in $aliases; do
	musl_target="$arch-linux-musl"
	found=""
	# A newline-delimited list needs no word splitting to test: the case is
	# taken against the whole list with the target bracketed by newlines.
	case "
$published
" in
	*"
$musl_target
"*) found=1 ;;
	esac
	if [ -z "$found" ]; then
		echo "the Harbor adapter resolves an alias to '$arch', and no published target is a linux-musl build of it" >&2
		exit 1
	fi
done

echo "the published targets are the names update asks for, and the Harbor adapter names the binary make musl writes"
