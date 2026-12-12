#!/bin/sh
# Usefulness benchmark: run the SAME gauntlet reviews on the SAME repository
# copy with each named agent, and compare what actually landed.
#
#   bench/gauntlet.sh [agent ...]        default: microagent
#
# Measures outcome, not plumbing: reviews passed, files changed, tokens gauntlet
# read from the agent, elapsed time, and whether the patched tree still passes the
# project's own check. Each agent gets a pristine clone, and the working tree is
# diffed afterwards: gauntlet reports "Passed" for a review that landed no diff
# at all, so passes alone would flatter every agent. Set GAUNTLET_VERIFY to the
# project's check (e.g. "zig build test") to record that too.
# The external equivalents (SWE-bench Verified, Terminal-Bench, DeepSWE) are not driven
# from here; they go through the harbor adapter, see integrations/harbor/README.md
# and docs/benchmark.md.
set -u

# The clone is this repository and .gauntlet.log is the whole review: the
# findings, the patches and every file the reviewer read. The default mode is
# 0o666 less the umask, so on the 0o022 a host carries, a run's clone and log
# under .scratch/ land readable by every other account on a shared machine.
# Git records 644 for a non-executable file whatever the umask, so the rows
# appended to the committed results file are unaffected.
umask 077

root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/bench/monotonic.sh"
# shellcheck source=bench/portable.sh
. "$root/bench/portable.sh"
source_repo="${GAUNTLET_REPO:-$root}"
reviews="${GAUNTLET_REVIEWS:-quick}"
max_reviews="${GAUNTLET_MAX_REVIEWS:-3}"
timeout_per_review="${GAUNTLET_TIMEOUT:-8m}"
verify_cmd="${GAUNTLET_VERIFY:-}"
# The whole gauntlet invocation and the verify check run under `run_limited`
# (bench/limit.py), which owns one process group per run: a gauntlet that
# ignores or misses its own `-t` deadline, and a verify command that hangs,
# are both bounded and their groups killed rather than left holding the
# clone and the row. A shell-side trap below covers the waits this script
# does itself (a foreground child defers a trap until it exits, so the
# bounded children are backgrounded and joined with `wait`). `run_limited`
# needs seconds, so the operator's `-t` duration (90s, 8m, 1h, 2d, and
# compounds like 1h30m) is summed here; a value that is not that shape is
# refused rather than guessed at, because a bound guessed wrong either
# kills a healthy run or bounds nothing. The shell bound adds an allowance
# for the verify check and startup: it is a ceiling on the process, not
# the per-review deadline gauntlet keeps.
# Summed in python3, not awk: awk numbers are doubles, so 9007199254740993s
# read back as ...992 and a huge duration printed as 1e+24 -- text the shell
# arithmetic below then refuses (`Illegal number`) or, where the product
# overflows a signed long, silently wraps to a bound of seconds. Every
# consumer here is a signed-long shell integer handed to limit.py, so a
# duration whose parts or running total would overflow one is refused (with
# the 600s allowance the ceiling adds) rather than summed in a double and
# hoped back into an integer.
run_bound_s=$(printf '%s' "$timeout_per_review" | python3 -c '
import re, sys
rest = sys.stdin.read()
total = 0
limit = 9223372036854775807 - 600
while True:
    match = re.match(r"([0-9]+)([smhd])", rest)
    if not match:
        break
    mult = {"s": 1, "m": 60, "h": 3600, "d": 86400}[match.group(2)]
    # Leading zeros aside, a part past the bound in digits alone overflows
    # it whatever the multiplier, so refuse it on the spelling rather than
    # calling int() on a digit string past its conversion limit (4300
    # digits): a timeout of 5000 zeros and an 8 raises ValueError there
    # instead of the clean refusal below.
    digits = match.group(1).lstrip("0") or "0"
    if len(digits) > 19:
        sys.exit(1)
    total = total + int(digits) * mult
    if total > limit:
        sys.exit(1)
    rest = rest[match.end():]
if rest or total <= 0:
    sys.exit(1)
print(total)
') || {
	printf '%s: GAUNTLET_TIMEOUT=%s is not a duration gauntlet accepts (90s, 8m, 1h, 2d), so the shell bound cannot be set\n' "$0" "$timeout_per_review" >&2
	exit 2
}
# Overall ceiling: the per-review bound times how many reviews one
# invocation may run, plus room for the verify check and clone/startup
# work. It only has to be finite and larger than a healthy invocation;
# gauntlet's `-t` remains the deadline a review is measured against.
# The product is checked in python3 for the same reason the sum above is:
# shell arithmetic wraps past its signed long (a bound of
# 4611686018427387904 times 4 reviews read back as 600), and a wrapped
# ceiling bounds nothing. A reviews cap naming no count reads as 1, as it
# did before, and a leading zero is decimal here (`010` is ten reviews, not
# the octal eight `$(( ))` read it as) because python3 parses it that way.
case "$max_reviews" in '' | *[!0-9]*) reviews_cap=1 ;; *) reviews_cap=$max_reviews ;; esac
# A cap with a leading zero and another digit (`08`) is refused by `$(( ))`
# as an octal constant; strip leading zeros so it reads as the decimal count
# the case above validated. A cap of nothing but zeros is one review.
while [ "${reviews_cap#0}" != "$reviews_cap" ] && [ -n "${reviews_cap#0}" ]; do reviews_cap=${reviews_cap#0}; done
[ "$reviews_cap" != 0 ] || reviews_cap=1
max_run_bound_s=$(python3 -c '
import sys
# A reviews cap past the int conversion limit (4300 digits) raises there
# rather than refusing cleanly, so a cap whose digits alone pass the bound
# is refused on its spelling first, leading zeros aside.
reviews_digits = sys.argv[1].lstrip("0") or "0"
if len(reviews_digits) > 19:
    sys.exit(1)
reviews = int(reviews_digits)
total = int(sys.argv[2]) * reviews + 600
if total > 9223372036854775807:
    sys.exit(1)
print(total)
' "$reviews_cap" "$run_bound_s") || {
	printf '%s: GAUNTLET_TIMEOUT=%s times GAUNTLET_MAX_REVIEWS=%s overflows the shell bound, so the ceiling cannot be set\n' "$0" "$timeout_per_review" "$max_reviews" >&2
	exit 2
}
# The trap forwards the signal to the child `run_bounded` is waiting on
# (`child_pid` and `stop_child` come from bench/portable.sh, sourced
# above), because `limit.py` turns INT into a group kill and a bounded
# reap; reaping is bounded (polling, then KILL) so a supervisor that
# ignores INT cannot hold the trap open either.
trap 'stop_child INT; exit 130' INT
trap 'stop_child TERM; exit 143' TERM
# The tree's own gitignored .scratch/, as bench/run.sh and the Makefile's
# `check-reproducible` use it, for the two reasons that tree's comment gives:
# /tmp is a world-writable sticky shared by every account on the machine, so
# two runs on one host collide there, and it is a tmpfs on most Linux hosts, so
# the clone of this repository and its .git are read out of and written back
# to RAM. A review diffs the clone, never this tree, so a clone kept under
# `.scratch/` is invisible to the repository it was made from.
work_root="${GAUNTLET_WORK:-$root/.scratch/gauntlet}"
# Every row of this invocation carries the same `run`, because the file is
# appended to and a second run of this script writes its rows beside the ones
# already there: a reader cannot otherwise tell a re-measurement of an agent
# from a row this run wrote twice. A row with no `run` predates the field.
#
# Naming the run is half of that; `record_run_row` is the other half, and it
# keeps one run to one row per agent, so the group a reader takes is a set of
# measurements rather than a count of how many times each was taken.
# The stamp is UTC (`date -u`), not host-local time: the same instant run in
# different TZ values names the same `run`, and a DST fall-back that repeats a
# local hour cannot make two distinct invocations collide on one name.
run_id="${GAUNTLET_RUN_ID:-$(date -u +%Y%m%dT%H%M%S)-$$}"
command -v python3 >/dev/null 2>&1 || {
	printf '%s\n' 'bench/gauntlet.sh: python3 is required to record JSON rows' >&2
	exit 2
}
# Sourced after the interpreter is confirmed, because `record_run_row` uses it.
# shellcheck source=bench/rows.sh
. "$root/bench/rows.sh"
record_row() {
	row=$(python3 "$(dirname "$0")/review_row.py" "$run_id" "$@") || return 1
	record_run_row "$root/bench/gauntlet-results.jsonl" "$row" agent
}

agents=${*:-microagent}

# The tool that runs the review is named here rather than left to the shell: a
# `gauntlet` that is not on PATH exits 127 into the log, every count below stays
# at its default of zero, and the row lands in gauntlet-results.jsonl as a
# review that ran and found nothing. That is worse than an error, because it is
# indistinguishable from a real zero. Exit 2 is the same code bench/instructions.sh
# uses for a measurement it could not take.
if ! command -v gauntlet >/dev/null 2>&1; then
	printf '%s: gauntlet is not on PATH, so no review below can run and no row is written\n' "$0" >&2
	exit 2
fi

mkdir -p "$work_root" || exit 2
work_root=$(mktemp -d "$work_root/run-XXXXXX") || exit 2
printf '%s: work saved in %s\n' "$0" "$work_root" >&2

# A harness named on the command line that is not on PATH was skipped, not
# passed: the run exits 2 for it below, the same refusal bench/instructions.sh
# gives a row it could not measure, so a missing harness cannot read as a
# completed review and leaves no row a reader could mistake for a zero.
skipped=0
# A verify the project's own check failed is a measured failure, never a
# silent one: the row below records FAILED, but the exit that follows it must
# say a patched tree did not verify, or this script exits 0 over a broken
# diff and a caller gating on it merges one.
any_failed=0
printf '%-40s %6s %6s %7s %8s %8s %8s  %s\n' agent passed failed files wall_s tokens verify rc
printf '%s\n' "-------------------------------------------------------------------------------------------------------"

# The one tree every agent below measures. Read once, before the loop, rather
# than once per agent: the clone and checkout inside the loop already pin
# each agent to this commit, so a HEAD that moved mid-run would otherwise put
# later agents on a different tree and read as a measurement of this one.
head_sha=$(git -C "$source_repo" rev-parse HEAD) || exit 2

# The shipped-binary gate below badges and disassembles the one `microagent`
# on PATH once per agent named: `microagent`, `microagent:stealth/model` and
# a second microagent alias all resolve the same binary, so a run naming the
# same harness five ways had paid the 30 s-bounded --version probe and the
# whole-binary `objdump -d` scan five times for one verdict. The verdict is
# a function of the resolved binary alone, so it is cached against that path
# (and its --version line): a hit re-uses the row verbatim, a different
# binary on PATH re-probes. Ceiling: the cache is keyed on `command -v`'s
# answer only, so a binary replaced at the same path mid-invocation is not
# re-probed (key on size/mtime if that ever matters; a benchmark does not
# rebuild its harness mid-run).
gate_cached_binary=
gate_cached_mode=
gate_cached_verdict=

for agent in $agents; do
	# The harness is the spec's first field: everything after the first colon is
	# the model and provider gauntlet appends. A harness that is not on PATH
	# makes every review below it fail with no diff and no log to read, and
	# records that as a run, so it is named and skipped before the clone.
	harness=${agent%%:*}
	# Resolved once per agent here and carried through the gate below: the
	# PATH check, the cache-key comparison and the gate's three `command -v`
	# calls on one alias each forked a subshell to answer the same question,
	# re-reading PATH for every alias naming the same binary.
	harness_binary=$(command -v "$harness" 2>/dev/null || true)
	if [ -z "$harness_binary" ]; then
		printf '%s: %s is not on PATH, skipping it (make install puts microagent in ~/.local/bin)\n' \
			"$0" "$harness" >&2
		skipped=2
		continue
	fi
	# A microagent built in another mode measures reviews in that mode: its
	# --version names the mode, and a wall/tokens row without it reads as the
	# shipped ReleaseSmall row's. overhead.sh warns and fails the row; here the
	# same: refuse before the clone, record a null row, fail the run. Only
	# microagent's line is read; another harness's version text is its own.
	#
	# The badge names no CPU level, so on x86_64 the resolved binary is
	# also scanned for a wider level than shipped: the baseline level
	# (build.zig's default cpu_model; x86-64 baseline is SSE2 only)
	# emits no VEX-encoded instruction at all, so any VEX mnemonic
	# (`vmovaps`, `vzeroupper`, ...) or BMI/BMI2 mnemonic (`bzhi`,
	# `mulx`, `rorx`, ...) is past it, as harbor.sh/run.sh refuse. A
	# `-Dcpu=native` ReleaseSmall build badges identically, faults on
	# a baseline CPU, and its wider lanes would be credited to the
	# shipped level. `%ymm`/`%zmm` alone is not enough: an AVX build
	# can keep values in `%xmm` with VEX encoding (128-bit lanes,
	# AVX/FMA/BMI2 still required to run it), and a YMM-only scan
	# credited such a build to the baseline it faults on. A pre-AVX
	# level is past baseline too: x86-64-v2 (Nehalem and later) adds
	# SSE4.1/SSE4.2/POPCNT with no VEX encoding at all, so a VEX-only
	# scan credited a `-Dcpu=nehalem` build to the baseline it faults
	# on. Its mnemonics (`popcnt`, `pcmpgtq`, `ptest`, `pblendvb`,
	# `pextrb`, `pinsrd`, `pmovsxbw`, `crc32`, ...) are matched
	# alongside. Checked against real `-Dcpu=baseline`,
	# `-Dcpu=nehalem` and `-Dcpu=haswell` ReleaseSmall
	# disassemblies: the widened pattern matches nothing in the
	# baseline binary, the SSE4.2 mnemonics throughout the nehalem
	# one, and the VEX mnemonics throughout the haswell one.
	# Baseline SSE2 mnemonics never start with `v` (its vector
	# mnemonics are `movaps` &c.), and `tzcnt`/`lzcnt` are spelled
	# the same at both levels (rep bsf/bsr fallbacks), so neither is
	# matched; `popcnt` has no baseline spelling to fall back on, so
	# it is matched. The
	# scan is x86_64-only (`uname -m` naming the host; on x86_64
	# `objdump` absent refuses like harbor.sh/run.sh -- no scan ran,
	# so the badge alone cannot stand for the level), and it resolves
	# the binary `command -v` found, so a script stand-in the tests
	# put on PATH -- a text file objdump cannot read -- is not refused
	# for a level it never claimed. A binary objdump was asked to read
	# and failed on is refused rather than passed on an empty scan:
	# an empty `scan` read as "no wide instruction found" while no
	# disassembly was ever taken, so a `-Dcpu=native` build whose
	# disassembly failed timed as baseline. Only a grep count over a
	# completed disassembly passes.
	# Real binaries are ELF (Linux) and Mach-O (macOS, the other shipped
	# target): a Mach-O build objdump cannot read is refused the same
	# way, not read as a script stand-in. A grep that fails over the
	# completed scan (exit past 1, where 1 is grep's zero-match count
	# of 0) prints no count and is refused the same way, not read as
	# the empty scan that passes below.
	if [ "$harness" = microagent ] && [ -n "$gate_cached_verdict" ] && [ "$gate_cached_binary" = "$harness_binary" ]; then
		# This exact binary was gated earlier in this invocation: re-issue
		# that verdict verbatim (`pass`, or the refusal kind it recorded)
		# instead of re-running the --version probe and the whole-binary
		# objdump scan for every alias naming the same harness.
		case "$gate_cached_verdict" in
		pass) ;;
		*)
			printf '%s\n' "$gate_cached_verdict" >&2
			printf '%-40s %6s %6s %7s %8s %8s %8s  %s\n' "$agent" - - - - - - -
			any_failed=1
			record_row "$agent" null null null null null null null || exit 2
			continue
			;;
		esac
	elif [ "$harness" = microagent ]; then
		# Bounded and captured to a file, not a substitution: a substitution
		# runs the probe in a subshell whose foreground child defers this
		# script's trap until the probe exits, the probe had no bound at
		# all, so a TERM to this script waited forever behind a `--version`
		# that never returns instead of reaching the child -- the shape
		# overhead.sh's probe already avoids by reading its file back.
		run_bounded 30 "$work_root" "$harness" --version >"$work_root/.version-probe" 2>/dev/null || true
		mode_line=
		{
			IFS= read -r mode_line || mode_line=${mode_line:-}
			if [ -n "$mode_line" ]; then
				IFS= read -r _extra_line && mode_line="$mode_line "
			fi
		} <"$work_root/.version-probe"
		rm -f "$work_root/.version-probe"
		# One line only, as overhead.sh: `*" (ReleaseSmall)"` over the whole
		# capture matches a banner whose last line ends in the badge while
		# its version line does not, so a garbled or multi-line --version
		# read as shipped and its wall/tokens row landed beside measured
		# ReleaseSmall rows. `microagent --version` is one line, so
		# anything carrying a newline is not that line.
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
			gate_cached_verdict=$(printf '%s: %s built %s, not ReleaseSmall; rebuild with zig build -Doptimize=ReleaseSmall for a shipped-mode figure\n' "$0" "$harness" "$mode_line")
			gate_cached_binary=$harness_binary; gate_cached_mode=$mode_line
			printf '%s\n' "$gate_cached_verdict" >&2
			printf '%-40s %6s %6s %7s %8s %8s %8s  %s\n' "$agent" - - - - - - -
			any_failed=1
			record_row "$agent" null null null null null null null || exit 2
			continue
			;;
		esac
		host_arch=$(uname -m 2>/dev/null || echo x86_64)
		case "$host_arch" in
		amd64) host_arch=x86_64 ;;
		esac
		if [ "$host_arch" = x86_64 ]; then
			microagent_binary=$harness_binary
			if ! command -v objdump >/dev/null 2>&1; then
				gate_cached_verdict=$(printf '%s: no objdump on PATH, so the CPU level of %s was not checked and no shipped-level figure is recorded; install objdump or rebuild with zig build -Doptimize=ReleaseSmall -Dcpu=baseline\n' "$0" "$microagent_binary")
				gate_cached_binary=$microagent_binary; gate_cached_mode=$mode_line
				printf '%s\n' "$gate_cached_verdict" >&2
				printf '%-40s %6s %6s %7s %8s %8s %8s  %s\n' "$agent" - - - - - - -
				any_failed=1
				record_row "$agent" null null null null null null null || exit 2
				continue
			fi
			scan=''
			scan_failed=0
			if [ -n "$microagent_binary" ] && [ -x "$microagent_binary" ]; then
				# A text script stand-in (the tests' microagent) is not an
				# ELF or Mach-O objdump can read; it never claimed a CPU
				# level, so its failed scan stands alone as before. A real
				# binary (ELF or Mach-O magic) objdump fails on was never
				# scanned, so an empty count cannot pass it as baseline.
				# One process, not `head | od`: `head` forked per boxed
				# harness on top of the objdump fork it gates, and `od`
				# read the same four bytes a second time. `od -N 4`
				# alone caps its own read at the four magic bytes.
				magic=$(od -An -tx1 -N 4 "$microagent_binary" 2>/dev/null || true)
				case "$magic" in
				*'7f 45 4c 46' | *'cf fa ed fe'* | *'ce fa ed fe'* | *'ca fe ba be'* | *'be ba fe ca'*)
					is_binary=1
					;;
				*)
					is_binary=0
					;;
				esac
				# Bound through run_bounded, like the --version probe above
				# and overhead.sh's scan: a foreground objdump is waited on
				# directly, so INT/TERM traps defer behind the whole
				# disassembly and a hung objdump holds the run open with no
				# deadline -- a LEVEL verdict that never arrives must not
				# block the gate forever. 30s is past a scan of the shipped
				# binary; past it (124) a real binary reads unscanned below,
				# a script stand-in's failed/timed-out scan stands alone.
				if run_bounded 30 "$work_root" objdump -d "$microagent_binary" >"$work_root/.ymm-scan" 2>/dev/null; then
					scan_rc=0
					scan=$(grep -c '[[:space:]]vzeroupper\|[[:space:]]v[a-z][a-z0-9]*[[:space:]]\|[[:space:]]\(bzhi\|mulx\|rorx\|sarx\|shlx\|shrx\|pdep\|pext\|bextr\|adcx\|adox\|popcnt\|crc32\|pcmpgtq\|ptest\|pblendvb\|pextrb\|pinsrd\|pmovsxbw\|pmovsxbd\|pmovsxbq\|pmovsxwd\|pmovsxwq\|pmovsxdq\|pmuldq\|pmulld\|pminuw\|pminud\|pmaxuw\|pmaxud\|pminsb\|pminsd\|pmaxsb\|pmaxsd\|roundpd\|roundps\|roundsd\|roundss\|blendpd\|blendps\|blendvpd\|blendvps\|cvtpd2ps\|cvtps2pd\|cvttpd2ps\|cvttps2pd\|cvtdq2pd\|cvtpd2dq\|cvttps2dq\|cvtps2dq\|pextrd\|pextrq\|insertps\|extractps\|movntdqa\|movsldup\|movshdup\|movddup\|haddpd\|haddps\|hsubpd\|hsubps\|addsubpd\|addsubps\|lddqu\|pmovzxbw\|pmovzxbd\|pmovzxbq\|pmovzxwd\|pmovzxwq\|pmovzxdq\|pcmpestri\|pcmpestrm\|pcmpistri\|pcmpistrm\|pshufb\)[[:space:]]\|%ymm\|%zmm' "$work_root/.ymm-scan" 2>/dev/null) || scan_rc=$?
					[ "$scan_rc" -le 1 ] || scan_failed=1
				elif [ "$is_binary" = 1 ]; then
					scan_failed=1
				fi
				rm -f "$work_root/.ymm-scan"
			fi
			if [ "$scan_failed" = 1 ]; then
				gate_cached_verdict=$(printf '%s: %s built %s could not be disassembled, so its wide-level scan decides nothing; rebuild with zig build -Doptimize=ReleaseSmall -Dcpu=baseline for a shipped-level figure\n' "$0" "$microagent_binary" "$mode_line")
				gate_cached_binary=$microagent_binary; gate_cached_mode=$mode_line
				printf '%s\n' "$gate_cached_verdict" >&2
				printf '%-40s %6s %6s %7s %8s %8s %8s  %s\n' "$agent" - - - - - - -
				any_failed=1
				record_row "$agent" null null null null null null null || exit 2
				continue
			fi
			case "$scan" in
			'' | 0) ;;
			*)
				gate_cached_verdict=$(printf '%s: %s built %s with YMM/ZMM registers past the baseline CPU level; rebuild with zig build -Doptimize=ReleaseSmall -Dcpu=baseline for a shipped-level figure\n' "$0" "$microagent_binary" "$mode_line")
				gate_cached_binary=$microagent_binary; gate_cached_mode=$mode_line
				printf '%s\n' "$gate_cached_verdict" >&2
				printf '%-40s %6s %6s %7s %8s %8s %8s  %s\n' "$agent" - - - - - - -
				any_failed=1
				record_row "$agent" null null null null null null null || exit 2
				continue
				;;
			esac
		fi
		gate_cached_binary=$harness_binary; gate_cached_mode=$mode_line; gate_cached_verdict=pass
	fi

	# Agent specs can carry a model ("microagent:stealth/space-bunny-alpha"),
	# which is not a legal directory name.
	dir="$work_root/$(printf '%s' "$agent" | tr '/:@' '___')"
	rm -rf "$dir"
	git clone -q --no-hardlinks "$source_repo" "$dir" || exit 1
	# Checked, not run and ignored. A commit the clone did not fetch leaves the
	# clone on the default branch, and the review below then runs against that
	# tree and records its numbers as if they described this one: the shape of
	# failure this script refuses everywhere else, reached through the one
	# command here that had no answer. `head_sha` was read once above, before
	# the loop, so every agent measures the same tree.
	( cd "$dir" && git checkout -q "$head_sha" ) || {
		printf '%s: the clone has no %s, so the review would run against a different tree and every number below would be wrong\n' \
			"$0" "$head_sha" >&2
		exit 2
	}

	# No clock, no wall time. A review measured off a wall clock would be
	# recorded beside reviews that were not, and the row would look like a
	# review that finished instantly.
	if ! start=$(monotonic_ns); then
		printf '%-40s %6s %6s %7s %8s %8s %8s  %s\n' "$agent" - - - no-clock - - -
		# The review never ran, so its null row measures nothing: a run
		# that exits 0 over it reads as a completed measurement with no
		# wall time, the silent pass a missing harness is refused for.
		# any_failed is the measured-failure exit below; skipped (2) is
		# the stronger refusal and still wins when both hold.
		any_failed=1
		record_row "$agent" null null null null null null null || exit 2
		continue
	fi

	# Bounded by the shell ceiling above, not only by gauntlet's own `-t`:
	# a gauntlet that misses its deadline would otherwise hold this loop
	# (and every agent after it) forever, recording no row at all. The
	# child's stdout still lands in the log the counts below are read
	# from; `run_limited` runs it in the clone, as the subshell did.
	run_bounded "$max_run_bound_s" "$dir" gauntlet -a "$agent" -r "$reviews" \
		--max-reviews "$max_reviews" --once -C "$dir" -t "$timeout_per_review" \
		-y --no-color >"$dir/.gauntlet.log" 2>&1
	rc=$?
	# Both ends of the clock are checked, not just the first. A second reading
	# that fails leaves `end` empty, and the shell arithmetic below reads an
	# empty variable as 0, so the row was written with a wall time derived from
	# the start reading alone rather than one that was refused.
	if ! end=$(monotonic_ns); then
		printf '%-40s %6s %6s %7s %8s %8s %8s  %s\n' "$agent" - - - no-clock - - -
		any_failed=1
		record_row "$agent" null null null null null null null || exit 2
		continue
	fi
	# Subtracted in awk over the decimal spellings, not in awk doubles and
	# not in `$(( ))`: shell arithmetic is only required to be as wide as
	# `long`, so a 32-bit shell wraps a nanosecond reading of a
	# long-uptime host, and an awk double spells every integer only to
	# 2^53, so past about 104 days of uptime each reading was rounded
	# before the subtraction -- a 99,000,000 ns review at 400 days of
	# uptime recorded 0 whole seconds instead of the half-up 0 it should
	# have recorded only by luck, and `%.0f` rounds ties to even besides
	# (2.5 s recorded 2, where bench/run.sh's integer conversion records
	# 3 for the same interval). The subtraction and the half-up rounding
	# are done digit by digit on the spellings, so no reading, however
	# large, is rounded before it is subtracted. A backwards or
	# non-numeric reading is no duration either: `review_row.py` reads a
	# negative whole-second value as absent, so it is recorded that way
	# at the source rather than as a negative `wall_s` beside real
	# durations.
	elapsed=$(echo "$end $start" | awk '
function strip0(x) { sub(/^0+/, "", x); return x == "" ? "0" : x }
function cmpstr(a, b,   na, nb) { a = a ""; b = b ""; na = length(a); nb = length(b); if (na != nb) return na < nb ? -1 : 1; return a < b ? -1 : (a > b ? 1 : 0) }
function substr_digits(a, b,   i, borrow, da, db, r, out) {
	# Requires a >= b (checked by the caller).
	out = ""; borrow = 0
	for (i = 1; i <= length(a); i++) {
		da = substr(a, length(a) - i + 1, 1) + 0
		db = i <= length(b) ? substr(b, length(b) - i + 1, 1) + 0 : 0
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
	if ($1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || cmpstr(e, s) < 0) { printf "-"; exit }
	d = substr_digits(e, s)
	# Whole seconds are all but the last nine digits; the last nine,
	# padded, decide the half-up rounding.
	sec = length(d) > 9 ? substr(d, 1, length(d) - 9) : "0"
	rem = length(d) > 9 ? substr(d, length(d) - 8) : ("000000000" substr(d, 1))
	rem = substr("000000000" rem, length("000000000" rem) - 8)
	if (cmpstr(rem, "5" "00000000") >= 0) sec = add1(sec)
	printf "%s", sec
}')
	# A backwards pair records `wall_s: null` and decides nothing: the row
	# below otherwise landed as a measured review with no duration beside
	# measured ones, and the run exited 0 over it. Same for an empty or
	# non-numeric conversion, which is no reading at all.
	case "$elapsed" in
	'' | - | *[!0-9]*) any_failed=1 ;;
	esac

	# One pass over the log, not three: each awk used to re-read the whole
	# .gauntlet.log (the whole review transcript) to take one field. The
	# END block prints the three last-seen values in order, with the same
	# comma-strip on tokens; an absent field is an empty line, which the
	# case checks below read as `-` exactly as before.
	counts=$(awk '/^  Passed:/ { p = $2 } /^  Failed:/ { f = $2 } /^Tokens:/ { t = $2 } /^Total reviews run:/ { r = $4 } END { gsub(/,/, "", p); gsub(/,/, "", f); gsub(/,/, "", t); gsub(/,/, "", r); print p; print f; print t; print r }' "$dir/.gauntlet.log") || counts=''
	{
		IFS= read -r passed || passed=''
		IFS= read -r failed || failed=''
		IFS= read -r tokens || tokens=''
		IFS= read -r reviews_run || reviews_run=''
	} <<EOF_COUNTS
$counts
EOF_COUNTS
	# The two logs above are this script's, not the review's, and are excluded
	# from the count for that reason. Everything else is staged first, because
	# `git diff HEAD` leaves an untracked file out of the diff entirely: a
	# review whose whole fix is a new file reported zero files changed, and
	# this column is the one that says a review landed something at all.
	if numstat=$(git -C "$dir" --git-dir=.git --work-tree=. add -A -- . ':!.gauntlet.log' ':!.verify.log' &&
		git -C "$dir" --git-dir=.git --work-tree=. diff --cached --numstat); then
		changed=$(printf '%s\n' "$numstat" | awk 'NF { n += 1 } END { print n + 0 }')
	else
		changed=-
	fi
	case "$passed" in '' | *[!0-9]*) passed=- ;; esac
	case "$failed" in '' | *[!0-9]*) failed=- ;; esac
	case "$tokens" in '' | *[!0-9]*) tokens=- ;; esac
	case "$reviews_run" in '' | *[!0-9]*) reviews_run=- ;; esac
	# The JSONL column is a number or null, and `-` is this script's spelling
	# of a harness that reported none. Deciding it here rather than inside a
	# command substitution on the printf line is what makes a substitution that
	# failed say so, instead of reading as a harness that reported no tokens.
	if [ "$tokens" = - ]; then tokens_json=null; else tokens_json=$tokens; fi

	# Fewer results than the review was asked for is no measurement: a log
	# with no Passed/Failed summary (a gauntlet that died before reporting,
	# or one whose spelling changed) read here as passed=null beside real
	# rows and the run exited 0, so a caller gating on the exit merged a
	# review that ran nothing as a completed measurement. The row still
	# lands, with its nulls; the exit is the measured failure. A nonzero
	# gauntlet rc is likewise a failed measurement even when a summary was
	# parsed out of a partial log -- the row already carries `rc`. The zero
	# total is the same shape with both fields present: Passed: 0 and
	# Failed: 0 beside rc=0 read as a completed measurement of no review
	# at all, and a reader grouping the row counted a sample nobody took.
	# The same refusal, by the log's own arithmetic: gauntlet prints
	# "Total reviews run: N" beside Passed/Failed, and a summary whose
	# Passed + Failed does not reach it (or whose N is 0 or absent on a
	# real log) reported fewer results than cases -- a partial or split
	# summary read here as a completed measurement of the reviews it
	# named. A log with no Total line at all is not refused on this arm
	# alone (reviews_run=-): older stand-ins print only Passed/Failed/
	# Tokens, and their three fields still decide above. Only a stated
	# total that disagrees, or states zero, refuses. The sum is compared
	# on spellings (leading zeros aside, length then lexically) rather
	# than shell arithmetic: `$((08))` is an octal error and a count past
	# a signed long wraps, so a padded or huge summary would refuse or
	# pass on spelling instead of value.
	counts_incomplete=0
	case "$reviews_run" in
	-)
		counts_incomplete=0
		;;
	*)
		if [ "$passed" != - ] && [ "$failed" != - ]; then
			# One interpreter for both spellings: normalizing `want`
			# and summing `got` were two `python3 -c` startups (~10 ms
			# each, measured) for three short decimals per agent. The
			# length-then-lexical compare below stays in the shell, so
			# a count past a signed long still decides by spelling,
			# and the sum is refused the same way when either part's
			# digits alone pass the bound, as the ceiling sums above
			# refuse theirs. `got` prints `!` on refusal, never the `-`
			# `want` prints when its own spelling is refused: two `-`
			# spellings comparing equal read a past-bound `want` as a
			# matched sum, and a failed interpreter (the `|| gotwant='-'`
			# below, both reads defaulting to `-`) the same way.
			gotwant=$(python3 -c '
import sys
def norm(s):
    d = s.lstrip("0") or "0"
    if len(d) > 19:
        return None
    return int(d)
a, b, want = norm(sys.argv[1]), norm(sys.argv[2]), norm(sys.argv[3])
if a is None or b is None or want is None or a + b > 9223372036854775807:
    print("!"); print(want if want is not None else "-"); sys.exit(0)
print(a + b); print(want)
' "$passed" "$failed" "$reviews_run" 2>/dev/null) || gotwant='!'
			{
				IFS= read -r got || got='-'
				IFS= read -r want || want='-'
			} <<EOF_GOTWANT
$gotwant
EOF_GOTWANT
			[ "$got" = "$want" ] || counts_incomplete=1
		fi
		;;
	esac
	if [ "$passed" = - ] || [ "$failed" = - ] || [ "$rc" -ne 0 ] ||
		{ [ "$passed" = 0 ] && [ "$failed" = 0 ]; } ||
		[ "$counts_incomplete" -ne 0 ]; then
		any_failed=1
		printf '%s: %s: gauntlet did not report a complete Passed/Failed summary (passed=%s failed=%s rc=%s reviews_run=%s), so this row measures nothing\n' "$0" "$agent" "$passed" "$failed" "$rc" "$reviews_run" >&2
	fi

	# A diff is not the same as a working diff: run the project's own check.
	# Bounded like the review itself: a check that hangs (a test waiting on
	# a lock or a network peer) is a FAILED verify, not a benchmark that
	# never prints its last row. The allowance is the same 600s the shell
	# ceiling reserves for it.
	verify=-
	if [ -n "$verify_cmd" ]; then
		if run_bounded 600 "$dir" sh -c "$verify_cmd" >"$dir/.verify.log" 2>&1; then verify=ok; else verify=FAILED; any_failed=1; fi
	fi

	printf '%-40s %6s %6s %7s %8s %8s %8s  %s\n' "$agent" "$passed" "$failed" "$changed" "$elapsed" "$tokens" "$verify" "$rc"
	record_row "$agent" "$passed" "$failed" "$changed" "$elapsed" "$tokens_json" "$verify" "$rc" || exit 2
done

# Every harness named above ran, or this run says so with the refusal code
# bench/instructions.sh uses for a measurement it could not take. A verify
# failure is the measured failure bench/overhead.sh exits 1 for; the refusal
# above stays the stronger answer when both hold.
if [ "$skipped" -ne 0 ]; then
	exit "$skipped"
fi
exit "$any_failed"
