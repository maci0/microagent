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
# User mode only, spelled in the event. A bare `instructions` counts the kernel
# too wherever `kernel.perf_event_paranoid` is 1 or lower and leaves it out
# wherever it is 2, so one tree passed the gate on one host and failed it on
# another by the cost of the system calls.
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

# A missing compiler must name itself here, not read below as a cache or
# lib-directory failure: `zig env` failing leaves an empty lib reading,
# which the std_dir refusal then blames on the line that never ran, and a
# ZIG pointed at nothing took the same words. The measurement would still
# refuse (exit 2), but the reason it printed pointed at the cache the
# contributor is told to rebuild. Same exit code as every other broken
# measurement, before any row is built.
command -v "$zig" >/dev/null 2>&1 || {
	printf 'bench/instructions.sh: %s is not an executable compiler (ZIG names it, or zig must be on PATH)\n' "$zig" >&2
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

# Exact decimal products for the band checks below, in awk functions over
# the spellings (appended with the check each runs, since mawk runs no
# command-line END after a functions-only `-f` file): neither shell
# `$(( ))` (a signed long that wraps past
# 2^63, which turned a sys.maxsize tolerance's band negative) nor an awk
# double (which cannot spell every integer past 2^53, so per
# 9097271247288401 against want 9007199254740991 at a 1% tolerance read
# ratio 101 and no verdict where the exact cross-product is past the
# band) decides a comparison whose products pass either bound. The
# helpers multiply and add decimal spellings digit by digit and compare
# them by length then digits, so every input spelling the checks admit
# -- a sample count, a recorded baseline, a tolerance up to the largest
# signed spelling -- is compared exactly, with no bound a wider spelling
# could pass.
cat >"$work/bigint.awk" <<'BIGINT'
function norm(s) { while (length(s) > 1 && substr(s, 1, 1) == "0") s = substr(s, 2); return s }
function addstr(a, b,    i, j, carry, t, out) {
	a = norm(a); b = norm(b); i = length(a); j = length(b); carry = 0; out = ""
	while (i > 0 || j > 0 || carry) {
		t = carry + (i > 0 ? substr(a, i, 1) + 0 : 0) + (j > 0 ? substr(b, j, 1) + 0 : 0)
		out = (t % 10) out; carry = int(t / 10); i--; j--
	}
	return out == "" ? "0" : out
}
function mulstr(a, b,    n, la, lb, i, j, da, carry, t, out, s) {
	a = norm(a); b = norm(b)
	if (a == "0" || b == "0") return "0"
	la = length(a); lb = length(b)
	n = la + lb
	for (i = 1; i <= n; i++) out[i] = 0
	for (i = la; i >= 1; i--) {
		da = substr(a, i, 1) + 0; carry = 0
		for (j = lb; j >= 1; j--) {
			t = out[i+j] + da * (substr(b, j, 1) + 0) + carry
			out[i+j] = t % 10; carry = int(t / 10)
		}
		out[i] += carry
	}
	s = ""
	for (i = 1; i <= n; i++) if (out[i] != 0 || s != "") s = s out[i]
	return s == "" ? "0" : s
}
function subdec(a, b,    i, la, lb, da, db, borrow, t, out) {
	a = norm(a); b = norm(b); out = ""; borrow = 0
	la = length(a); lb = length(b)
	for (i = 0; i < la; i++) {
		da = substr(a, la - i, 1) + 0
		db = i < lb ? substr(b, lb - i, 1) + 0 : 0
		t = da - db - borrow
		if (t < 0) { t += 10; borrow = 1 } else borrow = 0
		out = (t % 10) out
	}
	return norm(out)
}
function cmpstr(a, b,    i, la, lb, da, db) {
	a = norm(a); b = norm(b)
	la = length(a); lb = length(b)
	if (la != lb) return la > lb ? 1 : -1
	for (i = 1; i <= la; i++) {
		da = substr(a, i, 1); db = substr(b, i, 1)
		if (da != db) return da > db ? 1 : -1
	}
	return 0
}
BIGINT

export ZIG_GLOBAL_CACHE_DIR="${ZIG_GLOBAL_CACHE_DIR:-$root/.zig-cache/global}"
# Where a full `zig build test` leaves its build_options: zig 0.17 writes
# `.zig-cache/o/<hash>/options.zig`; older caches spell `.zig-cache/c/...`.
# Naming only the old layout made the gate refuse every measurement on a
# current toolchain, while its stand-in fixture in bench/test_scripts.py
# laid the file at the old path and the gate's own check stayed green.
# Search both, newest first (`ls -t` over what find names: `find -printf`
# is GNU-only, and BSD find on macOS refused it), then refuse a
# pick that cannot be the build_options of this tree: its `version` and
# its embedded `config_template` are the two fields build.zig derives from
# build.zig.zon and config.example.toml, and a stale cache entry from an
# older tree is otherwise measured as this tree's work. Two candidates
# matching this tree are one build_options spelled twice; differing ones
# are refused rather than guessed between.
# One find over both directories, so `ls -t` orders across them. The
# script's own arguments are read again below, so they are not replaced.
cache_o=
cache_c=
[ -d "$root/.zig-cache/o" ] && cache_o=$root/.zig-cache/o
[ -d "$root/.zig-cache/c" ] && cache_c=$root/.zig-cache/c
opts_candidates=
if [ -n "$cache_o$cache_c" ]; then
	opts_candidates=$(find ${cache_o:+"$cache_o"} ${cache_c:+"$cache_c"} -maxdepth 2 -name options.zig -type f -exec ls -t {} + 2>/dev/null) || opts_candidates=
fi
# Fingerprint sources build.zig derives the options from. When they are
# present (every real checkout) a candidate must match them; a stand-in
# tree without them falls back to the newest candidate, as before.
want_version=
want_version_raw=
[ -f "$root/build.zig.zon" ] && want_version_raw=$(sed -n -e '/^[[:space:]]*\.version = "\([^"]*\)".*/{' -e 's/^[[:space:]]*\.version = "\([^"]*\)".*/\1/p' -e 'q' -e '}' "$root/build.zig.zon") && want_version=$(printf '%s' "$want_version_raw")
have_fingerprint=0
if [ -n "$want_version" ] && [ -f "$root/config.example.toml" ]; then
	have_fingerprint=1
fi
opts=
opts_seen_version=
opts_seen_template=
while IFS= read -r candidate; do
	[ -n "$candidate" ] || continue
	[ -f "$candidate" ] || continue
	if [ "$have_fingerprint" -eq 0 ]; then
		[ -n "$opts" ] || opts=$candidate
		continue
	fi
	cand_version_raw=$(sed -n -e '/^pub const version: \[\]const u8 = "\([^"]*\)".*/{' -e 's/^pub const version: \[\]const u8 = "\([^"]*\)".*/\1/p' -e 'q' -e '}' "$candidate")
	cand_version=$(printf '%s' "$cand_version_raw")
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
			printf "%s.", line
			exit
		}' "$candidate")
	# The sentinel keeps command substitution from stripping trailing newlines.
	cand_template=${cand_template%.}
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

# Median of the sorted sample spellings in file $1, $2 lines of it, in shell
# integers. The file is sorted with `sort -n` by the caller, so the middle
# spelling or pair is read off in one pass that stores only those two: an
# even count's mean as a + (b - a) / 2 (a <= b, so the difference is
# non-negative and shell division truncates toward zero, which is the floor
# the median has always taken), an odd count's middle spelling printed as
# spelled rather than through a number. A spelling that is not plain decimal
# digits refuses the row instead of spelling a median over it.
# Whether the plain decimal count spelling $1 is past the largest signed
# 64-bit integer the shell arithmetic below (`$(( ))`, `[ -gt ]`) reads
# exactly: a wider spelling wraps in bash and clamps or errors in dash, so
# a median, spread or per-unit figure taken over it would spell a number
# nobody measured. Leading zeros ride aside (the strip `sample_median`
# makes), then length decides, then the equal-length digits compare as
# strings, which is their numeric order.
over_i64max() {
	_ov=$1
	_ov=${_ov#"${_ov%%[!0]*}"}
	_ov=${_ov:-0}
	# because: equal-length digit strings order lexicographically exactly as they order numerically, and a 19-digit count past the signed ceiling is the comparison `-gt` cannot spell
	# shellcheck disable=SC2071,SC3012
	[ "${#_ov}" -gt 19 ] || { [ "${#_ov}" -eq 19 ] && [ "$_ov" \> 9223372036854775807 ]; }
}

sample_median() {
	_median_file=$1
	_median_lines=$2
	_median_lo=
	_median_hi=
	_median_n=0
	_median_odd=$((_median_lines % 2))
	_median_mid=$((_median_lines / 2 + _median_odd))
	_median_hi_at=$((_median_lines / 2 + 1))
	while IFS= read -r _median_line || [ -n "$_median_line" ]; do
		_median_n=$((_median_n + 1))
		case "$_median_line" in
		'' | *[!0-9]*)
			printf 'bench/instructions.sh: a sample spelling %s is not a plain decimal count, so no median can be taken over it\n' "$_median_line" >&2
			return 1
			;;
		esac
		# Normalise leading zeros once: an all-zero spelling rides on the
		# single digit 0 below, and a padded spelling reads decimal in
		# `$(( ))` rather than as octal (the RUNS/TOLERANCE strip above).
		_median_line=${_median_line#"${_median_line%%[!0]*}"}
		_median_line=${_median_line:-0}
		# Position the middle: for an even count the pair is at n/2 and
		# n/2 + 1, for an odd count the single middle at (n + 1) / 2. Both
		# are reached by testing this line's place against the line
		# count, so no other spelling is kept. Parity and middle places are
		# fixed for the call (`_median_odd`, `_median_mid`, `_median_hi_at`
		# above), so they are not recomputed per sample.
		if [ "$_median_odd" -eq 1 ] && [ "$_median_n" -eq "$_median_mid" ]; then
			_median_lo=$_median_line
		fi
		if [ "$_median_odd" -eq 0 ] && [ "$_median_n" -eq "$_median_mid" ]; then
			_median_lo=$_median_line
		fi
		if [ "$_median_odd" -eq 0 ] && [ "$_median_n" -eq "$_median_hi_at" ]; then
			_median_hi=$_median_line
		fi
	done <"$_median_file"
	[ "$_median_n" -eq "$_median_lines" ] && [ -n "$_median_lo" ] || {
		printf 'bench/instructions.sh: %s lines were read where %s samples were counted, so the median would be over a different run than the row measured\n' "$_median_n" "$_median_lines" >&2
		return 1
	}
	if [ "$_median_odd" -eq 1 ]; then
		printf '%s\n' "$_median_lo"
	else
		printf '%s\n' $((_median_lo + (_median_hi - _median_lo) / 2))
	fi
}

# Median of the warm samples of one binary. The median, not the mean, because the
# first run pays for the page faults on a binary that was just written and the
# rest do not -- and with at least three samples the first is dropped from the
# median as well as from the spread below, so the judged figure and its noise
# floor cover the same warm samples: a median taken over the first sample
# while the spread excluded it could pass a row whose cold sample moved the
# verdict past the band the warm spread never saw. With `RUNS=1` or `RUNS=2`
# there is no warm-only median a caller asked for that still has a repeat to
# judge, so all samples are kept and the row is judged as asked. An even count
# takes the mean of the two middle samples, since one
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
	warm_cycle_samples="$work/warm-cycle-samples"
	cycles_ok=1
	: >"$samples"
	: >"$cycle_samples"
	: >"$work/warm-samples"
	: >"$warm_cycle_samples"
	while [ "$i" -lt "$runs" ]; do
		if ! perf stat -e instructions:u,cycles:u "$bin" </dev/null >"$work/perf.log" 2>&1; then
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
		# Past the signed shell integer the median, spread and per-unit
		# figures below are spelled in, a wider count wraps or clamps
		# there and the row would print a number nobody measured: refuse
		# it here, where the spelling is still the one perf printed.
		if over_i64max "$sample"; then
			printf 'bench/instructions.sh: perf reported an instruction count %s past the largest signed 64-bit integer, so no figure can be taken over it for filter %s\n' "$sample" "$filter" >&2
			return 3
		fi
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
		# As for instructions above: a cycles count past the signed shell
		# integer spells no exact median or per-unit figure, and cycles
		# decides nothing beside instructions, so it reads as unusable
		# rather than refusing the row.
		if [ -n "$cycle_sample" ] && over_i64max "$cycle_sample"; then cycles_ok=0; cycle_sample=; fi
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
		# of the code, and they are the samples the median below is taken over
		# when `RUNS` leaves at least two of them (`RUNS` at least 3). With
		# one sample there is no spread to judge, and with two the caller
		# asked for both samples to judge.
		if [ "$i" -gt 0 ]; then
			printf '%s\n' "$sample" >>"$work/warm-samples"
			[ -n "$cycle_sample" ] && printf '%s\n' "$cycle_sample" >>"$warm_cycle_samples"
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
	# The judged samples: warm only when dropping the first still leaves a
	# repeat to judge (`RUNS` at least 3), all samples otherwise. The first
	# sample is the cold one the spread below already excludes (see the
	# tracking in the loop), so excluding it here too makes the median and
	# its noise floor cover the same run. Dropping it by its sorted place
	# would need to know which sorted line the first sample became, so the
	# warm samples are kept in a second file in run order -- the loop writes
	# them there -- and sorted here instead. With one or two samples the
	# caller asked for every sample they get, so the sorted file is judged.
	warm_samples="$work/warm-samples"
	if [ "$runs" -ge 3 ]; then
		sort -n -o "$warm_samples" "$warm_samples"
		sample_lines=$((runs - 1))
		sorted_samples=$warm_samples
	else
		sample_lines=$runs
		sorted_samples=$samples
	fi
	# The median, and the spread of the warm samples beside it. The median is
	# the judged samples' number; the spread is the noise floor of the machine
	# that took it, which the caller compares against the band the row is
	# judged in. A run whose samples move by as much as the band has no verdict
	# to give, whatever its median says.
	# The median is spelled out in shell integers and the even case taken
	# as a + (b - a) / 2, not in an awk double: a double cannot spell every
	# integer past 2^53, so two samples there lose their middle --
	# 9007199254740992 and 9007199254740994 averaged in a double to
	# 9007199254740992, where the mean is 9007199254740993. The shell form
	# keeps every digit either sample spelling holds, and (b - a) cannot
	# grow past either sample, so no sum has to be spelled either.
	median=$(sample_median "$sorted_samples" "$sample_lines") || return 3
	# The cycles median over the same judged samples as the instructions
	# median beside it: the warm samples when the first was dropped from
	# that median, every sample otherwise. Tying its line count to
	# `$sample_lines` while also requiring it to equal `$runs` left it
	# unreachable at any `RUNS` of 3 or more, so the cycles columns
	# printed `-` at the default run count however well perf counted.
	# A warm cycles sample missing on any judged run shortens the warm
	# file, and `sample_median` then refuses the count mismatch and the
	# cycles column stays `-`, as a cycles count that was not taken on
	# every judged sample should.
	cycle_median=-
	if [ "$cycles_ok" -eq 1 ]; then
		if [ "$runs" -ge 3 ]; then
			cycle_sorted=$warm_cycle_samples
			cycle_lines=$((runs - 1))
		else
			cycle_sorted=$cycle_samples
			cycle_lines=$runs
		fi
		if [ -s "$cycle_sorted" ]; then
			sort -n -o "$cycle_sorted" "$cycle_sorted"
			cycle_median=$(sample_median "$cycle_sorted" "$cycle_lines") || cycle_median=-
		fi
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
	# Refuse to judge across toolchains or levels, because the record and
	# the candidate here are not built by the same compiler until the record
	# is re-recorded: the baseline header names the Zig that recorded it, a
	# newer compiler's codegen retires a different count for the same source,
	# and a band verdict printed across that difference reads as a verdict
	# at one level when it is two. Unlike the mode (ReleaseFast, pinned on
	# every build below) or a missing row, nothing the print-only table
	# path says here can keep a cross-level verdict honest, so the gate
	# refuses rather than noting: a note beside a passing band is read as
	# the verdict it decorates. The recorded level is part of the same
	# refusal: a header naming a level other than the shipped baseline
	# records counts no candidate built here (every build pins
	# `-mcpu=baseline`, the shipped level) can be compared against, so
	# naming one is a stale record, not a note. A reading either side
	# fails to give -- a header with no Zig named, a compiler with no
	# version line -- names nothing and the verdict stands as it did.
	# One pass over the small record prints both header facts (toolchain and
	# level) the two `sed | head` pipelines walked it for, first match of
	# each only, as `head` read them: the old pipelines took the first Zig
	# line and the first mcpu line, and a second spelling in a comment
	# beside the header named nothing then either.
	recorded_header=$(awk '
		!zig_done && /Zig [0-9]/ { rest = $0; v = ""; while (match(rest, /Zig [0-9][0-9.]*/)) { v = substr(rest, RSTART + 4, RLENGTH - 4); rest = substr(rest, RSTART + RLENGTH) } print "zig\t" v; zig_done = 1 }
		!mcpu_done && /mcpu=/ { rest = $0; v = ""; while (match(rest, /mcpu=[^ ,.]*/)) { v = substr(rest, RSTART + 5, RLENGTH - 5); rest = substr(rest, RSTART + RLENGTH) } print "mcpu\t" v; mcpu_done = 1 }
	' "$root/bench/instructions.baseline")
	recorded_zig_raw=$(printf '%s\n' "$recorded_header" | sed -n 's/^zig\t//p')
	recorded_zig=$(printf '%s' "$recorded_zig_raw")
	candidate_zig=$("$zig" version 2>/dev/null) || candidate_zig=
	candidate_zig=${candidate_zig%%-*}
	if [ -n "$recorded_zig" ] && [ -n "$candidate_zig" ] && [ "$recorded_zig" != "$candidate_zig" ]; then
		printf 'bench/instructions.sh: bench/instructions.baseline was recorded with Zig %s and this run builds with Zig %s, so rows would be compared across toolchains (the counts are only comparable within one toolchain; re-record the baseline with this compiler)\n' "$recorded_zig" "$candidate_zig" >&2
		exit 2
	fi
	# The header names the CPU level beside the toolchain (`ReleaseFast,
	# mcpu=baseline`): a record taken at any other level counts instructions
	# a shipped binary never retires and faults on where it does retire
	# them, so it gates nothing this script builds. Only the level the
	# builds below pin is comparable; a header naming none is the old
	# record's silence and stands until it is re-recorded with one.
	recorded_mcpu_raw=$(printf '%s\n' "$recorded_header" | sed -n 's/^mcpu\t//p')
	recorded_mcpu=$(printf '%s' "$recorded_mcpu_raw")
	if [ -n "$recorded_mcpu" ] && [ "$recorded_mcpu" != baseline ]; then
		printf 'bench/instructions.sh: bench/instructions.baseline was recorded at -mcpu=%s, not the shipped baseline level this script builds at, so its counts compare against no candidate here; re-record it at mcpu=baseline\n' "$recorded_mcpu" >&2
		exit 2
	fi
fi

regressed=0
improved=0
# The two bigint comparison programs are built once here, not rebuilt per
# row: their text is fixed (every row-varying value arrives by `-v`), so
# the per-row `cat` plus append below was a fork and a file rewrite per
# row for a program that never changes.
spread_program="$work/spread.awk"
cat "$work/bigint.awk" >"$spread_program" || exit 2
printf '%s\n' 'END { print (cmpstr(mulstr(spread, "100"), mulstr(mulstr(per, tol), units)) > 0) }' >>"$spread_program" || exit 2
direction_program="$work/direction.awk"
cat "$work/bigint.awk" >"$direction_program" || exit 2
printf '%s\n' 'END { lo = mulstr(per, "100"); if (cmpstr(lo, mulstr(want, addstr("100", tol))) > 0) print "regressed"; else if (cmpstr(tol, "100") <= 0 && cmpstr(lo, mulstr(want, subdec("100", tol))) < 0) print "improved" }' >>"$direction_program" || exit 2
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
		# spread/units > per*tol/100, cross-multiplied as spread*100 >
		# per*tol*units. Done over the spellings by the bigint helpers
		# above ($work/bigint.awk), not in shell arithmetic or an awk
		# double, either of which a wide spelling passes: shell `$(( ))`
		# is a signed long that wraps, so `per * tolerance * units` with
		# tolerance at sys.maxsize went negative and a spread the band
		# plainly covers read as wider than it, and an awk double cannot
		# spell the products past 2^53 exactly. The spelling form decides
		# each of those at its exact value.
		spread_wide=$(awk -f "$spread_program" -v spread="$spread" -v per="$per" -v tol="$tolerance" -v units="$units" /dev/null) || exit 2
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

		# Keep the band comparison over the spellings by the bigint
		# helpers above ($work/bigint.awk), cross-multiplied so no ratio
		# is formed: regressed is per*100 > want*(100+tol) and improved
		# is per*100 < want*(100-tol) when tol <= 100, and nothing when
		# tol > 100, where 100-tol would go negative and every
		# non-negative per is inside the band on the low side (the
		# `100 - tol` an awk double formed at a sys.maxsize tolerance
		# spelled -9.2e18 and read every row improved). Spellings past
		# either arithmetic's bound -- a recorded baseline, a tolerance
		# at the signed ceiling -- are decided at their exact values.
		direction=$(awk -f "$direction_program" -v per="$per" -v want="$want" -v tol="$tolerance" /dev/null) || exit 2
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
