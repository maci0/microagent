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
# of it, so what is left is the path rather than process start. Cycles are
# counted beside instructions in the same `perf stat` invocation and printed
# beside them, because an instruction count alone hides the cost of the
# instructions it counts: a candidate retiring fewer, slower instructions
# reads as an improvement in the only column, and the band check below would
# flag it `IMPROVED`. Cycles gate nothing -- they move with load and
# frequency -- but they make that row visible. Where perf reports no usable
# cycles count the columns print `-` and the run says they decide nothing,
# rather than refusing a verdict instructions can still give.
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

# Pinned as bench/portable.sh pins them for the other bench scripts, which
# this one does not source: it sorts its samples below, and a host locale's
# collation would order them differently on two machines measuring the same
# tree. `make` exports the same pair, so a run through it is unchanged.
LC_ALL=C
TZ=UTC
export LC_ALL TZ
: "${SOURCE_DATE_EPOCH:=$(git -C "$(dirname "$0")/.." log -1 --format=%at 2>/dev/null || true)}"
[ -n "${SOURCE_DATE_EPOCH:-}" ] && export SOURCE_DATE_EPOCH || true

# Only the documented spellings may gate: an unknown argument (`--chek`,
# `--check` with a typo after it) fell through every `--check` comparison
# below and printed the table with exit 0, so a gate invoked under a name
# nobody checked read as a pass over rows it never compared. Refused like
# the other broken measurements: the same exit 2, before any row is built.
case "${1:-}" in
'' | --check) ;;
*)
	printf 'bench/instructions.sh: unknown argument %s (want no argument, or --check)\n' "$1" >&2
	exit 2
	;;
esac
if [ "$#" -gt 1 ]; then
	printf 'bench/instructions.sh: unexpected extra argument %s (want no argument, or --check)\n' "$2" >&2
	exit 2
fi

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
# Strip leading zeros before any arithmetic: `$((08))` is "Illegal number"
# in dash and `$((010))` is octal 8, so `TOLERANCE=08` crashed the gate
# mid-run and `TOLERANCE=010` silently judged against an 8% band. The
# `[ -gt ]` checks below parse decimal either way; the `$(( ))` uses do
# not, so the spellings are normalized here, once. An all-zero spelling
# becomes the single digit 0, which the positive check then refuses.
# Parameter expansion, not a `sed` spawn each: this runs at every invocation
# on two short strings, where forking two processes to strip at most a
# handful of zeros costs more than the script's own startup checks around it.
# The shortest-prefix form removes exactly what `s/^0*//` removed.
runs=${runs#"${runs%%[!0]*}"}
tolerance=${tolerance#"${tolerance%%[!0]*}"}
runs=${runs:-0}
tolerance=${tolerance:-0}
[ "$runs" -gt 0 ] 2>/dev/null || {
	echo 'bench/instructions.sh: RUNS must be a positive platform integer' >&2
	exit 2
}
# The tolerance gets the same platform-integer bound `runs` gets from
# `[ -gt ]` above, checked on the spelling: the band arithmetic below
# feeds it to awk, whose double reads a 309-digit spelling as infinity,
# so `100 + tol` and `100 - tol` became `inf`/`-inf` and the check passed
# a row regressed any amount -- a gate silently widened past every
# verdict. RUNS past the bound is already refused as an illegal number;
# past the largest signed 64-bit spelling the tolerance is refused here
# instead, with that spelling itself still admitted, as the maxsize
# case the awk band arithmetic was written for.
if [ "${#tolerance}" -gt 19 ]; then
	echo 'bench/instructions.sh: TOLERANCE must be a platform integer' >&2
	exit 2
fi
if [ "${#tolerance}" -eq 19 ] && [ "$tolerance" != "9223372036854775807" ]; then
	# Past the largest signed 64-bit spelling now, except the spelling
	# itself handled above: against one below it a larger 19-digit value
	# answers true and one past the signed long answers with test's
	# error status, either refusing, while a value at or below it
	# answers false and is admitted.
	[ "$tolerance" -gt 9223372036854775806 ] 2>/dev/null
	if [ "$?" -ne 1 ]; then
		echo 'bench/instructions.sh: TOLERANCE must be a platform integer' >&2
		exit 2
	fi
fi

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
# The tab that separates the recorded baselines' fields, named once: the
# per-row lookup below splits on it for every row, and spelling it with a
# command substitution there spawned a `printf` process per row for a value
# that never changes in a run.
tab=$(printf '\t')
# The newline between the instructions and cycles lines the measure pass
# prints, named once for the same reason: a literal newline splits the two
# lines without a process per sample, and `$'\n'` is not POSIX sh.
nl='
'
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
# Where a full `zig build test` leaves its build_options: zig 0.17 writes
# `.zig-cache/o/<hash>/options.zig`; older caches spell `.zig-cache/c/...`.
# Naming only the old layout made the gate refuse every measurement on a
# current toolchain, while its stand-in fixture in bench/test_scripts.py
# laid the file at the old path and the gate's own check stayed green.
# Search both, newest first (`-printf '%T@ %p'` sorted), then refuse a
# pick that cannot be the build_options of this tree: its `version` and
# its embedded `config_template` are the two fields build.zig derives from
# build.zig.zon and config.example.toml, and a stale cache entry from an
# older tree is otherwise measured as this tree's work. Two candidates
# matching this tree are one build_options spelled twice; differing ones
# are refused rather than guessed between.
opts_candidates=$({
	for cache_dir in "$root/.zig-cache/o" "$root/.zig-cache/c"; do
		[ -d "$cache_dir" ] || continue
		find "$cache_dir" -maxdepth 2 -name options.zig -type f -printf '%T@ %p\n' 2>/dev/null || true
	done
} | sort -rn)
# Fingerprint sources build.zig derives the options from. When they are
# present (every real checkout) a candidate must match them; a stand-in
# tree without them falls back to the newest candidate, as before.
want_version=
[ -f "$root/build.zig.zon" ] && want_version=$(sed -n 's/^[[:space:]]*\.version = "\([^"]*\)".*/\1/p' "$root/build.zig.zon" | head -n 1)
have_fingerprint=0
if [ -n "$want_version" ] && [ -f "$root/config.example.toml" ]; then
	have_fingerprint=1
fi
opts=
opts_seen_version=
opts_seen_template=
while IFS=' ' read -r _mtime candidate; do
	[ -n "$candidate" ] || continue
	[ -f "$candidate" ] || continue
	if [ "$have_fingerprint" -eq 0 ]; then
		[ -n "$opts" ] || opts=$candidate
		continue
	fi
	cand_version=$(sed -n 's/^pub const version: \[\]const u8 = "\([^"]*\)".*/\1/p' "$candidate" | head -n 1)
	[ "$cand_version" = "$want_version" ] || continue
	# The template is embedded as one escaped string literal. Decode it with
	# awk's own escapes (`\n`, `\"`, `\\` are the forms zig emits for this
	# file: ASCII, no tabs) and compare bytes with config.example.toml.
	cand_template=$(awk '
		/^pub const config_template: / {
			line = $0
			sub(/^pub const config_template: \[\]const u8 = "/, "", line)
			sub(/";[[:space:]]*$/, "", line)
			# `\\\\` first, held as \001 (a byte the template cannot carry),
			# so a prose `\n` in the template -- backslash, n -- decodes
			# to those two bytes and not to a newline.
			gsub(/\\\\/, "\001", line)
			gsub(/\\n/, "\n", line)
			gsub(/\\"/, "\"", line)
			gsub(/\001/, "\\", line)
			printf "%s", line
			exit
		}' "$candidate")
	[ -n "$cand_template" ] || continue
	printf '%s' "$cand_template" >"$work/candidate-template"
	cmp -s "$work/candidate-template" "$root/config.example.toml" || continue
	if [ -z "$opts" ]; then
		opts=$candidate
		opts_seen_version=$cand_version
		opts_seen_template=$cand_template
	else
		# A second match for this tree must be the same build_options: same
		# version and same template bytes. Anything else is two different
		# options files claiming to be this tree's, and picking the newest
		# would measure whichever cache entry mtime favoured.
		if [ "$cand_version" != "$opts_seen_version" ] || [ "$cand_template" != "$opts_seen_template" ]; then
			printf 'bench/instructions.sh: two cached options.zig files match this tree but differ (%s and %s), so neither can be picked as the build_options this tree was measured with; run %s\n' "$opts" "$candidate" "'zig build test' once first" >&2
			exit 2
		fi
	fi
done <<EOF
$opts_candidates
EOF
[ -n "$opts" ] || {
	printf '%s\n' "bench/instructions.sh: run 'zig build test' once first (no cached options.zig matches build.zig.zon's version and config.example.toml's template)" >&2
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
	cycle_samples="$work/cycle-samples"
	cycles_ok=1
	: >"$samples"
	: >"$cycle_samples"
	while [ "$i" -lt "$runs" ]; do
		if ! perf stat -e instructions,cycles "$bin" </dev/null >"$work/perf.log" 2>&1; then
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
		# about the other events rather than about the code. Instructions
		# and cycles come from the same log in one pass (each event's first
		# count, as the two scans this replaces took them), so the log is
		# read once per sample instead of twice.
		counted=$(awk '
			{
				for (i = 1; i < NF; i++) {
					if ($i !~ /^[0-9,]+$/) continue
					ev = $(i + 1)
					is_instr = (ev ~ /^instructions/)
					is_cyc = (ev ~ /^cycles/)
					if (!is_instr && !is_cyc) continue
					count = $i
					gsub(/,/, "", count)
					enabled = ""
					for (j = i + 2; j <= NF; j++) {
						f = $j
						sub(/^\(/, "", f)
						sub(/\)$/, "", f)
						if (f ~ /^[0-9]+([.][0-9]+)?%$/) enabled = f
					}
					if (is_instr && !have_i) { have_i = 1; ci = count "|" enabled }
					if (is_cyc && !have_c) { have_c = 1; cc = count "|" enabled }
					if (have_i && have_c) exit
				}
			}
			END { print (have_i ? ci : "|"); print (have_c ? cc : "|") }' "$work/perf.log")
		# Two lines always, instructions first: an absent event is the lone
		# `|`, so its empty sample fails the digit case below exactly as the
		# separate scans' empty strings did, and a cycles-only log cannot be
		# taken for the instructions count.
		instr_line=${counted%%"$nl"*}
		sample=${instr_line%%|*}
		enabled=${instr_line#*|}
		cycles_counted=${counted#*"$nl"}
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
			# Shell comparison, not an awk spawn per sample: strip the one
			# trailing '%' and compare integer tenths (99.9% is 999 tenths),
			# so 99.95 (1000 tenths when rounded by the digit compare below
			# via the first decimal) keeps the same verdict awk gave. The
			# spelling awk reads after `sub` is `99.9`; splitting it here
			# keeps the threshold exact without a process per sample.
			enabled_num=${enabled%\%}
			case "$enabled_num" in
			*.*)
				enabled_int=${enabled_num%%.*}
				enabled_frac=${enabled_num#*.}
				;;
			*)
				enabled_int=$enabled_num
				enabled_frac=0
				;;
			esac
			# Fractional part beyond one digit cannot move the verdict:
			# 99.9x is >= 99.9 for any x, and 99.89x is below only if the
			# first digit is below 9. One digit decides, as the numeric
			# compare in awk did.
			enabled_tenths=${enabled_frac%"${enabled_frac#?}"}
			case "$enabled_tenths" in
			'' | *[!0-9]*) enabled_tenths=0 ;;
			esac
			# Normalise an empty integer part (`.9%` never prints from perf,
			# but an empty word must not become a syntax error below).
			[ -n "$enabled_int" ] || enabled_int=0
			if ! {
				[ "$enabled_int" -gt 99 ] ||
					{ [ "$enabled_int" -eq 99 ] && [ "$enabled_tenths" -ge 9 ]; }
			} 2>/dev/null; then
				printf 'bench/instructions.sh: the counter was enabled for only %s of the run on filter %s, so perf reported a scaled estimate rather than the instructions the path retired; run it on a machine that can count the whole run\n' \
					"$enabled" "$filter" >&2
				return 3
			fi
		fi
		# Cycles beside instructions, same invocation (read above): a scaled
		# or absent cycles count prints `-` below and decides nothing (see
		# the header).
		cycle_sample=${cycles_counted%%|*}
		cycle_enabled=${cycles_counted#*|}
		case "$cycle_sample" in
		'' | *[!0-9]*) cycles_ok=0; cycle_sample= ;;
		esac
		if [ -n "$cycle_enabled" ] && [ -n "$cycle_sample" ]; then
			cn=${cycle_enabled%\%}; ci=${cn%%.*}; cf=0
			case "$cn" in *.*) cf=${cn#*.} ;; esac
			ct=${cf%"${cf#?}"}; case "$ct" in '' | *[!0-9]*) ct=0 ;; esac
			[ -n "$ci" ] || ci=0
			if ! { [ "$ci" -gt 99 ] || { [ "$ci" -eq 99 ] && [ "$ct" -ge 9 ]; }; } 2>/dev/null; then cycles_ok=0; cycle_sample=; fi
		fi
		printf '%s\n' "$sample" >>"$samples"
		[ -n "$cycle_sample" ] && printf '%s\n' "$cycle_sample" >>"$cycle_samples"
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
	# The sample count is already known without a `wc` spawn: the loop appends
	# exactly one line per run, warm samples included, so the line count is
	# the run count whenever the loop completed -- which the non-empty check
	# below has just refused to skip past.
	sample_lines=$runs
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
	cycle_median=-
	cycle_lines=$sample_lines
	if [ "$cycles_ok" -eq 1 ] && [ -s "$cycle_samples" ] && [ "$cycle_lines" -eq "$runs" ]; then
		sort -n -o "$cycle_samples" "$cycle_samples"
		cycle_median=$(awk '{ v[NR] = $1 } END { if (NR % 2) print v[(NR + 1) / 2]; else print int(v[NR / 2] + (v[NR / 2 + 1] - v[NR / 2]) / 2) }' "$cycle_samples")
	fi
	printf '%s %s %s\n' "$median" "$warm_spread" "$cycle_median"
}

# The baseline is meant to select no test: it is the same binary with nothing
# run, which is what every other row is measured net of.
baseline_row=$(measure zzzz_no_such_test baseline) || exit 2
baseline=${baseline_row%% *}
baseline_cycles=${baseline_row##* }
case "$baseline_cycles" in '' | *[!0-9]*) baseline_cycles=- ;; esac
printf '%-36s %14s %14s %14s %14s\n' 'path (ReleaseFast, mcpu=baseline)' instructions instr_per_unit cycles cycles_per_unit
printf '%s\n' "--------------------------------------------------------------------------------------------"
printf '%-36s %14s %14s %14s %14s\n' baseline "$baseline" - "$baseline_cycles" -
# A row whose cycles count is scaled or absent prints `-` while a baseline
# cycles count prints a number: that row's cycles column decided nothing.
# `per-row cycles missing` is set in the row loop below (declared here for
# `set -u`) and the note after the loop covers the case the baseline note
# cannot: no usable baseline cycles is already noted above.
cycles_missing_rows=
if [ "$baseline_cycles" = - ]; then printf '%s\n' "bench/instructions.sh: note: no usable cycles count beside instructions; cycles columns print - and decide nothing" >&2; fi

# Every row this run measured, so the baseline can be checked the other way
# round as well: a path recorded there that no row here measures is a guard
# that left with the row that carried it. `--check` compares each measured row
# against the file below, and a row dropped from this list took its own guard
# with it while nothing said so: the gate got smaller and stayed green.
: >"$work/measured"
# The recorded baselines, read once up front instead of one awk scan of the
# whole file per row: the lookup in the loop is then a table read, and the
# recorded-names pass after the loop reuses the same file. A missing or
# unreadable baseline still fails here, before any row is measured, rather
# than midway through the rows.
if [ "${1:-}" = --check ]; then
	# A line with no tab field separator (a space-separated name and count, a
	# name alone) matched no row below and vanished from the recorded-names
	# check after the loop, so the gate exited 0 over a baseline line it never
	# judged: a guard dropped from the record reads as a guard still kept.
	# Refuse the file whole, naming the line, as the duplicate check below
	# refuses its spelling.
	badline=$(awk -F'\t' '!/^#/ && $0 !~ /^[[:space:]]*$/ && (NF < 2 || $1 ~ /^[[:space:]]*$/) { print NR ": " $0; exit }' \
		"$root/bench/instructions.baseline") || exit 2
	[ -z "$badline" ] || {
		printf 'bench/instructions.sh: bench/instructions.baseline line %s has no tab-separated instructions field, so no row is judged at its value: separate the path and its count with a tab\n' "$badline" >&2
		exit 2
	}
	awk -F'\t' '!/^#/ && NF >= 2 && $1 !~ /^[[:space:]]*$/ { print $1 "\t" $2 }' \
		"$root/bench/instructions.baseline" >"$work/baselines" || exit 2
	# A duplicate name: the lookup below takes the first line, so a second
	# line for the same path was never judged -- its band guard left with
	# no row, err or exit code naming it. Refuse the file whole (fewer
	# results than the record claims, in the record's own spelling): the
	# fix is deleting the duplicate line, keeping the value the row is
	# gated at. Checked before any row is measured so a bad record fails
	# fast, like the unreadable-file case above.
	dup=$(awk -F'\t' '{ if (seen[$1]++) print $1 }' "$work/baselines" || exit 2)
	dup_names=$(printf '%s' "$dup" | tr '\n' ' ') || exit 2
	[ -z "$dup" ] || {
		printf 'bench/instructions.sh: bench/instructions.baseline records %s more than once, and the lookup below judges only the first line: delete the duplicate line(s) so every recorded path is gated at the value it names\n' "$dup_names" >&2
		exit 2
	}
fi

regressed=0
improved=0
while IFS='|' read -r name filter units; do
	[ -n "$name" ] || continue
	value_row=$(measure "$filter") || exit 2
	value=${value_row%% *}
	rest=${value_row#* }; spread=${rest%% *}; cycles=${rest##* }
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
	if [ "$cycles" != - ] && [ "$baseline_cycles" != - ] && [ "$cycles" -ge "$baseline_cycles" ]; then cycles_per=$(((cycles - baseline_cycles) / units)); else cycles_per=-; fi
	# A `-` cycles column beside a usable baseline cycles number: this row's
	# cycles decided nothing (scaled, absent or unreadable on this row's
	# samples, while the baseline row's counted). A row retiring fewer
	# cycles than the baseline also prints `-` per unit with no note needed:
	# its cycles count exists and is printed, only the net is noise. The
	# note after the loop names the row; cycles gate nothing either way.
	if [ "$cycles" = - ] && [ "$baseline_cycles" != - ]; then cycles_missing_rows="$cycles_missing_rows $name"; fi
	# The noise floor, measured rather than assumed: the spread of this row's
	# own repeats, in the same per-unit figure as the band. When the machine
	# moves a row by as much as the band allows, the median says nothing about
	# the code and the row is refused instead of printed: a number a reader
	# trusts out of a run that did not repeat is the verdict this file exists
	# to prevent. With `RUNS=1` there is no repeat to compare, and the row is
	# judged on the one sample the caller asked for.
	if [ "$per" != - ] && [ "$per" -gt 0 ] && [ "$spread" -gt 0 ]; then
		# spread/units > per*tol/100, cross-multiplied. Done in awk, not
		# shell arithmetic: shell `$(( ))` is a signed long that wraps, so
		# `per * tolerance * units` with tolerance at sys.maxsize went
		# negative and a spread the band plainly covers read as wider than
		# it. Awk doubles lose exactness past 2^53 in the same way, but
		# only far past any plausible count here, and only in the last
		# digits -- never the sign, which is what the wrap flipped.
		spread_wide=$(awk -v spread="$spread" -v per="$per" -v tol="$tolerance" -v units="$units" 'BEGIN { print (spread * 100 > per * tol * units) }') || exit 2
		if [ "$spread_wide" = 1 ]; then
			printf 'bench/instructions.sh: row %s repeats by %s instructions over %s units, which is a wider spread than the +/-%s%% band it is judged in (%s per unit): the machine moved the number, so this run has no verdict to give\n' \
				"$name" "$spread" "$units" "$tolerance" "$per" >&2
			exit 2
		fi
	fi
	printf '%-36s %14s %14s %14s %14s\n' "$name" "$value" "$per" "$cycles" "$cycles_per"
	printf '%s\n' "$name" >>"$work/measured"

	if [ "${1:-}" = --check ]; then
		[ "$per" != - ] || {
			printf 'bench/instructions.sh: no measurement for %s, so its band cannot be checked\n' "$name" >&2
			exit 2
		}
		# The baselines table is read once above into `$work/baselines`; this
		# row's entry is a keyed read of that table in the current shell, not
		# a subshell scanning it again for every row. The name is the whole
		# first field, matched exactly, so a row whose name is a prefix of
		# another's cannot take the other's value, and the first exact match
		# wins, as the scan it replaces did.
		want=
		while IFS=$tab read -r baseline_name baseline_value; do
			if [ "$baseline_name" = "$name" ]; then
				want=$baseline_value
				break
			fi
		done <"$work/baselines"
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

if [ -n "$cycles_missing_rows" ]; then
	printf 'bench/instructions.sh: note: no usable cycles count for row(s)%s beside instructions; those rows print - in the cycles columns and their cycles decided nothing (instructions still gated if --check)\n' "$cycles_missing_rows" >&2
fi

# The other direction of the comparison: every path the baseline records has to
# have been measured by a row in this file. A row renamed or deleted outright
# leaves its baseline line matching nothing, and the per-row check inside the
# loop never looks at a name it did not measure, so the guard for that path is
# gone while `--check` still exits 0. Refused rather than warned: a gate that
# silently guards fewer paths than its own record is the fault this file exists
# to catch. The fix is one edit, in the same change: whatever retires a row
# deletes its line here too, and says why in the baseline's header.
if [ "${1:-}" = --check ]; then
	# The names are the first field of the table read once above, so the
	# reverse check needs no second scan of the baseline file.
	cut -f1 "$work/baselines" >"$work/recorded"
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
