#!/bin/sh
# Sourced by the benchmark scripts, whose root names this checkout.
# Python already supplies their memory probe; one POSIX process-group runner
# also bounds commands on Linux and macOS without a shell watchdog.
#
#   run_limited SECS DIR CMD.. -> run CMD in DIR, TERM it after SECS, KILL any
#                               remaining processes before returning
#   run_bounded SECS DIR CMD.. -> the same, backgrounded and joined with
#                               `wait`, so a signal trap can forward to the
#                               supervisor; `child_pid` names the child in
#                               flight, `stop_child` stops it
#
# Locale, timezone and SOURCE_DATE_EPOCH are pinned here, as scripts/sbom.sh
# and scripts/check-targets.sh pin them, because these scripts are also run
# directly (`sh bench/run.sh`) outside the Makefile that exports the same
# pair: a direct run under a host locale sorts rows differently and a build
# it spawns stamps the wall clock, so two measurements of one tree disagree
# for reasons no row records.
LC_ALL=C
TZ=UTC
export LC_ALL TZ
: "${SOURCE_DATE_EPOCH:=$(git -C "${root:-.}" log -1 --format=%at 2>/dev/null || true)}"
[ -n "${SOURCE_DATE_EPOCH:-}" ] && export SOURCE_DATE_EPOCH || true
command -v python3 >/dev/null 2>&1 || {
	printf '%s\n' 'bench/portable.sh: python3 is required for benchmark deadlines; no measurement was run' >&2
	exit 2
}

run_limited() {
	python3 "${root:?benchmark checkout root is required}/bench/limit.py" "$@"
}

# The child a caller is currently waiting on through `run_bounded`, or empty.
# A foreground child defers the caller's traps until it exits, so the signal
# traps forward to this pid (through `stop_child`) before exiting, and the
# reap there is bounded (polling, then KILL) so a supervisor that ignores the
# signal cannot hold the trap open.
child_pid=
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

# Run CMD.. in DIR through `limit.py`, backgrounded so the trap above can
# interrupt the join, and joined here. The exit status is the child's. The
# supervisor is exec'd directly rather than through `run_limited`: backgrounding
# a function forks a subshell, so `$!` would name that subshell and
# `stop_child`'s INT would never reach `limit.py`, leaving the child running
# until its bound fired.
run_bounded() {
	_bound_secs=$1; _bound_dir=$2; shift 2
	python3 "${root:?benchmark checkout root is required}/bench/limit.py" "$_bound_secs" "$_bound_dir" "$@" &
	child_pid=$!
	wait "$child_pid"
	_bound_rc=$?
	child_pid=
	return "$_bound_rc"
}

# How each agent CLI takes one non-interactive prompt, as the words that come
# before it. The spelling is not the same everywhere and a bare `-p` is a
# command line three of them refuse: `codex` needs `exec` plus the flag that
# lets it run outside a trusted directory, and `crush` and `opencode` need
# `run`. A harness measured through a command line it rejects is a wrong
# number, not a slow one.
#
# An agent with no entry here is refused rather than guessed as `NAME -p`:
# the callers read on their own line and treat a failure as `argv-error` /
# "no known invocation", and a guess that every other CLI's author already
# broke for three of them would run the one name nobody checked through a
# line it may refuse, recording usage errors as a slow or failing harness.
# Adding a harness is adding its line here, verified against that CLI.
#
#   harness_argv AGENT -> the words that precede the prompt, or no output
#                         and a non-zero status for an agent not listed
harness_argv() {
	# One agent name, exactly: `harness_argv kimi extra` read as kimi before,
	# so a caller that spelled a second word (a flag, a model) measured a
	# different agent than it named and recorded the row under the first.
	# Refused alongside the unknown-name arm below, which is the same fault.
	if [ "$#" -ne 1 ] || [ -z "${1:-}" ]; then
		printf '%s\n' "bench/portable.sh: harness_argv takes exactly one agent name" >&2
		return 1
	fi
	case "$1" in
	microagent) printf '%s' "microagent --print" ;;
	claude) printf '%s' "claude -p" ;;
	kimi) printf '%s' "kimi -p" ;;
	codex) printf '%s' "codex exec --skip-git-repo-check" ;;
	crush) printf '%s' "crush run" ;;
	opencode) printf '%s' "opencode run" ;;
	gemini) printf '%s' "gemini -p" ;;
	cursor-agent) printf '%s' "cursor-agent -p" ;;
	*)
		printf '%s\n' "bench/portable.sh: no known invocation for agent '$1'" >&2
		return 1
		;;
	esac
}
