#!/bin/sh
# Startup latency and first-request cost per harness. Answers "how much of a
# loop's time and tokens is the harness itself?".
#
#   bench/overhead.sh [agent ...]     default: every harness found on PATH
set -u

root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/bench/monotonic.sh"
# shellcheck source=bench/portable.sh
. "$root/bench/portable.sh"
agents=${*:-microagent claude gemini codex crush grok kimi opencode cursor-agent clanker dsh}
prompt="Reply with exactly: pong"
failed=0
named=$#
skipped=0
measured=0

# The tree's own gitignored .scratch/, for the reason bench/run.sh and
# bench/gauntlet.sh build theirs there rather than under ${TMPDIR:-/tmp}: /tmp is
# a tmpfs on most Linux hosts, and a run writes a hyperfine export and an agent
# transcript per harness into it, so the measurement's disk is the host's RAM.
# BENCH_WORK overrides it for a contributor who names a scratch disk.
work_root="${BENCH_WORK:-$root/.scratch/overhead}"
mkdir -p "$work_root" || exit 2

# The work directory of the agent in flight, and the trap that takes it away on
# every way out, including a signal. `bench/instructions.sh` has one for the same
# reason: `rm -rf` on the last line of a loop body is reached only when the body
# runs to its end, so an interrupt or a failed command left one directory per
# agent behind, and the next run started with the pile still there.
#
# The signal traps also stop the child in flight, because a trap that only
# exits waits for a foreground child first: the shell runs the trap after it,
# so an interrupt during the 180s one-shot run (or during hyperfine, or
# during maxrss) deferred until that child finished on its own, and the
# orphaned agent kept running after the script was gone. Every long child
# below is therefore started in the background through `run_limited`
# (bench/limit.py, one process group per run) and joined with `wait`, which
# a signal interrupts; the trap forwards INT to the supervisor, whose own
# INT handling kills the group and reaps it, and the reap here is bounded
# (polling, then KILL) so a supervisor that ignores INT cannot hold the
# trap open either. The probes are bounded too: hyperfine and maxrss each
# get a short deadline, because a `--version` that never returns is an
# unmeasured startup (`-`), not a benchmark hung on that harness forever.
work=
trap '[ -n "$work" ] && rm -rf "$work"' EXIT
trap 'stop_child INT; exit 130' INT
trap 'stop_child TERM; exit 143' TERM

printf '%-14s %10s %10s %10s %10s\n' agent startup_ms peak_kb wall_s tokens
printf '%s\n' "---------------------------------------------------------"

# The host architecture is a fact of the machine, probed once here rather
# than per measured agent below: `uname -m` is a fork+exec per agent for a
# value that cannot change mid-run.
host_arch=$(uname -m 2>/dev/null || echo x86_64)
case "$host_arch" in
amd64) host_arch=x86_64 ;;
arm64) host_arch=aarch64 ;;
esac

for agent in $agents; do
	if ! command -v "$agent" >/dev/null 2>&1; then
		printf '%s: %s is not on PATH, skipping it\n' "$0" "$agent" >&2
		skipped=1
		continue
	fi
	# One work directory per agent, and hyperfine's export inside it: a fixed
	# machine-wide path is written by two runs at once and read by the other,
	# so each row's startup number is the other row's measurement.
	work=$(mktemp -d "$work_root/agent-XXXXXX")
	# A microagent built in another mode times in that mode: its --version
	# names the mode, and a figure without it reads as the shipped mode's.
	# Only microagent's line is read; another harness's version text is its own.
	# A wrong-mode figure fails the run, not only the stderr line: a caller
	# gating on the exit read a Debug startup time as shipped anyway.
	if [ "$agent" = microagent ]; then
		# Redirected to a file, not captured: a substitution runs run_bounded in a
		# subshell whose wait the parent's trap cannot interrupt (the signal waits
		# behind the `--version` for its full 30 s bound and the child is never
		# forwarded the stop), exactly the deferred-trap case the maxrss probe below
		# already avoids by reading its file back.
		run_bounded 30 "$work" "$agent" --version >"$work/version" 2>/dev/null || true
		# Read by the shell itself, as the peak below: the file's last line without
		# a forked cat beside the probe. An empty/unread file leaves mode_line empty,
		# which the badge check below refuses as an unproven mode.
		mode_line=
		{
			IFS= read -r mode_line || mode_line=${mode_line:-}
			# A second line is no longer the one version line either: keep the
			# trailing space trick below defeating a badge on the last line, which
			# reading only the first line would instead silently discard.
			if [ -n "$mode_line" ]; then
				IFS= read -r _extra_line && mode_line="$mode_line "
			fi
		} <"$work/version"
		rm -f "$work/version"
		# One line only: `*" (ReleaseSmall)"` over the whole capture matches
		# a banner whose last line ends in the badge while its version line
		# does not, so a garbled or multi-line --version read as shipped.
		# `microagent --version` is one line (clispec_check pins its exact
		# bytes), so anything carrying a newline is not that line.
		case "$mode_line" in
		*"
"*)
			mode_line="$mode_line "
			;;
		esac
		case "$mode_line" in
		*" (ReleaseSmall)")
			;;
		*)
			# A warning that still measured and exited 0 let a Debug/ReleaseFast
			# figure stand beside shipped ReleaseSmall rows as if it were one
			# (section 3: base and candidate on different levels). Fail this
			# row: no startup, peak or wall number from a non-shipped build
			# is credited, and the named-run refusal below reports it. Only a
			# version line ending in the shipped mode passes: an empty or
			# garbled line is not proof of ReleaseSmall either.
			printf '%s: %s built %s, not ReleaseSmall; rebuild with zig build -Doptimize=ReleaseSmall for a shipped-mode figure\n' "$0" "$agent" "$mode_line" >&2
			printf '%-14s %10s %10s %10s %10s\n' "$agent" - - - -
			failed=1
			measured=1
			rm -rf "$work"
			continue
			;;
		esac
		# The badge names the mode but no CPU level, so a `-Dcpu=native`
		# ReleaseSmall binary badges identically and its wider lanes
		# would time as shipped baseline (build.zig defaults every
		# `-Dtarget=` build to baseline) while faulting on a baseline
		# CPU. On x86_64 the baseline level (SSE2 only) emits no
		# VEX-encoded instruction at all, so any VEX mnemonic
		# (`vmovaps`, `vzeroupper`, ...) or BMI/BMI2 mnemonic
		# (`bzhi`, `mulx`, `rorx`, ...) in the resolved binary is a
		# wider level than it ships at -- the same pattern and refusal
		# bench/harbor.sh and bench/run.sh make. `%ymm`/`%zmm` alone
		# is not enough: an AVX build can keep values in `%xmm` with
		# VEX encoding (128-bit lanes, AVX/FMA/BMI2 features still
		# required to run it), and a YMM-only scan credited such a
		# build to the baseline it faults on. Checked against real
		# `-Dcpu=baseline` and `-Dcpu=haswell` ReleaseSmall
		# disassemblies in harbor.sh: the widened pattern matches
		# nothing in the baseline binary and the VEX mnemonics
		# throughout the haswell one. `tzcnt`/`lzcnt`/`popcnt` are
		# spelled the same at both levels, so neither is matched.
		# objdump or grep absent or another arch leaves the badge check
		# alone, as harbor's scan does, because no scan was attempted
		# on such a machine.
		# objdump or grep absent leaves the badge check alone, as harbor's
		# scan does, because no scan was attempted on such a machine.
		if [ "$host_arch" = x86_64 ] && command -v objdump >/dev/null 2>&1 && command -v grep >/dev/null 2>&1; then
			microagent_binary=$(command -v "$agent" 2>/dev/null || echo "$agent")
			# Streamed through grep rather than written to $work/disasm
			# first: the disassembly of a shipped binary is tens of
			# megabytes written to the scratch disk and read back by a
			# second process, for a scan that only ever asks whether one
			# pattern occurs. bench/harbor.sh scans the same way.
			# objdump's own failure (an unreadable binary) must not read
			# as grep's no-match, though: a scan that could not run also
			# decides nothing about the level, so its exit status is
			# kept beside the stream (in $work/objdump-rc, a few bytes)
			# and a failed scan refuses its row (`level-unscanned`,
			# below), while a scan that ran and found no wider
			# register proves baseline. Absent objdump or grep keeps
			# the badge-only pass, as harbor's scan does: no scan was
			# attempted. grep
			# without -q reads the whole stream, so a match early in a
			# long disassembly cannot SIGPIPE objdump into a spurious
			# failure beside the match; the recorded status decides
			# first, so a %ymm printed before objdump failed reads
			# unscanned, never proven wide. grep's own status is kept
			# the same way: exit 1 is the no-match count of 0, but an
			# exit past 1 is grep failing over a scan that completed,
			# and read as no-match it passed the level unproven in
			# silence -- the empty scan bench/gauntlet.sh refuses.
			level_unscanned=0
			wide=0
			# Bound through run_bounded, like every other long child here: a
			# foreground pipeline is waited on directly, so the INT/TERM trap
			# above is deferred behind the whole disassembly (measured: a
			# TERM took 24.5s to stop a scan that would have run for its
			# own length, and a hung objdump held the run open with no
			# deadline at all) and the trap's stop_child never reaches it.
			# A bounded join is interrupted by the trap instead, which
			# forwards the signal to the supervisor. grep's own output is
			# discarded, so only its exit status -- recovered from the
			# supervisor's below -- decides. The 30s bound is far past a
			# scan of the shipped binary; past it the supervisor's 124
			# reads below as a scan that could not run.
			# because: the pipeline status is grep's, so objdump's own failure is masked without the recorded status beside it
			# shellcheck disable=SC2312
			run_bounded 30 "$work" sh -c '( "$1" -d "$2" 2>/dev/null; echo "$?" >"$3" ) | grep '\''[[:space:]]vzeroupper\|[[:space:]]v[a-z][a-z0-9]*[[:space:]]\|[[:space:]]\(bzhi\|mulx\|rorx\|sarx\|shlx\|shrx\|pdep\|pext\|bextr\|adcx\|adox\)[[:space:]]\|%ymm\|%zmm'\'' >/dev/null 2>&1; echo "$?" >"$4"' sh objdump "$microagent_binary" "$work/objdump-rc" "$work/grep-rc"
			scan_rc=$?
			grep_rc=2
			if [ "$scan_rc" -ne 124 ]; then
				IFS= read -r grep_rc <"$work/grep-rc" 2>/dev/null || grep_rc=${grep_rc:-2}
			fi
			if [ "$grep_rc" -eq 0 ]; then
				wide=1
			elif [ "$grep_rc" -gt 1 ]; then
				level_unscanned=1
			fi
			# Builtin read, not a forked cat (as the peak read below): a
			# missing file leaves objdump_rc at the unscanned default.
			objdump_rc=1
			IFS= read -r objdump_rc <"$work/objdump-rc" 2>/dev/null || objdump_rc=${objdump_rc:-1}
			if [ "$objdump_rc" != 0 ]; then
				level_unscanned=1
			fi
			if [ "$level_unscanned" -eq 0 ] && [ "$wide" -eq 1 ]; then
				printf '%s: %s built %s with YMM/ZMM registers past the baseline CPU level; rebuild with zig build -Doptimize=ReleaseSmall -Dcpu=baseline for a shipped-level figure\n' "$0" "$microagent_binary" "$mode_line" >&2
				printf '%-14s %10s %10s %10s %10s\n' "$agent" - - - -
				failed=1
				measured=1
				rm -rf "$work"
				continue
			fi
			if [ "$level_unscanned" -ne 0 ]; then
				# Attempted but failed: both tools were shown present
				# above, so the level is unproven on a machine that
				# could prove it, and printing the timed figure
				# beside measured rows at exit 0 let a wide build
				# read as shipped baseline. Refuse the row as the
				# wide branch does.
				printf '%s: %s binary could not be scanned for its CPU level (the scan decides nothing: objdump or grep failed); its figure is mode-proven but level-unscanned, not proven baseline, so no figure is printed for it\n' "$0" "$microagent_binary" >&2
				printf '%-14s %10s %10s %10s %10s\n' "$agent" - - - -
				failed=1
				measured=1
				rm -rf "$work"
				continue
			fi
		fi
	fi
	# The mean is read by the key it is written under, not by its column: a
	# field position is only right for one layout, and hyperfine's export is
	# pretty-printed on some releases and a single line on others. Read as a
	# column, the compact form put the command string where the number is and
	# every harness answered 0.0 ms as though it started in no time at all. A
	# key no line carries leaves the column `-`, which is what an unreadable
	# export already is elsewhere in this script.
	# A hyperfine that is not on PATH, or whose export holds no mean, leaves
	# the column `-`: that is an unmeasured startup, not a startup of no
	# time, and the row says so by failing the run below rather than by
	# reading as a fast harness beside measured ones.
	# hyperfine runs 23 invocations of `--version`; 60s bounds a hang in
	# any one of them without costing a slow-but-live startup its number.
	hf_rc=0
	run_bounded 60 "$work" hyperfine -w 3 -r 20 -N --export-json "$work/startup.json" "$agent --version" >/dev/null 2>&1 || hf_rc=$?
	# The mean is read as JSON, under its key in the one result this
	# script asks hyperfine for: a first-`"mean"` text search took a
	# mean an earlier field spelled, or the first of several results
	# when the export held more than the one benchmark asked, and
	# printed each as this harness's startup. A negative or
	# non-finite mean is no measurement either, and `-0` is a negative
	# spelling too. The conversion is done in Decimal, not in an awk
	# double: a double spells every integer only to 2^53, so 0.00015 s
	# read back 0.1 ms instead of the half-up 0.2 ms, and `%.1f` rounds
	# ties to even besides. A mean past 1e15 seconds is no startup any
	# harness ran; refusing it there also refuses the `1e999` spelling
	# without ever materialising an infinite product. Either refusal
	# leaves the column `-` and fails the run below.
	if [ "$hf_rc" -ne 0 ]; then
		startup=-
	else
		startup=$(python3 -c '
import json, sys
from decimal import Decimal, ROUND_HALF_UP, localcontext
try:
    data = json.loads(open(sys.argv[1], encoding="utf-8").read(), parse_float=Decimal, parse_int=Decimal)
except Exception:
    print("-", end="")
    raise SystemExit
results = data.get("results") if isinstance(data, dict) else None
if not isinstance(results, list) or len(results) != 1 or not isinstance(results[0], dict) or "mean" not in results[0]:
    print("-", end="")
    raise SystemExit
mean = results[0]["mean"]
if isinstance(mean, bool) or not isinstance(mean, (int, Decimal)):
    print("-", end="")
    raise SystemExit
try:
    seconds = mean if isinstance(mean, Decimal) else Decimal(mean)
except Exception:
    print("-", end="")
    raise SystemExit
if seconds.is_signed() or not seconds.is_finite() or seconds > Decimal(10) ** 15:
    print("-", end="")
    raise SystemExit
try:
    with localcontext() as ctx:
        # Sized to the spelling: a fixed precision rounds the product
        # before the quantize below, so a mean spelled past it digits
        # (0.0001499... with a hundred 9s) crossed the 0.15 ms tie on
        # that rounding and recorded 0.2 ms for a true 0.149... ms.
        ctx.prec = max(80, len(str(seconds)) + 10)
        ms = (seconds * 1000).quantize(Decimal("0.1"), rounding=ROUND_HALF_UP)
except Exception:
    print("-", end="")
    raise SystemExit
print(ms, end="")
' "$work/startup.json" 2>/dev/null || printf '%s' -)
	fi
	if [ "$startup" = - ]; then
		startup=-
		failed=1
	fi
	# An empty assignment that still exited 0 (hyperfine wrote an empty export
	# and awk matched nothing yet exited 0) is the same unmeasured startup:
	# `-` beside measured rows must fail the run, not only fill the column.
	if [ -z "$startup" ] || [ "$startup" = - ]; then
		startup=-
		failed=1
	fi

	# Peak resident memory of the same `--version`, from bench/maxrss.py: the
	# resident set is what an unattended loop pays for every agent it keeps
	# running, and the number a startup time does not carry.
	# Bounded: maxrss waits for the traced `--version` to exit, so a harness
	# whose --version never returns hung this probe (and the run) with no
	# deadline at all. 30s is far past any real --version; its expiry is
	# the same `-` an ordinary failure already gives.
	# Captured through a file, not a command substitution: a substitution
	# runs run_bounded in a subshell whose own wait the parent's trap
	# cannot interrupt (the signal is delivered to the parent while it
	# waits for the substitution, and the trap is deferred until it
	# returns), so INT during this probe hung until the probe's own
	# deadline. The number is read back from the file afterwards.
	if run_bounded 30 "$work" python3 "$root/bench/maxrss.py" "$agent" --version >"$work/peak" 2>/dev/null; then
		# Read by the shell itself rather than through a forked cat per
		# agent: the file holds one number on one line, which a builtin
		# read takes without a second process beside the probe's own.
		# An empty or unterminated file leaves peak empty (the `-` case
		# below) exactly as the substitution did.
		IFS= read -r peak <"$work/peak" || peak=${peak:-}
	else
		peak=-
		# A `-` is a measurement not taken, not a column a reader may skip
		# over while the run still exits 0 beside measured peaks: macOS has
		# no maxrss (Linux only, see bench/maxrss.py), so every named row
		# would print `-` and a caller gating on the exit would merge it
		# as a completed overhead bench with no peak column at all. Fail
		# the run the way a missing hyperfine mean already does; the row
		# still prints, so the other columns keep their values.
		failed=1
	fi
	if [ -z "$peak" ]; then
		peak=-
		failed=1
	fi
	# A peak that is not a positive count is no measurement either, though
	# maxrss exited 0 printing it: maxrss sums per-group VmHWM marks and
	# refuses a zero total, so what it prints on success is a positive
	# decimal count -- but only the count is checked here, not whether the
	# printer was maxrss at all. A `garbage`, `-5`, `0`, or padded
	# past-2**53-1 spelling read beside measured peaks and exited 0, the
	# empty-startup shape in this column: a regression gate reading the
	# column saw a number where none was taken, or a bound two different
	# peaks would read back as one. Checked on the spelling, leading
	# zeros aside, as counts.counted checks a tokens field and as the
	# tokens column below checks its own; the column then carries the
	# stripped spelling, so the printed peak is the count read.
	case "$peak" in
	'' | - | *[!0-9]*)
		peak=-
		failed=1
		;;
	*)
		# Length first, zeros aside, as counts.counted does: more than
		# sixteen digits after any strip is already refused below, and
		# the strip itself is one awk pass over the digits already in
		# hand rather than the one-zero-at-a-time loop above, whose
		# prefix copy copied the whole remaining spelling per zero --
		# quadratic on a padded total, and the digits are a transcript's.
		# At most sixteen digits the loop is at most fifteen copies of
		# at most sixteen bytes, with no fork beside the probe.
		case ${#peak} in
		0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15 | 16)
			peak_digits=$peak
			# One strip per zero, held in a variable: spelling the
			# expansion in the test twice copied the remaining
			# digits twice more per zero than the assignment did.
			peak_next=${peak_digits#0}
			while [ -n "$peak_next" ] && [ "$peak_next" != "$peak_digits" ]; do
				peak_digits=$peak_next
				peak_next=${peak_digits#0}
			done
			;;
		*)
			# because: the long spelling is one awk pass over the digits already in hand, not a cat of it into a second scan
			peak_digits=$(printf %s "$peak" | awk '{ sub(/^0+/, ""); print ($0 == "" ? "0" : $0) }')
			;;
		esac
		case ${#peak_digits} in
		16)
			if [ "$peak_digits" -gt 9007199254740991 ]; then
				peak=-
				failed=1
			else
				peak=$peak_digits
			fi
			;;
		*[!0-9]*)
			peak=-
			failed=1
			;;
		0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15)
			if [ "$peak_digits" = 0 ]; then
				peak=-
				failed=1
			else
				peak=$peak_digits
			fi
			;;
		*)
			peak=-
			failed=1
			;;
		esac
		;;
	esac

	# The startup column above comes from hyperfine, which has the resolution
	# for a sub-millisecond figure. This clock does not: two back-to-back
	# readings of /proc/uptime differ by 0 ns, because it has 10 ms
	# granularity. It is right for the one-shot wall time below and wrong for
	# anything shorter, which is why nothing short is measured with it.
	if ! start=$(monotonic_ns); then
		printf '%-14s %10s %10s %10s %10s\n' "$agent" "$startup" "$peak" no-clock -
		# No clock measured the one-shot work, so this row decides nothing:
		# count it as failed rather than leaving the run's exit at 0 over a
		# table whose wall column is `no-clock` throughout (the discovery
		# run, which does not set `named`, is the one that used to pass).
		failed=1
		rm -rf "$work"
		continue
	fi

	# The harness's own spelling of a one-shot prompt, so a CLI that needs a
	# subcommand is measured through it instead of through a `-p` it refuses.
	# Splitting the words apart is the point: the name and its subcommand are
	# one command line and the prompt is the last of them. Read on its own line
	# and checked, so an invocation that could not be spelled is a named error
	# rather than a run of the harness's name alone.
	if ! words=$(harness_argv "$agent"); then
		# This harness is on PATH (discovery found it) or was named,
		# so it is a case of this run, not a harness that is simply
		# absent: skipping it silently dropped its row and, when
		# another harness measured, left a discovery run at exit 0
		# over fewer results than cases. Print its startup and peak
		# (the `--version` probes above did run) with no wall figure,
		# and fail the run; `skipped` still refuses a named run with
		# exit 2 below. A harness not on PATH never reaches here.
		printf '%s: %s has no known invocation, so its one-shot prompt was not measured\n' "$0" "$agent" >&2
		printf '%-14s %10s %10s %10s %10s\n' "$agent" "$startup" "$peak" - -
		failed=1
		measured=1
		skipped=1
		rm -rf "$work"
		continue
	fi
	# because: $words is the name and subcommand harness_argv prints, and
	# quoted it arrives as one argument and runs the name alone. Through
	# run_bounded rather than a foreground run_limited, so the INT/TERM
	# trap above can interrupt the join and kill the group at once instead
	# of waiting out the 180s.
	# shellcheck disable=SC2086
	run_bounded 180 "$work" $words "$prompt" >"$work/out" 2>&1
	rc=$?
	# Both ends of the clock are checked, not just the first. An empty reading
	# is not an error awk reports, it reads as a field worth 0, so a second
	# reading that failed divided one raw nanosecond count by a billion and
	# printed that as the run's wall time.
	if ! end=$(monotonic_ns); then
		printf '%-14s %10s %10s %10s %10s\n' "$agent" "$startup" "$peak" no-clock -
		failed=1
		rm -rf "$work"
		continue
	fi
	# A backwards pair (end before start) is no duration: unlike gauntlet.sh,
	# which spells it `-` for review_row.py to null, this row has no null
	# spelling, so a negative wall time printed here beside real ones read as
	# a harness faster than zero. Spell it no-clock, as a failed reading
	# above does, rather than a negative measurement. Subtracted over the
	# decimal spellings, as bench/gauntlet.sh does for the same
	# measurement: an awk double spells every integer only to 2^53, so
	# past about 104 days of uptime a 49,999,999 ns run recorded 0.1 s
	# instead of 0.0 s, and `%.1f` rounds ties to even besides (0.15 s
	# recorded 0.1, not the half-up 0.2 bench/run.sh writes for the same
	# interval). The subtraction and the half-up rounding to tenths are
	# done digit by digit, so no reading is rounded before it is
	# subtracted.
	wall=$(echo "$end $start" | awk '
function strip0(x) { sub(/^0+/, "", x); return x == "" ? "0" : x }
function cmpstr(a, b,   na, nb) { a = a ""; b = b ""; na = length(a); nb = length(b); if (na != nb) return na < nb ? -1 : 1; return a < b ? -1 : (a > b ? 1 : 0) }
function sub_digits(a, b,   i, borrow, da, db, r, out, na, nb) {
	out = ""; borrow = 0
	na = length(a); nb = length(b)
	for (i = 1; i <= na; i++) {
		da = substr(a, na - i + 1, 1) + 0
		db = i <= nb ? substr(b, nb - i + 1, 1) + 0 : 0
		r = da - borrow - db
		if (r < 0) { r += 10; borrow = 1 } else borrow = 0
		out = r out
	}
	return strip0(out)
}
function add1(x,   i, d, c) {
	c = 1
	for (i = length(x); i >= 1 && c; i--) {
		d = substr(x, i, 1) + 1
		if (d == 10) { x = substr(x, 1, i - 1) "0" substr(x, i + 1) } else { x = substr(x, 1, i - 1) d substr(x, i + 1); c = 0 }
	}
	if (c) x = "1" x
	return x
}
{
	e = strip0($1); s = strip0($2)
	if ($1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || cmpstr(e, s) < 0) { printf "no-clock"; exit }
	d = sub_digits(e, s)
	sec = length(d) > 9 ? substr(d, 1, length(d) - 9) : "0"
	rem = length(d) > 9 ? substr(d, length(d) - 8) : ("000000000" substr(d, 1))
	rem = substr("000000000" rem, length("000000000" rem) - 8)
	# Tenths are the first rem digit, rounded half-up on the rest: a
	# remainder of 50000000 or more carries into the tenths digit, and
	# a tenths digit of ten carries into the seconds.
	tenth = substr(rem, 1, 1) + 0
	rest = substr(rem, 2)
	if (rest >= "50000000") {
		tenth += 1
		if (tenth == 10) { sec = add1(sec); tenth = 0 }
	}
	printf "%s.%d", sec, tenth
}')
	# An empty or non-numeric conversion is no duration either: an awk that
	# failed printed nothing, and the blank column beside measured walls
	# read as a completed row while exiting 0 -- the empty-startup and
	# empty-peak shapes above. Spell it no-clock, like a backwards pair.
	case "$wall" in
	'' | *[!0-9.]*)
		wall=no-clock
		;;
	esac
	# A backwards pair decides nothing: the rc / pong checks below only
	# run on a measured row, so without this the row printed `no-clock`
	# beside measured ones and the run still exited 0.
	if [ "$wall" = no-clock ]; then
		failed=1
	fi
	# One pass over the transcript for both questions this row asks of it:
	# the last total_tokens and whether the word pong is in it at all. The
	# pong check used to be a second `grep -q` pass over the same file, as
	# bench/gauntlet.sh's counts were three passes before they were one.
	# Only microagent prints a machine-readable cumulative total.
	# "Pong" is an answer only as a word of its own: a substring match
	# credited `spongebob` and `pongstar` as the answer that prompt
	# asks for, so a harness that did no such work timed as the
	# fastest measured row. Word boundaries are spelled out, since
	# awk's `\m`/`\<` are gawk extensions the other awks lack.
	# Tokens obey the same bound counts.counted holds a shell field
	# to: a spelling past 2**53-1 cannot be spelled back by the JSON
	# readers of these rows, so it reads `-` (the unmeasured spelling)
	# rather than a count two different totals would both read as.
	# Only a usage line's total decides, as bench/run.sh reads it: a
	# bare `"total_tokens"` the model prints after the usage line (a
	# quoted log line) must not outvote the harness's own cumulative
	# line, and a fallback bare match counts only when no usage line
	# exists at all, for harnesses with no usage line to print.
	parsed=$(awk 'BEGIN {
		lo = "abcdefghijklmnopqrstuvwxyz"
		up = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
	}{
		# Cheap reject first: a line with no "pong" splits into one
		# whole-line piece whose only neighbour is itself, so the
		# split and its copy buy nothing there; index() reads the
		# same bytes without building the array.
		if (!found && index($0, "pong")) {
			# Split once, in C, over every "pong" in the line: the
			# pieces between occurrences are the neighbours the
			# boundary check reads (piece k ends where occurrence
			# k begins, piece k+1 starts where it ends), and one
			# split replaces the per-occurrence index+substr scan,
			# which copied the rest of the line on every substring
			# it rejected -- quadratic on one long line carrying
			# many rejected substrings (a verbose transcript
			# is read whole here). An empty piece after an
			# occurrence is the next occurrence itself (its
			# first byte is the letter the check must see) unless
			# it is the last piece, which is end-of-line;
			# an empty piece before one reads as the boundary the
			# rejected-substring advance used to spell, so
			# "pongpong" keeps the answer it had. An empty
			# neighbour is end-of-line, a boundary: index(x, "")
			# is 1, so it must not read as a letter here.
			n = split($0, piece, "pong")
			for (k = 1; k < n && !found; k++) {
				before = piece[k] != "" ? substr(piece[k], length(piece[k]), 1) : ""
				after = piece[k + 1] != "" ? substr(piece[k + 1], 1, 1) : k + 1 == n ? "" : "p"
				if ((before == "" || (index(lo, before) == 0 && index(up, before) == 0 && !(before >= "0" && before <= "9"))) && (after == "" || (index(lo, after) == 0 && index(up, after) == 0 && !(after >= "0" && after <= "9")))) found = 1
			}
		}
		v = ""; u = ($0 ~ /^\{"type":"usage"/)
		# Split on the quote byte instead of rescanning for the
		# key: a field exactly "total_tokens" (never field 1,
		# which no quote precedes) whose next field opens with
		# :digits is a `"total_tokens":NNN` spelling, its digits
		# the value, last one winning as the loop this replaces
		# left it. One C split pass replaces a match+substr copy
		# of the line remainder per spelling on the line, which
		# was quadratic on a long line carrying many of them. A
		# line carrying no `"total_tokens"` spelling splits into
		# quote-delimited pieces the loop below only ever compares
		# against that one field, so index() rejects it whole
		# before the copies of the split; every line it accepts runs
		# the same split and loop as before.
		# The digits must end the number: a `.` or `e` after them
		# is a float or exponent spelling (`1.5`, `1e3`), whose
		# integer part alone read here as a measured count of 1.
		# counts.counted accepts only a plain integer spelling,
		# so only an integer terminator (end, `,`, `}`, `]`, blank)
		# lets the digits count.
		if (index($0, "\"total_tokens\"")) {
			nf = split($0, f, "\"")
			for (i = 2; i < nf; i++) if (f[i] == "total_tokens" && match(f[i + 1], /^:[0-9]+/)) { nxt = substr(f[i + 1], RLENGTH + 1, 1); if (nxt == "" || nxt == "," || nxt == "}" || nxt == "]" || nxt == " " || nxt == "\t") v = substr(f[i + 1], 2, RLENGTH - 1) }
		}
		if (v != "") { if (u) uv = v; av = v }
	} END {
		# The bound below is checked on the spelling, leading
		# zeros aside, so strip them here in the same pass:
		# all-zero spells 0; no spelling at all stays empty.
		t = uv != "" ? uv : av
		u = t
		sub(/^0+/, "", t)
		print (t == "" ? (u == "" ? "" : "0") : t)
		print found + 0
	}' "$work/out" 2>/dev/null) || parsed=''
	{
		IFS= read -r tokens || tokens=''
		IFS= read -r pong_found || pong_found=''
	} <<EOF_PARSED
$parsed
EOF_PARSED
	[ -z "$tokens" ] && tokens=-
	# A tokens spelling past 2**53-1 (or with padding past 16 digits)
	# reads as the unmeasured `-`, never a measured count: the JSON
	# readers of these rows spell integers only to that bound, so two
	# different totals past it would read back as one. Checked on the
	# spelling, leading zeros aside, as bench/counts.py checks it.
	case "$tokens" in
	'' | - | *[!0-9]*)
		tokens=-
		;;
	*)
		# Leading zeros already stripped by the awk pass above:
		# spelled here, one zero at a time, the strip copied
		# the whole remaining spelling per zero -- quadratic
		# on a padded total, and the digits are a transcript's.
		tokens_digits=$tokens
		case ${#tokens_digits} in
		16)
			# Integer `-gt`, not string `>`: the latter is
			# locale-ordered and shellcheck-refused, and a pattern
			# spelling of the bound refuses 9007199254740991 itself
			# beside the spellings past it. The stripped spelling
			# is digits only and at most 16 digits, inside the
			# shell's signed arithmetic.
			if [ "$tokens_digits" -gt 9007199254740991 ]; then
				tokens=-
			else
				tokens=$tokens_digits
			fi
			;;
		*[!0-9]*)
			tokens=-
			;;
		0 | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10 | 11 | 12 | 13 | 14 | 15)
			tokens=$tokens_digits
			;;
		*)
			tokens=-
			;;
		esac
		;;
	esac
	# The prompt asks for exactly "pong" and this row claims a one-shot wall
	# time for answering it. A harness that exits 0 without the word did no
	# such work -- a no-op or a stub that prints nothing reads here as the
	# fastest measured row -- so the row is a measured failure, not a result.
	if [ "$rc" -eq 0 ] && [ "$pong_found" != 1 ]; then
		printf '%s: %s exited 0 without answering the pong prompt, so its wall time below measures no request\n' "$0" "$agent" >&2
		wall="no-answer"
		tokens=-
		failed=1
	fi
	if [ "$rc" -ne 0 ]; then
		wall="fail($rc)"
		tokens=-
		failed=1
	fi
	rm -rf "$work"

	measured=1
	printf '%-14s %10s %10s %10s %10s\n' "$agent" "$startup" "$peak" "$wall" "$tokens"
done
# Named harnesses that were skipped were not measured: a named run with
# nothing measured, or any named harness missing, exits 2 (the refusal code
# bench/instructions.sh uses) rather than the 1 a measured failure gives or
# a silent 0. The default list above is discovery over whatever is on PATH,
# so only a named run is held to it.
if [ "$named" -gt 0 ] && { [ "$skipped" -ne 0 ] || [ "$measured" -eq 0 ]; }; then
	exit 2
fi
# A discovery run that measured nothing is not a completed bench either:
# with no default harness on PATH (or none with a known invocation) every
# agent skipped above, the table held only its header, and the run exited
# 0 over zero measurements -- fewer results than cases, refused whole
# rather than passed. A discovery run whose attempts failed already
# carries `failed`, and keeps that measured-failure exit.
if [ "$measured" -eq 0 ] && [ "$failed" -eq 0 ]; then
	printf '%s: no harness was measured, so this run decides nothing\n' "$0" >&2
	exit 2
fi
exit "$failed"
