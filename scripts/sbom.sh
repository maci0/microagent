#!/bin/sh
# What a release ships, as an SPDX 2.3 inventory: the published assets with the
# digest of each, the one package they are, and every third-party pin the
# repository declares, each named with the manifest that declares it. A consumer
# or a vulnerability scanner reading the release page learns from the file that
# the binaries bundle no third-party code and link no libc, and which packages
# the repository does use and in what role, rather than inferring it from the
# size of the binary.
#
# The file describes dist/ as it stands, so it names the assets
# `make release-assets` produced and nothing else, and it is written into that
# directory so `make checksums` gives it a sidecar beside the assets'. The
# digests come from SHA256_CMD, the command the Makefile decided to hash with,
# passed in as the environment so a host without GNU coreutils writes an
# inventory that agrees with the sidecars it sits beside.
#
# The dist directory arrives as an argument so the Makefile stays the one place
# a release path is written down. The compiler arrives as ZIG_VERSION, for the
# same reason it is pinned once: a second `zig version` here would be a second
# answer to a question build.zig.zon already answers, and a host on a different
# compiler would then record itself rather than the toolchain that produced the
# assets.
#
# The locale and timezone are pinned here rather than left to the caller, because
# two `sort`s below decide the order the pins and the files are written in: under
# a locale whose collation puts `_` before `a`, or a case-insensitive one that
# orders ASCII by case, the same dist/ and the same manifests produce a document
# whose bytes depend on the machine that generated it. The Makefile exports the
# same pair for every other recipe, and this script is also run by hand, so the
# guarantee cannot live only there.
LC_ALL=C
TZ=UTC
export LC_ALL TZ
set -eu

: "${1:?usage: sbom.sh <dist directory>}"
: "${SHA256_CMD:?SHA256_CMD is required}"
: "${SHA1_CMD:?SHA1_CMD is required}"
# The compiler that produced the assets. It is required rather than defaulted:
# an inventory naming no toolchain describes binaries a consumer cannot rebuild,
# because the compiler decides the bytes and no checksum, no asset name and no
# pin in either manifest records it. A version that is not one fails the release
# rather than being written into the document, since a Tool creator a scanner
# cannot read is no record of anything. The Makefile reads this out of
# build.zig.zon, the same pin setup-zig installs on every runner and
# `zig-release-version` gates `release-assets` against, so the document names the
# toolchain that produced the files beside it rather than whatever compiler was
# on the machine that generated it.
case "${ZIG_VERSION:-}" in
'' | *[!0-9.]* | .* | *. | *..*)
	echo "ZIG_VERSION is '${ZIG_VERSION:-unset}', so the inventory would name no toolchain or one a scanner cannot read" >&2
	exit 1
	;;
esac

dist="$1"
# The two manifests the pins are read from, in the order they are listed in the
# inventory: a linter a push is gated with, then the benchmark harness's whole
# tree. The paths arrive as arguments with the dist directory rather than being
# written here, for the reason the directory is: one spelling of each.
shift
manifests="$*"

for file in $manifests; do
	test -f "$file" || { echo "no $file, so the inventory would omit pins the tree declares" >&2; exit 1; }
done

# The assets, by name, from the files rather than from a tag: what a release
# publishes is what is in this directory, and whether the build behind it names
# the version the tag does is `make check-assets`' question.
assets=
asset_count=0
for path in "$dist"/microagent-v*; do
	name="${path##*/}"
	# A previous run's inventory, and the sidecar beside it, are output of this
	# script rather than assets of the release. The glob is `microagent-v*`,
	# which the document's own name matches, so a second `make sbom` over a
	# dist/ that already holds one reads its own last output back as an asset:
	# the document then names a file that was never published, hashes it into
	# the package verification code, and every run after the first disagrees
	# with the one before it. `make release-assets` empties dist/ so a tag never
	# reaches that, but the target is run by hand over a build that is already
	# there, and a document that changes each time it is regenerated describes
	# nothing.
	case "$name" in
	*.sha256 | *.spdx.json | *.spdx.json.tmp.* | *.tmp.*) continue ;;
	esac
	test -f "$path" || continue
	# A name outside this set is a path a JSON string would have to escape, and
	# an escaped one is a name no scanner reads back as the asset it describes.
	case "$name" in
	*[!A-Za-z0-9._-]*)
		echo "$name is not a name this inventory can carry verbatim, so it is left out rather than written as an escape sequence" >&2
		exit 1
		;;
	esac
	assets="$assets $name"
	asset_count=$((asset_count + 1))
done
test -n "$assets" || {
	echo "no tagged assets in $dist/, so there is no release to describe: run 'make release-assets TAG=v0.2.0' first" >&2
	exit 2
}

# The asset order is sorted once here rather than left to the glob above: the
# files and relationships sections below and the verification code walk this
# list, and a glob's order is the shell's collation. One sort, three readers.
# because: assets is a space-separated list and each name is one word
# shellcheck disable=SC2086
assets="$(printf '%s\n' $assets | sort)"
# The first sorted name, cut off the sorted list in-process rather than by
# piping the list through `head` for its first line alone.
first="${assets%%"
"*}"
tag="${first#microagent-}"
tag="${tag%%-*}"
# The tag names the document and the version below, so it has to be the
# spelling a release carries (vX.Y.Z, the check-release form) and the asset
# has to carry something after it: an asset named microagent-vfoo-<target>, or
# a bare microagent-v0.2.0 with no target or LICENSE after the tag, read as
# tag vfoo / v0.2.0 here and wrote an inventory for a release no tag named --
# version foo in the first case, a document describing a file that is no
# published asset in the second. `make release-assets` writes only
# microagent-<tag>-<target> and microagent-<tag>-LICENSE, and check-release
# refuses a TAG that does not name build.zig.zon's version, so neither shape
# is a release this tree publishes. Refuse them here rather than naming the
# document after them, the way ZIG_VERSION above is refused a spelling no
# scanner can read.
case "$tag" in
v*[!0-9.]* | v | *..* | *.)
	echo "'$first' does not name a versioned asset (microagent-vX.Y.Z-<target>), so the inventory would be named for a release no tag carries" >&2
	exit 1
	;;
esac
case "$tag" in
v[0-9]*)
	;;
*)
	echo "'$first' does not name a versioned asset (microagent-vX.Y.Z-<target>), so the inventory would be named for a release no tag carries" >&2
	exit 1
	;;
esac
case "$first" in
"microagent-$tag" | "microagent-$tag-")
	echo "'$first' carries no asset after its tag, so there is no published file for the inventory to describe" >&2
	exit 1
	;;
esac
# One release, one tag: the document is named and versioned from the first
# asset alone, so a dist/ holding two tags (a hand-run `make sbom` over last
# release's leftovers beside this one's) wrote one release's document around
# the other release's files, digests included, and every reader took it for
# the tag on its name. `make release-assets` empties dist/, so a tag never
# produces this; refuse the mixture rather than describing both releases as
# either one.
# because: assets is a space-separated list and each name is one word
# shellcheck disable=SC2086
for name in $assets; do
	other="${name#microagent-}"
	other="${other%%-*}"
	test "$other" = "$tag" || {
		echo "$name is not a $tag asset, so this dist/ holds more than one release and one inventory cannot describe both" >&2
		exit 1
	}
done
# build.zig.zon carries no v and a tag does, so the version the package and
# the download location name is the tag's second field. The file itself is
# named after the tag, because the name a release publishes is the one the
# assets beside it carry.
version="${tag#v}"
commit="$(git log -1 --format=%H)" || {
	echo "the commit this inventory describes could not be read, so the document has no unique name" >&2
	exit 1
}
test -n "$commit" || { echo "this tree has no commit, so there is nothing for the inventory to name" >&2; exit 1; }
copyright="$(sed -n '/^Copyright /{p;q;}' LICENSE)"
test -n "$copyright" || { echo "LICENSE names no copyright line, so the inventory would carry NOASSERTION where the grant is" >&2; exit 1; }
# The line is written verbatim into the package's copyrightText JSON string
# below, so a quote or backslash in it (a holder spelled `A "B" <a@b>`) would
# end that string early and the release would publish an inventory that is
# not JSON beside sidecars `make checksums` writes from the same bytes --
# the truncated-document shape the staging rename below exists to refuse,
# reached without any truncation. Escaped here, beside the word the role
# loop escapes the same two bytes for, at the one reading of the line.
# Tab and CR get the same spelling: a JSON string cannot carry them
# literally either. Any other C0 byte is refused rather than published.
# Control bytes are built once here: spelled inline in each pattern, every
# `case` re-ran `printf` per alternative, per string tested. One `printf`
# builds all thirty bytes (the 29 refused C0 controls, tab, CR) and each
# variable is cut off the front in turn, so startup forks once here rather
# than thirty times -- the same spelling cost this script already removed
# from the license fold and the role loop below.
_ctl_rest="$(printf '\001\002\003\004\005\006\007\010\013\014\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037\t\r')"
ctl_01="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_02="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_03="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_04="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_05="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_06="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_07="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_08="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_11="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_12="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_14="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_15="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_16="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_17="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_18="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_19="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_20="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_21="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_22="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_23="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_24="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_25="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_26="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_27="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_28="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_29="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_30="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_31="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_tab="${_ctl_rest%"${_ctl_rest#?}"}"; _ctl_rest="${_ctl_rest#?}"
ctl_cr="$_ctl_rest"
unset _ctl_rest
json_sanitize() {
	case "$1" in
	*$ctl_01* | *$ctl_02* | *$ctl_03* | *$ctl_04* | *$ctl_05* | *$ctl_06* | *$ctl_07* | *$ctl_08* | *$ctl_11* | *$ctl_12* | *$ctl_14* | *$ctl_15* | *$ctl_16* | *$ctl_17* | *$ctl_18* | *$ctl_19* | *$ctl_20* | *$ctl_21* | *$ctl_22* | *$ctl_23* | *$ctl_24* | *$ctl_25* | *$ctl_26* | *$ctl_27* | *$ctl_28* | *$ctl_29* | *$ctl_30* | *$ctl_31*)
		echo "a string this inventory writes into JSON carries a control byte no JSON string can carry, so the document would not be JSON" >&2
		exit 1
		;;
	esac
	printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g; s/\t/\\t/g; s/\r/\\r/g'
}
case "$copyright" in
*\\* | *\"* | *"$ctl_tab"* | *"$ctl_cr"*) copyright="$(json_sanitize "$copyright")" ;;
*$ctl_01* | *$ctl_02* | *$ctl_03* | *$ctl_04* | *$ctl_05* | *$ctl_06* | *$ctl_07* | *$ctl_08* | *$ctl_11* | *$ctl_12* | *$ctl_14* | *$ctl_15* | *$ctl_16* | *$ctl_17* | *$ctl_18* | *$ctl_19* | *$ctl_20* | *$ctl_21* | *$ctl_22* | *$ctl_23* | *$ctl_24* | *$ctl_25* | *$ctl_26* | *$ctl_27* | *$ctl_28* | *$ctl_29* | *$ctl_30* | *$ctl_31*)
	json_sanitize "$copyright" >/dev/null
	;;
esac
# The grant, as the SPDX identifier the document records, read out of LICENSE
# rather than written here: an inventory that claims MIT over a relicensed tree
# is a document a scanner and a reader both believe, and the reader is the one
# it misleads. An identifier this script does not know stops the release, so a
# relicensing is a line added to the list below and nothing else to find.
license_named="$(sed -n '1{s/[[:space:]]*[Ll]icen[cs]e[[:space:]]*$//;p;}' LICENSE)"
license=
# Case folded with the locale's own ranges, so a LICENSE whose first line
# reads "mit" or "Mit" is the identifier the list spells rather than a
# release that stops on a spelling. The folded spellings are the constants
# themselves lowercased, matched directly: the previous form spawned a
# `tr` per identifier to fold nine known strings, one process start each,
# to compare against the one folded value.
case "$(printf '%s' "$license_named" | tr '[:upper:]' '[:lower:]')" in
mit) license=MIT ;;
apache-2.0) license=Apache-2.0 ;;
isc) license=ISC ;;
bsd-2-clause) license=BSD-2-Clause ;;
bsd-3-clause) license=BSD-3-Clause ;;
mpl-2.0) license=MPL-2.0 ;;
unlicense) license=Unlicense ;;
zlib) license=Zlib ;;
cc0-1.0) license=CC0-1.0 ;;
esac
test -n "$license" || {
	echo "LICENSE names '$license_named', which is no SPDX identifier this script writes" >&2
	exit 1
}
# The creation time is SOURCE_DATE_EPOCH, required rather than defaulted to
# the wall clock. `check-reproducible` varies SOURCE_DATE_EPOCH between its two
# builds of every target, and the reproducible-builds convention is that a
# toolchain stamps that value into the artifacts it writes; a document carrying
# the wall clock instead means regenerating the inventory over an unchanged
# dist/ yields different bytes, so a checksum published beside it describes a
# file nobody can produce again. The `sbom` target defaults the value to the
# commit's own author date, which is a function of the source; a caller that
# runs this script by hand names it the same way. The conversion is spelled for
# both date implementations: GNU coreutils takes `-d @<epoch>` and BSD takes
# `-r <epoch>`, and a host with neither of those fails the release rather than
# falling back to a clock, because a silent fallback is the nondeterminism this
# removes.
case "${SOURCE_DATE_EPOCH:-}" in
	*[!0-9]* | '')
		echo "SOURCE_DATE_EPOCH is '${SOURCE_DATE_EPOCH:-unset}', which is not a Unix timestamp: set it (the sbom target defaults it to the commit's author date), or the inventory would carry the wall clock and no rebuild could reproduce the sidecar beside it" >&2
		exit 1
		;;
esac
# A timestamp past 9999-12-31T23:59:59Z is refused here rather than handed
# to a conversion below: the `created` spelling is a four-digit year, so a
# later epoch prints a five-digit year (`10000-01-01T00:00:00Z`) no
# SPDX/ISO-8601 reader parses as written, and past a signed 64-bit count it
# is outside every conversion this host offers besides. The bound is
# compared on the spelling, leading zeros aside -- the conversion reads
# them away -- so no length of padding reaches the arithmetic:
# 253402300799 is 9999-12-31T23:59:59Z, the widest four-digit-year time.
epoch_digits="${SOURCE_DATE_EPOCH#"${SOURCE_DATE_EPOCH%%[!0]*}"}"
# because: equal-length digit strings compare lexically exactly as they compare numerically, and POSIX test has no string-greater form shellcheck admits
# shellcheck disable=SC2071,SC3012
if [ "${#epoch_digits}" -gt 12 ] || { [ "${#epoch_digits}" -eq 12 ] && [ "$epoch_digits" '>' "253402300799" ]; }; then
	echo "SOURCE_DATE_EPOCH is '$SOURCE_DATE_EPOCH', which is not a Unix timestamp this inventory can carry: it is past 9999-12-31T23:59:59Z, the widest time the four-digit year below can spell, so the document would name a creation time nobody set" >&2
	exit 1
fi

# The BSD form `-r <epoch>` is tried only where this host is not GNU date:
# GNU `date -r FILE` reads a file's mtime, so on a GNU host whose `-d @`
# form failed for another reason, a file named by the epoch's digits in the
# working directory would be read as the timestamp and the inventory would
# carry that file's minute as its creation time. `date --version` names GNU
# coreutils (BSD date has no --version and fails it), which is the one
# spelling that takes `-d @<epoch>`; a host with neither form still falls
# through to the refusal below, and a BSD host still takes `-r`.
if date --version >/dev/null 2>&1; then
	if created="$(date -u -d "@$SOURCE_DATE_EPOCH" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"; then
		:
	else
		echo "no date on this host converts a Unix timestamp, so the inventory cannot honor SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH" >&2
		exit 1
	fi
elif created="$(date -u -r "$SOURCE_DATE_EPOCH" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"; then
	:
else
	echo "no date on this host converts a Unix timestamp, so the inventory cannot honor SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH" >&2
	exit 1
fi

# One line per pin, the manifest that declares it last, deduplicated on the pin
# so a package both manifests name is described once, by the first of them.
# The third field is what the manifest's own `via` comment says the pin is
# there for, and it is read rather than written because the two sets are a
# linter's two packages and the benchmark harness's ninety: a document that
# called boto3 a linter would describe a role nothing in this tree gives it,
# and a role read out of the lock cannot drift from the lock.
pins_listed="$(
	for manifest in $manifests; do
		awk -v manifest="$manifest" '
			function flush() { if (cur != "") print cur "|" manifest "|" parents; cur = ""; parents = ""; wrapped = 0 }
			/^[A-Za-z0-9_.-]+==/ { flush(); cur = $1; next }
			cur == "" { next }
			# `    # via <parent>` names the parents on the comment line itself.
			/^[[:space:]]*# via[[:space:]]+/ {
				wrapped = 0
				for (i = 3; i <= NF; i++) parents = parents " " $i
				next
			}
			# `    # via` with nothing after it puts the parents on the lines below.
			/^[[:space:]]*# via[[:space:]]*$/ { wrapped = 1; next }
			wrapped && /^[[:space:]]*#   [^ ]/ { for (i = 1; i <= NF; i++) if ($i != "#") parents = parents " " $i; next }
			END { flush() }
		' "$manifest" || exit 1
	done
)"
pins="$(printf '%s\n' "$pins_listed" | sort -u -t'|' -k1,1)"
test -n "$pins" || { echo "no manifest names a package, so the inventory would claim the tree pins nothing" >&2; exit 1; }
# A pin is written into the inventory verbatim as a package name, a version
# and an SPDXID, so a pin outside the name set the manifests are read with
# (a quote in a version, say) would be written as an escape no scanner reads
# back, or as invalid JSON beside the assets it describes. Refused here,
# before the document block opens its output: the manifests uv writes carry
# none, and one that does is a manifest this inventory cannot carry.
# The count is the loop's own tally: taken here, before the document block
# opens its output, rather than by rereading $pins through a `wc` pipeline
# in the closing report -- a second pass over the pins and two more process
# starts to recount what this loop already walked.
pin_count=0
while IFS='|' read -r pin _; do
	case "${pin%%==*}" in *[!A-Za-z0-9._-]*) echo "${pin%%==*} is not a package name this inventory can carry verbatim" >&2; exit 1 ;; esac
	case "${pin#*==}" in *[!A-Za-z0-9._-]* | '') echo "${pin#*==} is not a version this inventory can carry verbatim for ${pin%%==*}" >&2; exit 1 ;; esac
	pin_count=$((pin_count + 1))
done <<EOF
$pins
EOF
# Two different pins can spell one SPDXID: the ID joins name and version
# with a hyphen, and a hyphen spells inside both halves, so foo-bar==1 and
# foo==bar-1 both read SPDXRef-Package-foo-bar-1. An inventory carrying two
# packages under one ID describes neither, and no reader can tell which pin a
# relationship naming that ID applies to. The pins were deduplicated by
# spelling above, which cannot see this collision, so it is refused here,
# before the document block opens its output, by the one sort that groups
# equal IDs together. The previous form re-read every pin in a shell loop
# and tested each ID against the accumulated list, which is O(n^2) in the
# pin count (5,000 pins took ~1.7s in the loop alone); one awk pass with an
# associative array names the same repeated ID in linear time, keeping the
# last collision seen exactly as the loop kept overwriting its own.
duplicate_id="$(awk -F'|' '{ id = $1; sub(/==/, "-", id); full = "SPDXRef-Package-" id; if (full in seen) dup = full; seen[full] = 1 } END { if (dup != "") print dup }' <<EOF
$pins
EOF
)"
test -z "$duplicate_id" || {
	echo "two pins spell one package ID ($duplicate_id), so the inventory would carry two packages under one SPDXRef" >&2
	exit 1
}

# The digest of one file, through the command the sidecars beside these assets
# were written with. SHA256_CMD is that command, which the Makefile resolved
# before it got here, so a host without GNU coreutils hashes the way its
# sidecars were written. It is a word list rather than a command with a flag,
# because on such a host it is "shasum -a 256" and three words.
hash_command="$SHA256_CMD"
test -n "$hash_command" || {
	echo "SHA256_CMD is empty, so the digests this inventory records cannot be read" >&2
	exit 2
}
hash() {
	width=$1
	shift
	output=$("$@") || return $?
	value=${output%% *}
	[ "${#value}" -eq "$width" ] || return 1
	case "$value" in *[!A-Fa-f0-9]*) return 1 ;; esac
	printf '%s\n' "$value"
}

digest() {
	path="$1"
	# because: hash_command is a word list, and "shasum -a 256" is three of them
	# shellcheck disable=SC2086
	set -- $hash_command
	hash 64 "$@" "$path"
}

# SPDX 2.3 requires a package whose files were analyzed to carry a
# verification code, and a consumer checking the document against the files it
# names has nothing to recompute without one. The code is the SHA1 of the
# SHA1 digests of the files, concatenated in file-name order, so the digest is
# of digests and the outer hash is the one the format names. SHA1 is specified
# here and is not the digest the sidecars use: a package manager recomputes this
# one with a SHA1 implementation, and a SHA256 code would be no code at all. It
# arrives as SHA1_CMD, the command the Makefile resolved, for the reason
# SHA256_CMD does: one place decides which hashing command this host has.
sha1_command="$SHA1_CMD"
test -n "$sha1_command" || {
	echo "SHA1_CMD is empty, so the SPDX verification code cannot be computed" >&2
	exit 2
}
sha1() {
	# because: sha1_command is a word list, and "shasum -a 1" is three of them
	# shellcheck disable=SC2086
	set -- $sha1_command
	hash 40 "$@"
}
# Both digests of one asset are hashed here, from the one snapshot read
# below, and held for the document block, rather than hashed in two passes
# over the live dist/: a pass here and the per-file reads inside the block
# straddle a concurrent `release-assets` publish (or a hand-run `make sbom`
# beside CI) replacing an asset, and the document then carried a
# verification code over the old bytes beside a checksumValue over the new
# ones -- internally inconsistent, and indistinguishable from a correct
# inventory by any reader that trusts either field. The snapshot is taken
# once per asset into a staging file beside it and both hash commands read
# that, so the two fields describe identical bytes; an asset replaced after
# its snapshot is a later state this document does not describe, which no
# snapshot of a live directory can exclude. The snapshot name carries the
# same `.tmp.` shape the asset loop above skips, so a concurrent sbom does
# not read another run's snapshot as a published asset.
file_digests=
asset_digests=
# because: assets is a space-separated list and each name is one word
# shellcheck disable=SC2086
for name in $assets; do
	snapshot="$(mktemp "$dist/$name.tmp.XXXXXX")"
	if ! cat "$dist/$name" > "$snapshot"; then
		echo "the asset $name could not be read, so the inventory would record no digest for it" >&2
		rm -f "$snapshot"
		exit 1
	fi
	file_digest=$(sha1 < "$snapshot")
	file_digests="$file_digests$file_digest"
	# The per-file SHA256 gets the same failure reading the document block
	# gave it: a command substitution's failure is not the printf's, so an
	# unreadable asset is refused here, before the staging file opens, on
	# the status and the empty test together -- a hash command that printed
	# nothing and succeeded records no checksum either.
	asset_digest="$(digest "$snapshot")"
	rm -f "$snapshot"
	test -n "$asset_digest" || {
		echo "the digest of $name could not be read, so the inventory would record no checksum for it" >&2
		exit 1
	}
	asset_digests="$asset_digests$asset_digest "
done
verification_code="$(printf '%s' "$file_digests" | sha1)"
test -n "$verification_code" || {
	echo "the verification code could not be computed, so the inventory would carry none where SPDX requires one" >&2
	exit 1
}

out="$dist/microagent-$tag.spdx.json"
# The staging name is per-invocation, not the fixed "$out.tmp": two concurrent
# `make sbom` runs over the same dist/ (parallel release jobs, a hand run
# beside CI) would otherwise open the same staging file, interleave their
# documents into one corrupt file, and race the rename -- the loser renames
# (or fails to stat) a name the winner already took, publishing the winner's
# bytes under its own name or failing after writing them. mktemp beside the
# destination keeps the rename on one filesystem, and the trap removes the
# staging file on every exit path the rename did not consume. The asset loop
# above skips this shape, so a concurrent run (or one started over a killed
# run's leftover) does not read the staging file as a published asset.
staging="$(mktemp "$out.tmp.XXXXXX")"
trap 'rm -f "$staging"' EXIT
{
	printf '{\n'
	printf '  "spdxVersion": "SPDX-2.3",\n'
	printf '  "dataLicense": "CC0-1.0",\n'
	printf '  "SPDXID": "SPDXRef-DOCUMENT",\n'
	printf '  "name": "microagent-%s",\n' "$version"
	printf '  "documentNamespace": "https://github.com/maci0/microagent/spdx/microagent-%s-%s",\n' "$version" "$commit"
	printf '  "creationInfo": {\n'
	printf '    "created": "%s",\n' "$created"
	printf '    "creators": [\n'
	printf '      "Tool: scripts/sbom.sh",\n'
	printf '      "Tool: zig %s",\n' "$ZIG_VERSION"
	printf '      "Organization: microagent (https://github.com/maci0/microagent)"\n'
	printf '    ]\n'
	printf '  },\n'
	printf '  "packages": [\n'
	printf '    {\n'
	printf '      "SPDXID": "SPDXRef-Package-microagent",\n'
	printf '      "name": "microagent",\n'
	printf '      "versionInfo": "%s",\n' "$version"
	printf '      "downloadLocation": "https://github.com/maci0/microagent/releases/tag/v%s",\n' "$version"
	printf '      "filesAnalyzed": true,\n'
	printf '      "packageVerificationCode": {\n'
	printf '        "packageVerificationCodeValue": "%s"\n' "$verification_code"
	printf '      },\n'
	printf '      "licenseConcluded": "%s",\n' "$license"
	printf '      "licenseDeclared": "%s",\n' "$license"
	printf '      "copyrightText": "%s",\n' "$copyright"
	printf '      "primaryPackagePurpose": "APPLICATION",\n'
	printf '      "comment": "The published assets. The binaries link no libc and carry no third-party code: build.zig.zon declares no dependency, and the files listed below are the whole of what a release is. They were built with the Zig version named in creationInfo.creators, the pin build.zig.zon declares and CI installs."\n'
	printf '    }'
	# A here-document rather than a pipe: a pipe would run the loop in a
	# subshell, and the separator each entry after the first needs is state.
	while IFS='|' read -r pin manifest via; do
		name="${pin%%==*}"
		pin_version="${pin#*==}"
		# The role is what the manifest records, in each of the three shapes a
		# `via` comment takes. A pin the manifest names no parent for says so
		# rather than being described as a linter or the adapter, which is the
		# one role nothing in this tree can support from an absent record.
		case "$via" in
			" -r "*)
				role="Declared in $manifest, which uv resolves directly for the gate or the benchmark, and in no published asset."
				;;
			" "*)
				role="Pinned in $manifest as a dependency of${via}, resolved by uv and asked for by nothing here, and in no published asset."
				;;
			*)
				role="Pinned in $manifest, which records no parent for it, and in no published asset."
				;;
		esac
		# The role quotes the manifest's own `via` words, which are text a
		# comment in the manifest controls: a quote or a backslash among them
		# ended the string early and left an inventory that is not JSON, beside
		# the sidecars `make checksums` writes from the same bytes. Escaped
		# here rather than refused, because the words are description, not
		# identity: the pin above is refused a spelling no scanner reads back.
		# Absent both bytes the sed spawn is a fork that cannot change the
		# string; only a role carrying one pays it (~90 pins per run).
		case "$role" in
		*\\* | *\"* | *"$ctl_tab"* | *"$ctl_cr"*) role="$(json_sanitize "$role")" ;;
		*$ctl_01* | *$ctl_02* | *$ctl_03* | *$ctl_04* | *$ctl_05* | *$ctl_06* | *$ctl_07* | *$ctl_08* | *$ctl_11* | *$ctl_12* | *$ctl_14* | *$ctl_15* | *$ctl_16* | *$ctl_17* | *$ctl_18* | *$ctl_19* | *$ctl_20* | *$ctl_21* | *$ctl_22* | *$ctl_23* | *$ctl_24* | *$ctl_25* | *$ctl_26* | *$ctl_27* | *$ctl_28* | *$ctl_29* | *$ctl_30* | *$ctl_31*)
			json_sanitize "$role" >/dev/null
			;;
		esac
		printf ',\n'
		printf '    {\n'
		printf '      "SPDXID": "SPDXRef-Package-%s-%s",\n' "$name" "$pin_version"
		printf '      "name": "%s",\n' "$name"
		printf '      "versionInfo": "%s",\n' "$pin_version"
		printf '      "downloadLocation": "NOASSERTION",\n'
		printf '      "filesAnalyzed": false,\n'
		printf '      "licenseConcluded": "NOASSERTION",\n'
		printf '      "licenseDeclared": "NOASSERTION",\n'
		printf '      "primaryPackagePurpose": "OTHER",\n'
		printf '      "externalRefs": [\n'
		printf '        {\n'
		printf '          "referenceCategory": "PACKAGE-MANAGER",\n'
		printf '          "referenceType": "purl",\n'
		printf '          "referenceLocator": "pkg:pypi/%s@%s"\n' "$name" "$pin_version"
		printf '        }\n'
		printf '      ],\n'
		printf '      "comment": "%s"\n' "$role"
		printf '    }'
	done <<EOF
$pins
EOF
	printf '\n  ],\n'
	printf '  "files": [\n'
	separator=
	# because: assets is a space-separated list and each name is one word
	# shellcheck disable=SC2086
	for name in $assets; do
		printf '%s' "$separator"
		printf '    {\n'
		printf '      "SPDXID": "SPDXRef-File-%s",\n' "$name"
		printf '      "fileName": "%s",\n' "$name"
		printf '      "checksums": [\n'
		# The digest held from the one pass above, taken in asset order:
		# re-reading the asset here would describe a later state than the
		# verification code was hashed from (see that pass).
		asset_digest="${asset_digests%% *}"
		asset_digests="${asset_digests#* }"
		test -n "$asset_digest" || {
			echo "the digest of $name could not be read, so the inventory would record no checksum for it" >&2
			exit 1
		}
		printf '        {\n'
		printf '          "algorithm": "SHA256",\n'
		printf '          "checksumValue": "%s"\n' "$asset_digest"
		printf '        }\n'
		printf '      ],\n'
		printf '      "licenseConcluded": "%s",\n' "$license"
		printf '      "licenseDeclared": "%s",\n' "$license"
		printf '      "copyrightText": "%s"\n' "$copyright"
		printf '    }'
		separator=,
	done
	printf '\n  ],\n'
	printf '  "relationships": [\n'
	printf '    {\n'
	printf '      "spdxElementId": "SPDXRef-DOCUMENT",\n'
	printf '      "relatedSpdxElement": "SPDXRef-Package-microagent",\n'
	printf '      "relationshipType": "DESCRIBES"\n'
	printf '    }'
	# because: assets is a space-separated list and each name is one word
	# shellcheck disable=SC2086
	for name in $assets; do
		printf ',\n'
		printf '    {\n'
		printf '      "spdxElementId": "SPDXRef-Package-microagent",\n'
		printf '      "relatedSpdxElement": "SPDXRef-File-%s",\n' "$name"
		printf '      "relationshipType": "CONTAINS"\n'
		printf '    }'
	done
	while IFS='|' read -r pin _; do
		name="${pin%%==*}"
		pin_version="${pin#*==}"
		printf ',\n'
		printf '    {\n'
		printf '      "spdxElementId": "SPDXRef-Package-%s-%s",\n' "$name" "$pin_version"
		printf '      "relatedSpdxElement": "SPDXRef-Package-microagent",\n'
		printf '      "relationshipType": "BUILD_DEPENDENCY_OF"\n'
		printf '    }'
	done <<EOF
$pins
EOF
	printf '\n  ],\n'
	printf '  "annotations": [\n'
	printf '    {\n'
	printf '      "annotationType": "OTHER",\n'
	printf '      "annotator": "Tool: scripts/sbom.sh",\n'
	printf '      "annotationDate": "%s",\n' "$created"
	printf '      "comment": "No published asset has a third-party component: build.zig.zon declares no dependency, the binaries are statically linked, and every package it names is a development or benchmark pin that no release artifact contains. Each pin carries NOASSERTION because no manifest in this tree records one; a consumer who needs the license text for a pin reads the project it names. The package and the assets carry the license LICENSE grants."\n'
	printf '    }\n'
	printf '  ]\n'
	printf '}\n'
# The document is written beside its destination and renamed into it, the way
# `make release-assets` stages an asset and `make checksums` stages a sidecar.
# The block above can stop halfway: an asset whose digest cannot be read exits
# from inside it, and a redirect into the final name leaves half a document
# there. Both asset loops above already skip `*.spdx.json`, the asset
# snapshot shape `*.tmp.*`, and the staging shape below, and `make checksums` skips `*.tmp` as well
# never hashed into the package, but nothing downstream can tell a truncated
# document from a complete one: `check-checksums` reads every `dist/microagent-*`
# back, hashes whatever is there and compares it with the sidecar written from
# the same truncated bytes, so a release would publish an inventory that is not
# JSON. A rename is atomic, so the name holds the previous document or the new
# one and never half of either.
} > "$staging"
# mktemp stages at 0600, so name the published mode before the rename: left
# alone the inventory ships 0600 on every host (644 under the usual umask on
# the sidecars beside it), and a packager tarring dist/ records the builder's
# mktemp default rather than a function of the source.
chmod 644 "$staging"
mv "$staging" "$out"
# The inventory is a published asset beside the binaries, and the binaries'
# mtimes are stamped from SOURCE_DATE_EPOCH by `release-assets`: stamp this
# file the same way, or a `dist/` that is otherwise a function of the source
# carries one file whose mtime is the minute the inventory was regenerated,
# and a packager tarring `dist/` records that minute rather than the date the
# document names. The stamp is `touch -t` on the UTC spelling `created`
# already holds from the conversion above, rebuilt with parameter expansions
# alone, because `touch -t` reads its stamp in local time and the spelling is
# UTC: the TZ prefix keeps the two whole-second times the exact epoch, and
# `touch -t` is the one stamp form GNU and BSD touch both spell, where
# `touch -d @<epoch>` would fail on a BSD host. No interpreter is started for
# one utime (~10ms of python startup measured against under a millisecond
# for the touch fork).
epoch_year="${created%%-*}"
epoch_rest="${created#*-}"
epoch_month="${epoch_rest%%-*}"
epoch_rest="${epoch_rest#*-}"
epoch_day="${epoch_rest%%T*}"
epoch_rest="${epoch_rest#*T}"
epoch_hour="${epoch_rest%%:*}"
epoch_rest="${epoch_rest#*:}"
epoch_min="${epoch_rest%%:*}"
epoch_sec="${epoch_rest##*:}"
TZ=UTC touch -t "${epoch_year}${epoch_month}${epoch_day}${epoch_hour}${epoch_min}.${epoch_sec%Z}" "$out"
trap - EXIT

echo "wrote $out: $asset_count assets, $pin_count declared pins"
