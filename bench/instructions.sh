#!/bin/sh
# Retired instructions per unit of work, for the paths a run actually walks.
#
#   sh bench/instructions.sh            print the table
#   sh bench/instructions.sh --check    the same, and fail on a row that left
#                                       the band in either direction
#
# Why instructions and not time. Wall clock moves with frequency scaling, the
# CPU quota and whatever else the machine is doing, so a wall-clock gate fails
# on a busy runner for reasons that have nothing to do with the code. Retired
# instructions for a fixed binary and a fixed input are a property of the code:
# these rows repeat to within 0.001%. That makes an algorithmic regression
# measurable and a noisy machine irrelevant. `bench/overhead.sh` answers the
# product question, which is how long a run takes; this one answers the code
# question, which is how much work the run is.
#
# That claim is checked here rather than assumed, on the samples each row
# already takes. A count perf could only watch for part of the run is a scaled
# estimate, not what the path retired, and a row whose own repeats move by as
# much as the band it is judged in says nothing about the code. Both are
# refused: exit 2 and the reason, the same code this script uses for a build
# that failed or a filter that selected nothing. A gate that answered "pass" or
# "fail" on either would be a verdict about the machine.
#
# Each row is a test whose body is that path and little else. The baseline row
# is the same binary with no test selected, and every other row is reported net
# of it, so what is left is the path rather than process start.
#
# The level measured here is the level that ships. Release builds in the
# Makefile name only `-Dtarget=` triples (x86_64/aarch64 linux-musl, macos)
# with no `-Dcpu=`, so `standardTargetOptions` resolves them to each
# architecture's baseline CPU. A bare `zig test` with no `-mcpu` instead
# resolves to the build machine's native CPU, so a vector change measured
# here was measured on a wider level than any shipped binary runs, and the
# baseline it was compared against was recorded at that wider level too.
# Pin `-mcpu=baseline` so base and candidate agree with the shipped level
# on every machine. A host that cannot run the baseline fails the build
# below rather than silently measuring the native level.
#
# One worry this had to answer: a test allocates through std.testing.allocator,
# which is a DebugAllocator, and the shipped binary does not. It links no libc,
# so its init.gpa is std.heap.smp_allocator. Measured on the frame path, the
# DebugAllocator charges 1.00x what the product pays (3,899 against 3,885
# instructions a frame), because the frame arena is reset keeping its capacity
# and so allocates nothing once it is warm. The counters here describe the
# binary that ships, not a slower instrument around it.
#
# Linux only, unlike the other bench scripts: the counter it reports is read
# from `perf stat`, and macOS has no equivalent that counts instructions.
set -u

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root" || exit 2

zig=${ZIG:-zig}
runs=${RUNS:-3}
# 10%: wide enough that a change in codegen does not fail the gate, tight
# enough that doubling a path's work does.
tolerance=${TOLERANCE:-10}

for value in "$runs" "$tolerance"; do
	case "$value" in
	'' | *[!0-9]*) echo 'bench/instructions.sh: RUNS and TOLERANCE must be decimal integers' >&2; exit 2 ;;
	esac
done
[ "$runs" -gt 0 ] 2>/dev/null || {
	echo 'bench/instructions.sh: RUNS must be a positive platform integer' >&2
	exit 2
}

command -v perf >/dev/null 2>&1 || {
	# Say which platform rather than leaving a macOS contributor to install
	# something that will never be there.
	printf '%s\n' "bench/instructions.sh: this measurement needs Linux perf, which macOS does not ship; nothing to measure" >&2
	exit 2
}

# Row name, test filter, units the row's work is done in. Per-unit numbers stay
# comparable when a test grows.
# The baseline is measured once, before this loop, so it is not a row.
# The tree's own gitignored .scratch/, for the reason bench/run.sh and
# bench/gauntlet.sh build theirs there rather than under ${TMPDIR:-/tmp}: /tmp is
# a tmpfs on most Linux hosts, and a run writes a test binary and a perf report
# per row into it, so the measurement's disk is the host's RAM. It is inside the
# tree so `rm -rf` in the harness leaves nothing to sweep up by hand, and it is
# still the tree's, not a path two accounts on a shared machine share.
# BENCH_WORK overrides it for a contributor who names a scratch disk.
work_root="${BENCH_WORK:-$root/.scratch/instructions}"
# mktemp inside that root rather than at a fixed name: two runs on one host
# would otherwise share one directory, and each would delete the other's binary.
mkdir -p "$work_root" || exit 2
work=$(mktemp -d "$work_root/run-XXXXXX") || exit 2
# The signal traps are `bench/overhead.sh`'s, for its reason: an EXIT trap is
# not run when the shell is killed, and a `perf` run over five rows takes
# minutes, so Ctrl-C is the ordinary way to stop one and the work directory
# holding its binary was left behind.
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
bin="$work/instructions-test"

# The rows live in $work rather than beside this script: a predictable path in a
# world-writable directory is another account's file to write through.
cat >"$work/rows" <<'ROWS'
stream content frame|stream.test.a long stream costs|20000
stream tool-arg frame|stream.test.streamed argument fragments|2000
compaction of a 1 MB conversation|conversation.test.compaction elides|1
build the request body 40 times|main.test.one request body|40
ranged read of a 512 KB line|main.test.a ranged read of a long line|1
ROWS
rows="$work/rows"

export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$root/.zig-cache/global}"
opts=$(find "$root/.zig-cache/c" -maxdepth 2 -name options.zig -type f -print -quit 2>/dev/null)
[ -f "$opts" ] || {
	printf '%s\n' "bench/instructions.sh: run 'zig build test' once first" >&2
	exit 2
}
# `zig env` knows where its own lib is; guessing from the binary path breaks
# the moment zig is installed somewhere else.
zigenv=$("$zig" env)
lib=$(printf '%s' "$zigenv" | sed -n '/\.lib_dir = "/{s/.*\.lib_dir = "\([^"]*\)".*/\1/p;q;}')
if [ -z "$lib" ] || [ ! -d "$lib" ]; then
	std=$(printf '%s' "$zigenv" | sed -n '/\.std_dir = "/{s/.*\.std_dir = "\([^"]*\)".*/\1/p;q;}')
	# `dirname` of an empty word is `.`, a directory this script is standing
	# in, so the empty reading is refused here. Left to the build it is
	# `--zig-lib-dir .`, and the compiler's message about a lib_dir says
	# nothing about the `zig env` line that read it wrong.
	[ -n "$std" ] || {
		printf 'bench/instructions.sh: %s env reports no std_dir, so there is no lib directory to build against\n' "$zig" >&2
		exit 2
	}
	lib=$(dirname "$std")
fi

# Median of $runs samples of one binary. The median, not the mean, because the
# first run pays for the page faults on a binary that was just written and the
# rest do not. An even count takes the mean of the two middle samples, since one
# of them alone is not the median: `RUNS=4` on samples 100 200 300 400 answered
# 200, a whole sample below the middle, and that sample lands in
# `instr_per_unit` and in the band check below. The mean is floored rather than
# rounded, because the row is compared in shell integer arithmetic.
#
# A build that fails, a test that no longer exists and a perf that measures
# nothing all used to leave no output, which the row printed as "not built" and
# `--check` counted as a pass: a renamed test or a compile error turned the
# gate green. Each is a broken measurement now, named and non-zero.
measure() {
	filter=$1
	# One build, then the same binary sampled $runs times. Rebuilding per
	# sample does not work: zig sees the inputs are unchanged, skips emitting,
	# and leaves no binary to run.
	rm -f "$bin"
	if ! "$zig" test -fno-strip -OReleaseFast -mcpu=baseline \
		--dep build_options --dep copy -Mroot=src/main.zig -Mbuild_options="$opts" \
		-fno-builtin -Mcopy=src/copy.zig \
		--cache-dir "$root/.zig-cache" --global-cache-dir "$ZIG_GLOBAL_CACHE_DIR" \
		--name test --test-filter "$filter" \
		--zig-lib-dir "$lib" -femit-bin="$bin" >"$work/build.log" 2>&1; then
		printf 'bench/instructions.sh: the test build failed for filter %s\n' "$filter" >&2
		sed -n '1,20p' "$work/build.log" >&2
		return 3
	fi
	[ -x "$bin" ] || {
		printf 'bench/instructions.sh: no test binary was emitted for filter %s\n' "$filter" >&2
		return 3
	}
	# A filter that matches nothing still builds, still runs, and reports the
	# cost of the process and nothing else, so the row looks like a real number
	# and measures an empty binary. `main.test_0` is the reference block: it
	# runs whatever the filter is, so one test means the filter selected none.
	# This is not hypothetical: --test-filter does not reach tests declared in
	# an imported module, so a row naming one reads as a passing measurement of
	# nothing at all.
	if ! "$bin" >"$work/test.log" 2>&1; then
		printf 'bench/instructions.sh: the selected test failed for filter %s\n' "$filter" >&2
		sed -n '1,20p' "$work/test.log" >&2
		return 3
	fi
	matched=$(awk '/^All [0-9]+ tests? passed\./ { v = $2 } END { print v }' "$work/test.log")
	expected=2
	[ "${2:-}" = baseline ] && expected=1
	if [ "$matched" != "$expected" ]; then
		printf 'bench/instructions.sh: filter %s must select %s tests including the reference block, found %s\n' "$filter" "$expected" "${matched:-no count}" >&2
		return 3
	fi
	i=0
	warm_low=
	warm_high=
	samples="$work/samples"
	: >"$samples"
	while [ "$i" -lt "$runs" ]; do
		if ! perf stat -e instructions "$bin" </dev/null >"$work/perf.log" 2>&1; then
			printf 'bench/instructions.sh: perf failed for filter %s\n' "$filter" >&2
			sed -n '1,20p' "$work/perf.log" >&2
			return 3
		fi
		# The count and the share of the run the counter was enabled for, on
		# one line. perf appends `( 49.86% )` to the event's line when the
		# kernel could not schedule the counter for the whole run, and the
		# figure beside it is then an extrapolation from the part it saw
		# rather than what the path retired. Read as a plain count it moves
		# with whatever else the machine was counting, and a gated row
		# compared against a baseline recorded at 100% is then a verdict
		# about the other events rather than about the code.
		counted=$(awk '
			{
				for (i = 1; i < NF; i++) {
					if ($i !~ /^[0-9,]+$/ || $(i + 1) !~ /^instructions/) continue
					count = $i
					gsub(/,/, "", count)
					enabled = ""
					for (j = i + 2; j <= NF; j++) if ($j ~ /^[0-9]+([.][0-9]+)?%$/) enabled = $j
					print count "|" enabled
					exit
				}
			}' "$work/perf.log")
		sample=${counted%%|*}
		enabled=${counted#*|}
		case "$sample" in
		'' | *[!0-9]*)
			printf 'bench/instructions.sh: perf reported no single instruction count for filter %s\n' "$filter" >&2
			sed -n '1,20p' "$work/perf.log" >&2
			return 3
			;;
		esac
		# 99.9 rather than 100: perf rounds the share it prints, and a counter
		# enabled for 99.95% of the run is a count of the run. Below it the
		# figure is scaled, and a scaled count is not comparable to the
		# recorded baseline or to another row.
		if [ -n "$enabled" ]; then
			whole=$(awk -v e="$enabled" 'BEGIN { sub(/%$/, "", e); print (e >= 99.9) ? "yes" : "no" }')
			if [ "$whole" != yes ]; then
				printf 'bench/instructions.sh: the counter was enabled for only %s of the run on filter %s, so perf reported a scaled estimate rather than the instructions the path retired; run it on a machine that can count the whole run\n' \
					"$enabled" "$filter" >&2
				return 3
			fi
		fi
		printf '%s\n' "$sample" >>"$samples"
		# Tracked in run order, before the sort below: the first sample is the
		# one that pays for the page faults on a binary that was just written
		# (see the median below), so it is the warm samples after it that say
		# how far the machine moves a number this script treats as a property
		# of the code. With one sample there is no spread to judge.
		if [ "$i" -gt 0 ]; then
			if [ -z "${warm_low:-}" ] || [ "$sample" -lt "$warm_low" ]; then warm_low=$sample; fi
			if [ -z "${warm_high:-}" ] || [ "$sample" -gt "$warm_high" ]; then warm_high=$sample; fi
		fi
		i=$((i + 1))
	done
	warm_spread=0
	if [ -n "${warm_low:-}" ]; then warm_spread=$((warm_high - warm_low)); fi
	[ -s "$samples" ] || {
		printf 'bench/instructions.sh: perf counted no instructions for filter %s, so the row has no number to compare\n' "$filter" >&2
		return 3
	}
	sort -n -o "$samples" "$samples"
	# The median, and the spread of the warm samples beside it. The median is
	# the row's number; the spread is the noise floor of the machine that took
	# it, which the caller compares against the band the row is judged in. A
	# run whose samples move by as much as the band has no verdict to give,
	# whatever its median says.
	# The even median is taken off the lower middle sample rather than as
	# (a + b) / 2, so the sum never has to be spelled: a pair whose sum
	# passes what an awk double holds exactly loses its low digits to the
	# spelling before the division, and printed back below 2^53 the median
	# reads a count neither sample retired. Counts here stay far under
	# that, but the form that cannot spell the sum is the one that stays
	# right if a row's samples ever reach it.
	median=$(awk '{ v[NR] = $1 } END {
		if (NR % 2) print v[(NR + 1) / 2]
		else print int(v[NR / 2] + (v[NR / 2 + 1] - v[NR / 2]) / 2)
	}' "$samples")
	printf '%s %s\n' "$median" "$warm_spread"
}

# The baseline is meant to select no test: it is the same binary with nothing
# run, which is what every other row is measured net of.
baseline_row=$(measure zzzz_no_such_test baseline) || exit 2
baseline=${baseline_row%% *}
printf '%-36s %14s %14s\n' 'path (mcpu=baseline)' instructions instr_per_unit
printf '%s\n' "--------------------------------------------------------------------------"
printf '%-36s %14s %14s\n' baseline "$baseline" -

# Every row this run measured, so the baseline can be checked the other way
# round as well: a path recorded there that no row here measures is a guard
# that left with the row that carried it. `--check` compares each measured row
# against the file below, and a row dropped from this list took its own guard
# with it while nothing said so: the gate got smaller and stayed green.
: >"$work/measured"

regressed=0
improved=0
while IFS='|' read -r name filter units; do
	[ -n "$name" ] || continue
	value_row=$(measure "$filter") || exit 2
	value=${value_row%% *}
	spread=${value_row#* }
	# A row that retires fewer instructions than the binary that ran no test at
	# all has measured less than process start, so the difference is noise
	# rather than a count of work, and the column has no number to print for
	# it. Dividing it anyway put a negative in a table of instructions per unit
	# and, below, a ratio far outside the band that read as a large
	# improvement. Such a row is reported as unmeasured and the band check has
	# nothing to compare.
	if [ "$value" -ge "$baseline" ]; then
		per=$(((value - baseline) / units))
	else
		per=-
	fi
	# The noise floor, measured rather than assumed: the spread of this row's
	# own repeats, in the same per-unit figure as the band. When the machine
	# moves a row by as much as the band allows, the median says nothing about
	# the code and the row is refused instead of printed: a number a reader
	# trusts out of a run that did not repeat is the verdict this file exists
	# to prevent. With `RUNS=1` there is no repeat to compare, and the row is
	# judged on the one sample the caller asked for.
	if [ "$per" != - ] && [ "$per" -gt 0 ] && [ "$spread" -gt 0 ]; then
		if awk -v s="$spread" -v u="$units" -v per="$per" -v tol="$tolerance" 'BEGIN { exit !(s / u > per * tol / 100) }'; then
			printf 'bench/instructions.sh: row %s repeats by %s instructions over %s units, which is a wider spread than the +/-%s%% band it is judged in (%s per unit): the machine moved the number, so this run has no verdict to give\n' \
				"$name" "$spread" "$units" "$tolerance" "$per" >&2
			exit 2
		fi
	fi
	printf '%-36s %14s %14s\n' "$name" "$value" "$per"
	printf '%s\n' "$name" >>"$work/measured"

	if [ "${1:-}" = --check ]; then
		[ "$per" != - ] || {
			printf 'bench/instructions.sh: no measurement for %s, so its band cannot be checked\n' "$name" >&2
			exit 2
		}
		want=$(awk -F'\t' -v n="$name" '$1 == n { print $2 }' "$root/bench/instructions.baseline") || exit 2
		[ "$want" -gt 0 ] 2>/dev/null || {
			printf 'bench/instructions.sh: no positive baseline for %s\n' "$name" >&2
			exit 2
		}

		# Keep ratios and tolerance arithmetic in awk so a large count
		# or percentage cannot wrap a shell integer.
		direction=$(awk -v per="$per" -v want="$want" -v tol="$tolerance" 'BEGIN {
			ratio = per * 100 / want
			if (ratio > 100 + tol) print "regressed"
			else if (ratio < 100 - tol) print "improved"
		}') || exit 2
		if [ "$direction" = regressed ]; then
			printf '  REGRESSION: %s is %s per unit, baseline %s (band +/-%s%%): fix the code that retired more\n' \
				"$name" "$per" "$want" "$tolerance"
			regressed=1
		elif [ "$direction" = improved ]; then
			printf '  IMPROVED: %s is %s per unit, baseline %s (band +/-%s%%): re-record bench/instructions.baseline\n' \
				"$name" "$per" "$want" "$tolerance"
			improved=1
		fi
	fi
done <"$rows"

# The other direction of the comparison: every path the baseline records has to
# have been measured by a row in this file. A row renamed or deleted outright
# leaves its baseline line matching nothing, and the per-row check inside the
# loop never looks at a name it did not measure, so the guard for that path is
# gone while `--check` still exits 0. Refused rather than warned: a gate that
# silently guards fewer paths than its own record is the fault this file exists
# to catch. The fix is one edit, in the same change: whatever retires a row
# deletes its line here too, and says why in the baseline's header.
if [ "${1:-}" = --check ]; then
	awk -F'\t' '!/^#/ && NF >= 2 && $1 !~ /^[[:space:]]*$/ { print $1 }' \
		"$root/bench/instructions.baseline" >"$work/recorded"
	while IFS= read -r recorded; do
		grep -Fxq -- "$recorded" "$work/measured" && continue
		printf 'bench/instructions.sh: bench/instructions.baseline records %s, and no row here measures it: that path is unguarded, so delete its baseline line in the change that stops measuring it, or name the row that still does\n' \
			"$recorded" >&2
		exit 2
	done <"$work/recorded"
fi

if [ "${regressed:-0}" -ne 0 ]; then
	printf '%s\n' "bench/instructions.sh: a hot path retired more instructions than the baseline records: fix it, or re-record bench/instructions.baseline"
	exit 1
fi
if [ "${improved:-0}" -ne 0 ]; then
	printf '%s\n' "bench/instructions.sh: a hot path retired fewer instructions than the baseline records, so the baseline is stale: re-record it with 'sh bench/instructions.sh' and commit the result"
	exit 1
fi
exit 0
