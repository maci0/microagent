#!/bin/sh
# Harness benchmark: run the same tasks through different agent CLIs and report
# elapsed time, token cost and whether the task's own check passes. Elapsed time
# is monotonic (bench/monotonic.sh), so an NTP step cannot make a run's cost
# negative.
#
#   bench/run.sh [agent ...]        default: microagent
#   bench/run.sh microagent kimi
#
# Results are appended to bench/results.jsonl (one JSON object per run, each
# carrying the `run` that wrote it, so a re-measurement is not a duplicate row)
# and a table is printed. A fresh work directory per (task, agent) keeps runs
# from reading each other's tree.
set -u

# Everything below is one run's account of a tree: the work directory is a
# checkout of the task, and .out/.err hold the harness's whole stdout and
# stderr, so whatever those files hold of the tree is in them. The default mode
# is 0o666 less the umask, so on the 0o022 a host carries, a run's transcript
# under .scratch/ lands readable by every other account on a shared machine.
# Git records 644 for a non-executable file whatever the umask, so the rows
# appended to the committed results file are unaffected.
umask 077

root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/bench/monotonic.sh"
# shellcheck source=bench/portable.sh
. "$root/bench/portable.sh"
# shellcheck source=bench/rows.sh
. "$root/bench/rows.sh"
tasks_dir="$root/bench/tasks"
# The tree's own gitignored .scratch/, for the reason the Makefile builds
# `check-reproducible` there rather than under ${TMPDIR:-/tmp}: /tmp is a
# tmpfs on most Linux hosts, and a run writes a whole task tree per
# (task, agent), with the harness's build products beside it, so the
# measurement's disk is the host's RAM. It is inside the tree rather than
# beside it so `rm -rf` in a harness leaves nothing to sweep up by hand, and
# it is still the tree's, not a path two accounts on a shared machine share.
# BENCH_WORK overrides it for a contributor who names a scratch disk.
work_root="${BENCH_WORK:-$root/.scratch/bench}"
mkdir -p "$work_root" || exit 2
work_root=$(mktemp -d "$work_root/run-XXXXXX") || exit 2
printf '%s: work saved in %s\n' "$0" "$work_root" >&2
# The INT/TERM traps forward to the child `run_bounded` is waiting on
# (`child_pid`/`stop_child` come from bench/portable.sh), as gauntlet.sh and
# overhead.sh already do: a foreground `run_limited` defers the trap until it
# returns at its deadline (600s by default), and a TERM to the shell alone
# leaves limit.py's supervisor and the agent it runs orphaned, still writing
# the task tree after this script has exited. Backgrounding the bounded
# joins below is what lets the trap interrupt the wait at once.
trap 'stop_child INT; exit 130' INT
trap 'stop_child TERM; exit 143' TERM
results="$root/bench/results.jsonl"
timeout_s="${BENCH_TIMEOUT:-600}"
# BENCH_TIMEOUT goes to limit.py, which refuses anything but a positive
# integer ceiling: validate here, before any task runs, so a typo (`0`,
# `1.5`, `abc`) exits 2 unsolved instead of recording every task as an agent
# failure under a deadline no agent ever ran against. Leading zeros are
# fine; stripping them makes the zero test exact however it was spelled.
case "$timeout_s" in
''|*[!0-9]*)
	printf '%s\n' "bench/run.sh: BENCH_TIMEOUT must be a positive integer number of seconds, got '$timeout_s'" >&2
	exit 2
	;;
esac
while [ "${timeout_s#0}" != "$timeout_s" ]; do timeout_s="${timeout_s#0}"; done
[ -n "$timeout_s" ] || {
	printf '%s\n' "bench/run.sh: BENCH_TIMEOUT must be a positive number of seconds, got '0'" >&2
	exit 2
}
# Past the largest count limit.py can be handed the same spelling is
# refused per task instead, and every task would be recorded as an agent
# failure under a deadline no agent ran against -- the outcome the check
# above exists to keep out of the rows. The bound is compared on the
# spelling, leading zeros aside, as scripts/sbom.sh compares its epoch.
# because: equal-length digit strings compare lexically exactly as they compare numerically, and POSIX test has no string-greater form shellcheck admits
# shellcheck disable=SC2071,SC3012
if [ "${#timeout_s}" -gt 19 ] || { [ "${#timeout_s}" -eq 19 ] && [ "$timeout_s" '>' "9223372036854775807" ]; }; then
	printf '%s\n' "bench/run.sh: BENCH_TIMEOUT must be a positive integer number of seconds, got '$timeout_s'" >&2
	exit 2
fi
# Every row of this invocation carries the same `run`, because the file is
# appended to and a re-run of the same script writes rows beside the ones it
# wrote before: a second row for one (agent, task) is a re-measurement nobody
# can tell from a row this run wrote twice. The reader groups by `run` and
# takes the rows of one invocation; a row with no `run` is from before this
# field existed and reads as a run of its own.
#
# Naming the run is half of that; `record_run_row` is the other half, and it
# keeps one run to one row per (agent, task), so the group a reader takes is a
# set of measurements rather than a count of how many times each was taken.
# The stamp is UTC (`date -u`), not host-local time: the same instant run in
# different TZ values names the same `run`, and a DST fall-back that repeats a
# local hour cannot make two distinct invocations collide on one name.
run_id="${BENCH_RUN_ID:-$(date -u +%Y%m%dT%H%M%S)-$$}"

# Keep row strings escaped and numeric columns typed, including error rows, and
# write the row once per (run, agent, task): `bench/rows.sh` says why a repeat
# is skipped rather than appended.
record_row() {
	row=$(python3 "$root/bench/row.py" "$run_id" "$@") || return 1
	record_run_row "$results" "$row" agent task
}

agents=${*:-microagent}

# argvFor AGENT -> prints the command line to run, with the prompt left to the
# shell that runs it: the inner shell reads PROMPT from the environment, so the
# expansion is escaped here and quoted there.
argv_for() {
	words=$(harness_argv "$1") || return 1
	printf '%s "%s"' "$words" "\$PROMPT"
}

# A harness named on the command line that is not on PATH was skipped, not
# passed: the run exits 2 for it below, the same refusal bench/instructions.sh
# gives a row it could not measure, so a missing harness cannot read as a
# completed benchmark. A harness with no row is also not the same as a row
# reporting fail: results readers group by run and would never see it was asked for.
skipped=0
# No task is not a run of no tasks: with an empty tasks directory the glob
# below stays literal, the loop runs once against a task named `*`, its
# setup fails, and the invocation exits 0 over a bogus setup-error row for a
# case nobody defined. Refuse before the loop, as a missing harness is
# refused, so an empty task set cannot read as a completed benchmark.
found_task=0
for task_dir in "$tasks_dir"/*; do
	[ -d "$task_dir" ] || continue
	found_task=1
	break
done
if [ "$found_task" -eq 0 ]; then
	printf '%s: no task in %s, so there is nothing to measure and no row is written\n' \
		"$0" "$tasks_dir" >&2
	exit 2
fi
printf '%-10s %-14s %8s %10s %8s  %s\n' agent task wall_s tokens lines result
printf '%s\n' "--------------------------------------------------------------------------"

for agent in $agents; do
	# A harness that is not on PATH is not measured, it is failed: the task runs
	# against an empty tree and every row reads fail(rc=127), appended to a
	# committed results file. Skipped here, before the work directory is made,
	# so the run says which harness is missing and writes no row for it.
	if ! command -v "$agent" >/dev/null 2>&1; then
		printf '%s: %s is not on PATH, skipping it (make bench builds microagent into zig-out/bin)\n' \
			"$0" "$agent" >&2
		skipped=2
		continue
	fi
	# A microagent built in another mode measures tasks in that mode: its
	# --version names the mode, and a wall/tokens row without it reads as the
	# shipped ReleaseSmall row's. overhead.sh and gauntlet.sh refuse the same
	# figure; this script records rows a reader groups as shipped, so it
	# refuses before any task runs and writes no row. Only microagent's line
	# is read; another harness's version text is its own.
	if [ "$agent" = microagent ]; then
		# Bounded and captured to a file, not a command substitution: a
		# substitution's trap is deferred behind the probe until it returns,
		# so a TERM waited out an unbounded `--version` (a hanging binary
		# never returned at all) and never reached the child -- the same
		# deferred-trap case overhead.sh's version probe already avoids.
		: >"$work_root/version"
		run_bounded 30 "$work_root" microagent --version >"$work_root/version" 2>/dev/null || true
		mode_line=$(cat "$work_root/version" 2>/dev/null || true)
		# One line only, as overhead.sh guards the same read: `*" (ReleaseSmall)"`
		# over the whole capture matches a banner whose last line ends in the
		# badge while its version line does not, so a garbled or multi-line
		# --version read as shipped. `microagent --version` is one line
		# (clispec_check pins its exact bytes), so anything carrying a
		# newline is not that line.
		case "$mode_line" in
		*"
"*)
			printf '%s: %s built %s, not the one-line ReleaseSmall version; rebuild with zig build -Doptimize=ReleaseSmall for a shipped-mode figure\n' "$0" "$agent" "$mode_line" >&2
			skipped=2
			continue
			;;
		esac
		case "$mode_line" in
		*" (ReleaseSmall)")
			;;
		*)
			printf '%s: %s built %s, not ReleaseSmall; rebuild with zig build -Doptimize=ReleaseSmall for a shipped-mode figure\n' "$0" "$agent" "$mode_line" >&2
			skipped=2
			continue
			;;
		esac
		# The mode badge names no CPU level: a `-Dcpu=native` ReleaseSmall
		# binary badges identically and its wider lanes would be credited
		# to the shipped baseline (`build.zig` defaults every `-Dtarget=`
		# build to baseline) while faulting on a baseline CPU. On x86_64
		# the baseline level (SSE2 only) emits no VEX-encoded instruction
		# at all, so any VEX mnemonic (`vmovaps`, `vzeroupper`, ...) or
		# BMI/BMI2 mnemonic (`bzhi`, `mulx`, `rorx`, ...) in the binary
		# is a wider level than it ships at -- the same pattern and refusal
		# harbor.sh makes before scoring. `%ymm`/`%zmm` alone is not
		# enough: an AVX build can keep values in `%xmm` with VEX encoding
		# (128-bit lanes, AVX/FMA/BMI2 features still required to run it),
		# and a YMM-only scan credited such a build to the baseline it
		# faults on. Checked against real `-Dcpu=baseline` and
		# `-Dcpu=haswell` ReleaseSmall disassemblies: the widened pattern
		# matches nothing in the baseline binary and the VEX mnemonics
		# throughout the haswell one. Baseline SSE2 mnemonics never start
		# with `v` (its vector mnemonics are `movaps` &c.), and
		# `tzcnt`/`lzcnt`/`popcnt` are spelled the same at both levels, so
		# neither is matched. `objdump` absent or another arch leaves
		# the mode check to stand alone, as there. A disassembly that
		# failed to run is not that absence: piped into grep, its failure
		# read as grep's no-match, so a broken objdump beside a wide
		# binary measured and recorded rows as shipped baseline.
		#
		# Streamed through grep rather than written to a file first, as
		# overhead.sh scans the same way: a shipped binary's disassembly
		# is tens of megabytes written to the scratch disk and read back
		# by a second process, for a scan that only asks whether one
		# pattern occurs. objdump's own exit status is kept beside the
		# stream (in a few-bytes rc file) so its failure still decides
		# the branch, and grep without -q reads the whole stream, so a
		# match early in a long disassembly cannot SIGPIPE objdump into
		# a spurious failure beside the match that reads as unscanned;
		# the recorded status is read first, so a wide mnemonic printed before
		# objdump failed reads unscanned, never proven wide.
		host_arch=$(uname -m 2>/dev/null || echo x86_64)
		case "$host_arch" in
		amd64) host_arch=x86_64 ;;
		arm64) host_arch=aarch64 ;;
		esac
		if [ "$host_arch" = x86_64 ] && command -v objdump >/dev/null 2>&1; then
			microagent_binary=$(command -v microagent)
			# because: the pipeline status is grep's, so objdump's own failure is masked without the recorded status beside it
			# shellcheck disable=SC2312
			# Bound through `run_bounded`, like overhead.sh's scan: a foreground
			# pipeline's trap is deferred until the scan ends, so a TERM during
			# a hung objdump waited out the whole disassembly and reached no
			# child. The statuses ride in files: the inner pipeline's own
			# exits, not the bounded join's, decide wide/unscanned below, and
			# a scan killed at the bound writes neither, so objdump-rc reads
			# as the failure it is (the `|| printf '1'` below) and grep-rc as
			# an error past 1.
			run_bounded 30 "$work_root" sh -c '( "$1" -d "$2" 2>/dev/null; echo "$?" >"$3" ) | grep '\''[[:space:]]vzeroupper\|[[:space:]]v[a-z][a-z0-9]*[[:space:]]\|[[:space:]]\(bzhi\|mulx\|rorx\|sarx\|shlx\|shrx\|pdep\|pext\|bextr\|adcx\|adox\)[[:space:]]\|%ymm\|%zmm'\'' >/dev/null 2>&1; echo "$?" >"$4"' sh objdump "$microagent_binary" "$work_root/objdump-rc" "$work_root/grep-rc" >/dev/null 2>&1 || true
			grep_rc=$(cat "$work_root/grep-rc" 2>/dev/null || printf '2')
			if [ "$grep_rc" -eq 0 ]; then
				wide=1
			else
				wide=0
			fi
			objdump_rc=$(cat "$work_root/objdump-rc" 2>/dev/null || printf '1')
			if [ "$objdump_rc" != 0 ]; then
				printf '%s: objdump could not disassemble %s, so its CPU level was not checked and no shipped-level figure is recorded\n' "$0" "$microagent_binary" >&2
				skipped=2
				continue
			fi
			# The scan's own status is held, not tested in the `if` alone:
			# grep exits 1 on no match and 2 on an error, and only the
			# first is a clean scan. Testing the grep in the branch read
			# an error as "no wide instruction found", so a wide binary measured
			# beside shipped rows on the mode badge alone -- the same
			# false clean scan the objdump status above was split out to
			# refuse. An error refuses the same way.
			if [ "$grep_rc" -gt 1 ]; then
				printf '%s: grep could not scan %s for wide-level instructions, so its CPU level was not checked and no shipped-level figure is recorded\n' "$0" "$microagent_binary" >&2
				skipped=2
				continue
			fi
			if [ "$wide" -eq 1 ]; then
				printf '%s: %s built %s with YMM/ZMM registers past the baseline CPU level; rebuild with zig build -Doptimize=ReleaseSmall -Dcpu=baseline for a shipped-level figure\n' "$0" "$microagent_binary" "$mode_line" >&2
				skipped=2
				continue
			fi
		fi
	fi
	# The agent's command line does not depend on the task: `harness_argv`
	# is a pure table read per agent name, so spelling it once here replaces
	# a fork per task. The per-task check below keeps its own failure path
	# (an argv-error row per task), so a failed spelling still records one
	# row per task exactly as before; only the repeated successes collapse.
	agent_cmd=$(argv_for "$agent") && agent_cmd_ok=1 || agent_cmd_ok=0
	for task_dir in "$tasks_dir"/*; do
		# Only a directory is a case: a stray file in tasks/ sorted into the
		# loop ran its (missing) setup.sh, wrote a setup-error row for a
		# case nobody defined, and inflated the row count a reader groups.
		# The found_task scan above already counts directories only.
		[ -d "$task_dir" ] || continue
		# `${var##*/}` spans the same name in the shell rather than by a
		# basename fork per task.
		task=${task_dir##*/}
		work="$work_root/$task/$agent"
		rm -rf "$work"
		mkdir -p "$work"
		# A setup that fails, on the first run or on any later one, leaves a
		# tree the task never defined. Running the agent against it and
		# recording the outcome would charge the agent for a broken task
		# setup, and append that as a real measurement to results.jsonl, so
		# the row is written as an error instead.
		if ! ( cd "$work" && sh "$task_dir/setup.sh" ) >"$work_root/$task.setup.log" 2>&1; then
			printf '%-10s %-14s %8s %10s %8s  %s\n' "$agent" "$task" - - - setup-error
			record_row "$agent" "$task" null null "n/a" "setup-error" || exit 2
			continue
		fi
		if ! ( cd "$work" && git init -q && git add -A && git -c user.email=b@b -c user.name=b commit -qm base ) >/dev/null 2>&1; then
			printf '%-10s %-14s %8s %10s %8s  %s\n' "$agent" "$task" - - - commit-error
			record_row "$agent" "$task" null null "n/a" "commit-error" || exit 2
			continue
		fi

		# A prompt the task does not define is not an empty prompt: `cat`
		# failing here left PROMPT empty, the agent ran on nothing, and a
		# tree that passes the check the task never posed was recorded as
		# a measured pass with a wall time and a token count. Written as
		# an error row and skipped, exactly as a failed setup is, because
		# the run measured a tree the task never defined. An empty or
		# whitespace-only prompt.txt is the same absence spelled so a
		# `cat` that succeeds: the agent would run on nothing and the
		# check would read a tree nobody was asked to change, so it is
		# refused the same way rather than measured.
		if ! prompt=$(cat "$task_dir/prompt.txt"); then
			printf '%-10s %-14s %8s %10s %8s  %s\n' "$agent" "$task" - - - prompt-error
			record_row "$agent" "$task" null null "n/a" "prompt-error" || exit 2
			continue
		fi
		case "$prompt" in
		*[![:space:]]*)
			;;
		*)
			printf '%-10s %-14s %8s %10s %8s  %s\n' "$agent" "$task" - - - prompt-error
			record_row "$agent" "$task" null null "n/a" "prompt-error" || exit 2
			continue
			;;
		esac
		# Exported rather than prefixed to the call: a `VAR=x func` prefix
		# persists after the function in a POSIX shell.
		PROMPT=$prompt
		export PROMPT
		# The command line is spelled once, here, and checked, because a
		# substitution inside the call to run_limited would leave an empty
		# command line when it failed and `sh -c ''` exits 0: a harness whose
		# invocation could not be spelled would be recorded as a run that
		# passed, with no output and no tokens, and the check would read an
		# empty tree.
		if [ "$agent_cmd_ok" -ne 1 ]; then
			printf '%-10s %-14s %8s %10s %8s  %s\n' "$agent" "$task" - - - argv-error
			record_row "$agent" "$task" null null "n/a" "argv-error" || exit 2
			continue
		fi
		cmd=$agent_cmd
		# No clock, no number. A duration measured off a wall clock is
		# recorded in results.jsonl beside durations that were not, and nothing
		# downstream can tell them apart.
		if ! start=$(monotonic_ns); then
			printf '%-10s %-14s %8s %10s %8s  %s\n' "$agent" "$task" - - - no-clock
			record_row "$agent" "$task" null null "n/a" "no-clock" || exit 2
			continue
		fi
		# Bounded through `run_bounded`, so the INT/TERM trap above can
		# interrupt the join and forward to limit.py at once: a foreground
		# `run_limited` here deferred the trap until the agent's own deadline
		# and left the supervisor group orphaned on a TERM to the shell.
		run_bounded "$timeout_s" "$work" sh -c "$cmd" >"$work/.out" 2>"$work/.err"
		rc=$?
		# The clock is read at both ends and both readings have to answer. A
		# source that reads for the first one can still fail for the second, and
		# an empty `end` is not an error awk reports: it reads as a missing field
		# worth 0, so the subtraction below divided one raw nanosecond count by a
		# billion and appended a wall_s nobody measured.
		if ! end=$(monotonic_ns); then
			printf '%-10s %-14s %8s %10s %8s  %s\n' "$agent" "$task" - - - no-clock
			record_row "$agent" "$task" null null "n/a" "no-clock" || exit 2
			continue
		fi
		# A backwards pair is no duration either: the row writer already
		# reads a negative wall time as absent, so writing `-` here keeps
		# the printed table and the row saying the same thing instead of
		# printing a negative duration the row disowns.
		#
		# Subtracted over the decimal spellings, digit by digit, as
		# bench/overhead.sh and bench/gauntlet.sh do for the same
		# measurement: an awk number is a double, which spells every
		# integer only to 2^53, so past about 104 days of uptime each
		# reading was rounded before the subtraction and a 49,999,999 ns
		# run read 0.1 s instead of 0.0. The digit subtraction keeps
		# that exactness without a python3 fork per task (~9 ms).
		# Half-up to tenths of a second, with the carry into whole
		# seconds when the tenths round up to ten.
		wall=$(echo "$end $start" | awk '
function strip0(x) { sub(/^0+/, "", x); return x == "" ? "0" : x }
function cmpstr(a, b,   na, nb) { a = a ""; b = b ""; na = length(a); nb = length(b); if (na != nb) return na < nb ? -1 : 1; return a < b ? -1 : (a > b ? 1 : 0) }
function sub_digits(a, b,   i, borrow, da, db, r, out) {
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
	d = sub_digits(e, s)
	sec = length(d) > 9 ? substr(d, 1, length(d) - 9) : "0"
	rem = length(d) > 9 ? substr(d, length(d) - 8) : ("000000000" substr(d, 1))
	rem = substr("000000000" rem, length("000000000" rem) - 8)
	tenth = substr(rem, 1, 1) + 0
	rest = substr(rem, 2)
	if (rest >= "50000000") {
		tenth += 1
		if (tenth == 10) { sec = add1(sec); tenth = 0 }
	}
	printf "%s.%d", sec, tenth
}')

		# `git add -A` first, because a bare `git diff` compares the worktree
		# with the index and an untracked file is in neither, so a task whose
		# answer is a new file reported +0/-0: the row charged a harness for
		# writing nothing. Staging puts every file the run left behind into the
		# index, and the diff against the base commit is then the whole change.
		# .gitignore is honoured, so build products the run left are not counted.
		#
		# A binary file gets a `-` in each of the first two numstat columns,
		# because it has no lines to count. Summing those as numbers is awk
		# reading an unparseable field as zero, so a task whose answer is a new
		# image or archive reported +0/-0: the same false zero the untracked
		# file above caused, reached through a file git did see. They are
		# counted as files instead, which is the number git can still answer.
		# The numstat is written to a file first so its exit status decides
		# this branch: a pipeline's status is its last command's, so piping
		# straight into awk would read a failed git add/diff as a clean tree
		# with no lines instead of `n/a`.
		if (cd "$work" && git --git-dir=.git --work-tree=. add -A && git --git-dir=.git --work-tree=. diff --cached --numstat) >"$work/.numstat" 2>/dev/null; then
			# The conversion's own status decides, not its output: a
			# conversion that failed printed nothing, and the empty `lines` that
			# followed read in the row beside real counts as a measured
			# empty diff -- the same false zero the untracked file above
			# caused, reached through a tool that never ran. `n/a` is the
			# spelling this column already gives a diff it could not take.
			# Summed digit by digit, not in awk's doubles, for the
			# reason the wall subtraction above gives: an awk number
			# is a double, so two files of 9007199254740993 added
			# lines each summed to 18014398509481984, two short --
			# and a field that is neither digits nor the binary `-`
			# refuses here (exit 1), where awk read it as zero
			# beside real counts.
			if ! lines=$(awk '
function strip0(x) { sub(/^0+/, "", x); return x == "" ? "0" : x }
function add_digits(a, b,   i, carry, da, db, s, out) {
	out = ""; carry = 0
	for (i = 1; i <= length(a) || i <= length(b) || carry; i++) {
		da = i <= length(a) ? substr(a, length(a) - i + 1, 1) + 0 : 0
		db = i <= length(b) ? substr(b, length(b) - i + 1, 1) + 0 : 0
		s = da + db + carry
		if (s >= 10) { s -= 10; carry = 1 } else carry = 0
		out = s out
	}
	return strip0(out)
}
BEGIN { FS = "\t"; a = "0"; d = "0"; b = 0; seen = 0; bad = 0 }
{
	if ($0 == "") next
	if (NF < 2) { bad = 1; exit }
	if ($1 == "-") {
		if ($2 != "-") { bad = 1; exit }
		b++; seen = 1; next
	}
	if ($1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/) { bad = 1; exit }
	a = add_digits(a, strip0($1))
	d = add_digits(d, strip0($2))
	seen = 1
}
END {
	if (bad) exit 1
	if (!seen) printf "+0/-0"
	else printf "+%s/-%s%s", a, d, (b > 0 ? " (" b " binary)" : "")
}' "$work/.numstat"); then
				lines=n/a
			fi
			[ -n "$lines" ] || lines=n/a
		else
			lines=n/a
		fi
		# microagent prints cumulative usage per response; the last such line
		# is the run total. It is the only stdout that is not model output, so
		# a `"total_tokens":N` the model prints after it (a quoted log line, an
		# echoed tool result) must not outvote it: prefer the last usage line,
		# and fall back to the last bare match only for a harness whose output
		# has no usage line at all.
		# The extraction's own status is held the way the lines count's is:
		# an awk that failed printed nothing, and the empty result read
		# below as a harness that reported no tokens -- a null token count
		# beside measured counts, indistinguishable from a harness whose
		# output carried none. A failed extraction is said on stderr so
		# the row's null is read as this tool's failure, deciding nothing
		# about tokens, rather than as the harness's answer.
		# One split and one backward scan: the last match on a line is the
		# only one that can decide, so walking forward with a copied tail
		# per match -- quadratic on a long output line -- stopped at the
		# first piece from the end that still spells digits; pieces past
		# the last usable match read empty and fall through, as the
		# forward walk's last assigned value did, and a line with no
		# `"total_tokens":` at all splits to one piece and scans none.
		if ! tokens=$(awk '{ n = split($0, p, /"total_tokens":/); v = ""; for (i = n; i > 1; i--) { if (match(p[i], /^[0-9]+/)) { v = substr(p[i], RSTART, RLENGTH); break } } if (v != "") { if (($0 ~ /^\{"type":"usage"/)) uv = v; av = v } } END { print (uv != "" ? uv : av) }' "$work/.out" 2>/dev/null); then
			printf '%s: the token count for %s could not be extracted (awk failed), so the row records no tokens and decides nothing about them\n' "$0" "$agent/$task" >&2
			tokens=
		fi
		[ -z "$tokens" ] && tokens=-
		# A tokens spelling past 2**53-1 reads as the unmeasured `-`, as
		# bench/overhead.sh reads it: digits only here (the awk match spells
		# nothing else and the empty case is `-` above), and the JSON readers
		# of these rows spell integers only to that bound, so two different
		# totals past it would read back as one. Checked on the spelling,
		# leading zeros aside, as bench/counts.py checks it, so the printed
		# table and the JSONL row name the same absence.
		case "$tokens" in
		- | *[!0-9]*)
			tokens=-
			;;
		*)
			# Stripped in the shell rather than by an awk fork per task: the
			# strip is a prefix trim, which `${tokens#0}` spells directly,
			# and a fork per (agent, task) beside a benchmark run is a
			# process the measurement never asked for. An all-zeros
			# spelling becomes empty and reads back as the one zero it is.
			tokens_digits=$tokens
			while [ "${tokens_digits#0}" != "$tokens_digits" ]; do
				tokens_digits=${tokens_digits#0}
			done
			[ -n "$tokens_digits" ] || tokens_digits=0
			case ${#tokens_digits} in
			16)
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
		# The JSONL column is a number or null, and `-` is this script's spelling
		# of a harness that reported none. Deciding it here rather than inside a
		# command substitution on the printf line is what makes a substitution
		# that failed say so, instead of reading as a harness that reported no
		# tokens.
		if [ "$tokens" = - ]; then tokens_json=null; else tokens_json=$tokens; fi

		# A check the task does not define decides nothing, and `sh` over
		# it must not be allowed to answer for the agent: a missing
		# check.sh read as fail(check=2) charged to the harness, and an
		# empty one -- and, on dash, a directory, which `sh` reads as an
		# empty script exiting 0 -- read as a measured pass over a tree
		# nobody checked. Refused as a check-error row before it runs,
		# exactly as a missing prompt is, because the verdict would
		# otherwise come from a file that is not there.
		if [ ! -f "$task_dir/check.sh" ] || [ ! -s "$task_dir/check.sh" ]; then
			printf '%-10s %-14s %8s %10s %8s  %s\n' "$agent" "$task" "$wall" "$tokens" "$lines" check-error
			record_row "$agent" "$task" "$wall" "$tokens_json" "$lines" "check-error" || exit 2
			continue
		fi
		# The row is about the check, so it reports the check's own exit code.
		# The harness's rc answers a different question, and a row reading
		# "fail(rc=0)" said a harness exited 0 having produced a tree that does
		# not pass, which is the run the reader most needs the shape of.
		( cd "$work" && sh "$task_dir/check.sh" ) >"$work/.check" 2>&1
		check_rc=$?
		if [ "$check_rc" -eq 0 ]; then
			result=pass
		else
			result="fail(check=$check_rc,agent=$rc)"
		fi

		printf '%-10s %-14s %8s %10s %8s  %s\n' "$agent" "$task" "$wall" "$tokens" "$lines" "$result"
		record_row "$agent" "$task" "$wall" "$tokens_json" "$lines" "$result" || exit 2
	done
done

# Every harness named above ran, or this run says so with the refusal code
# bench/instructions.sh uses for a measurement it could not take.
exit "$skipped"
