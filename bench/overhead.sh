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
work=
trap '[ -n "$work" ] && rm -rf "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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
	if ! startup=$(hyperfine -w 3 -r 20 -N --export-json "$work/startup.json" "$agent --version" >/dev/null 2>&1 \
		&& awk 'match($0, /"mean"[[:space:]]*:[[:space:]]*[0-9.eE+-]+/) {
			seconds = substr($0, RSTART, RLENGTH)
			sub(/^[^:]*:[[:space:]]*/, "", seconds)
			printf "%.1f", seconds * 1000
			exit
		}' "$work/startup.json"); then
		startup=-
		failed=1
	fi
	[ -z "$startup" ] && startup=-

	# Peak resident memory of the same `--version`, from bench/maxrss.py: the
	# resident set is what an unattended loop pays for every agent it keeps
	# running, and the number a startup time does not carry.
	peak=$(python3 "$root/bench/maxrss.py" "$agent" --version 2>/dev/null) || peak=-
	[ -z "$peak" ] && peak=-

	# The startup column above comes from hyperfine, which has the resolution
	# for a sub-millisecond figure. This clock does not: two back-to-back
	# readings of /proc/uptime differ by 0 ns, because it has 10 ms
	# granularity. It is right for the one-shot wall time below and wrong for
	# anything shorter, which is why nothing short is measured with it.
	if ! start=$(monotonic_ns); then
		printf '%-14s %10s %10s %10s %10s\n' "$agent" "$startup" "$peak" no-clock -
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
	# quoted it arrives as one argument and runs the name alone
	# shellcheck disable=SC2086
	run_limited 180 "$work" $words "$prompt" >"$work/out" 2>&1
	rc=$?
	# Both ends of the clock are checked, not just the first. An empty reading
	# is not an error awk reports, it reads as a field worth 0, so a second
	# reading that failed divided one raw nanosecond count by a billion and
	# printed that as the run's wall time.
	if ! end=$(monotonic_ns); then
		printf '%-14s %10s %10s %10s %10s\n' "$agent" "$startup" "$peak" no-clock -
		rm -rf "$work"
		continue
	fi
	wall=$(echo "$end $start" | awk '{printf "%.1f", ($1-$2)/1000000000}')
	# Only microagent prints a machine-readable cumulative total.
	tokens=$(awk '{ s = $0; while (match(s, /"total_tokens":[0-9]+/)) { v = substr(s, RSTART + 15, RLENGTH - 15); s = substr(s, RSTART + RLENGTH) } } END { print v }' "$work/out" 2>/dev/null)
	[ -z "$tokens" ] && tokens=-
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
