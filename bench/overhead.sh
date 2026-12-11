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
child_pid=
# because: stop_child is invoked only from the trap strings below, which
# the linter does not follow, so it reads as a dead function (SC2329)
# shellcheck disable=SC2329
stop_child() {
	trap '' INT TERM
	[ -n "$child_pid" ] || return 0
	# Forward the signal that arrived rather than always INT: a background
	# child starts with INT ignored, and whatever keeps that disposition
	# would sit out the grace below, while TERM is not ignored that way and
	# reaches it at once. The grace is for a child that catches the forwarded
	# signal and needs a moment to stop its own work.
	kill -"$1" "$child_pid" 2>/dev/null || true
	n=0
	while kill -0 "$child_pid" 2>/dev/null && [ "$n" -lt 30 ]; do sleep 1; n=$((n + 1)); done
	kill -KILL "$child_pid" 2>/dev/null || true
	wait "$child_pid" 2>/dev/null || true
	child_pid=
}
trap '[ -n "$work" ] && rm -rf "$work"' EXIT
trap 'stop_child INT; exit 130' INT
trap 'stop_child TERM; exit 143' TERM
# Run CMD.. in DIR through `limit.py`, backgrounded so the trap above can
# interrupt the join, and joined here. The exit status is the child's.
# Output redirections stay at the call site, on this function. The supervisor
# is exec'd directly rather than through the `run_limited` shell function:
# backgrounding a function forks a subshell, so `$!` would name that subshell
# and `stop_child`'s INT would never reach `limit.py`, leaving the agent
# running until its bound fired.
run_bounded() {
	_bound_secs=$1; _bound_dir=$2; shift 2
	python3 "${root:?benchmark checkout root is required}/bench/limit.py" "$_bound_secs" "$_bound_dir" "$@" &
	child_pid=$!
	wait "$child_pid"
	_bound_rc=$?
	child_pid=
	return "$_bound_rc"
}

printf '%-14s %10s %10s %10s %10s\n' agent startup_ms peak_kb wall_s tokens
printf '%s\n' "---------------------------------------------------------"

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
		mode_line=$(run_bounded 30 "$work" "$agent" --version 2>/dev/null || true)
		case "$mode_line" in
		*"(Debug)"*|*"ReleaseFast"*|*"ReleaseSafe"*)
			# A warning that still measured and exited 0 let a Debug/ReleaseFast
			# figure stand beside shipped ReleaseSmall rows as if it were one
			# (section 3: base and candidate on different levels). Fail this
			# row: no startup, peak or wall number from a non-shipped build
			# is credited, and the named-run refusal below reports it.
			printf '%s: %s built %s, not ReleaseSmall; rebuild with zig build -Doptimize=ReleaseSmall for a shipped-mode figure\n' "$0" "$agent" "$mode_line" >&2
			printf '%-14s %10s %10s %10s %10s\n' "$agent" - - - -
			failed=1
			measured=1
			rm -rf "$work"
			continue
			;;
		esac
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
	# The mean is a JSON number, so its spelling is one json allows -- an
	# optional minus, digits with an optional fraction, an optional exponent
	# -- not the bag of number-ish characters the looser pattern took: it
	# matched `-1` (a negative startup), `1e999` (inf milliseconds) and `1.2.3`
	# (1.2 seconds) and printed each as a measured startup. A negative or
	# non-finite mean is no measurement either: seconds < 0 rejects the
	# negative spellings the pattern still admits, and `seconds != seconds`
	# or an infinite product is inf, which %.1f spells `inf` beside real
	# ones. Either leaves the column `-` and fails the run below.
	if [ "$hf_rc" -ne 0 ] || ! startup=$(awk 'match($0, /"mean"[[:space:]]*:[[:space:]]*-?[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?([[:space:],}]|$)/) {
			seconds = substr($0, RSTART, RLENGTH)
			sub(/^[^:]*:[[:space:]]*/, "", seconds)
			sub(/([[:space:],}]|$)/, "", seconds)
			ms = seconds * 1000
			if (seconds < 0 || ms != ms || ms >= 1.7976931348623157e308 * 2) exit 1
			printf "%.1f", ms
			exit
		}' "$work/startup.json"); then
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
		peak=$(cat "$work/peak")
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
		printf '%s: %s has no known invocation, skipping it\n' "$0" "$agent" >&2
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
	# above does, rather than a negative measurement.
	wall=$(echo "$end $start" | awk '{ d = $1 - $2; printf "%s", d < 0 ? "no-clock" : sprintf("%.1f", d / 1000000000) }')
	# A backwards pair decides nothing: the rc / pong checks below only
	# run on a measured row, so without this the row printed `no-clock`
	# beside measured ones and the run still exited 0.
	if [ "$wall" = no-clock ]; then
		failed=1
	fi
	# Only microagent prints a machine-readable cumulative total.
	tokens=$(awk '{ s = $0; while (match(s, /"total_tokens":[0-9]+/)) { v = substr(s, RSTART + 15, RLENGTH - 15); s = substr(s, RSTART + RLENGTH) } } END { print v }' "$work/out" 2>/dev/null)
	[ -z "$tokens" ] && tokens=-
	# The prompt asks for exactly "pong" and this row claims a one-shot wall
	# time for answering it. A harness that exits 0 without the word did no
	# such work -- a no-op or a stub that prints nothing reads here as the
	# fastest measured row -- so the row is a measured failure, not a result.
	if [ "$rc" -eq 0 ] && ! grep -q pong "$work/out" 2>/dev/null; then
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
exit "$failed"
