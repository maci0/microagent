#!/bin/sh
# Run a Harbor benchmark for microagent and opencode, sequentially, and print a
# per-task summary. One harness at a time on purpose: two 23-task jobs at once
# measured the machine's load, not the harnesses (see docs/benchmark.md).
#
#   bench/harbor.sh tb4                     # Terminal-Bench 4.0, stride sample
#   bench/harbor.sh polyglot                # Aider polyglot, stride sample (the fast one)
#   bench/harbor.sh deepswe                 # DeepSWE 1.1, stride sample
#   bench/harbor.sh tb2                     # Terminal-Bench 2, stride sample
#   bench/harbor.sh swebench                # SWE-bench Verified, stride sample
#   bench/harbor.sh tb4 microagent          # one harness only (microagent, opencode, kimi)
#
# Environment:
#   MICROAGENT_API_KEY / MICROAGENT_BASE_URL   provider (default OpenRouter)
#   MICROAGENT_MAX_TOKENS                      raise only if the balance allows
#   MICROAGENT_MAX_TURNS=1500                  turn ceiling for the microagent arm (default 1200)
#   MICROAGENT_BUDGET_SECONDS=600               working-time budget (default per benchmark)
#   MICROAGENT_AGENT_TIMEOUT_SEC=900           hard cap on the in-container process
#                                              (default per benchmark)
#   PROVIDER=nvidia|deepseek                   use NVIDIA NIM or DeepSeek's own API + the opencode
#                                              provider overlay it needs
#   TASKS="a b c"                              override the task list
#   JOBS_DIR=~/harbor-jobs                     where results land
set -u

# Pinned as bench/portable.sh pins them for the other bench scripts, which
# this one does not source: a direct run under a host locale sorts the task
# list and summary rows differently, and a timezone shifts the job
# timestamps it records, so two runs of one sample disagree for reasons no
# row names. `make` exports the same pair, so a run through it is unchanged.
LC_ALL=C
TZ=UTC
export LC_ALL TZ
script_dir=${0%/*}
case "$script_dir" in
"$0") script_dir=. ;;
esac
: "${SOURCE_DATE_EPOCH:=$(git -C "$script_dir/.." log -1 --format=%at 2>/dev/null || true)}"
[ -n "${SOURCE_DATE_EPOCH:-}" ] && export SOURCE_DATE_EPOCH || true

root=$(cd "$script_dir/.." && pwd)
# shellcheck source=bench/portable.sh
. "$root/bench/portable.sh"
bench=${1:-tb2}
if [ "$#" -gt 1 ]; then
	shift
	# A blank harness word (`sh bench/harbor.sh tb2 " "`, or an empty
	# argument from a caller expanding an unset variable) reads as no
	# harness here and as the default pair in `${*:-...}`'s usual
	# spelling, so the run measured both harnesses while its invoker
	# believed it had named one -- or none, and a gate reading its exit
	# status credited a run a caller filtered to nothing. Word-splitting
	# has already dropped the blank words by the time they are counted,
	# which is how the empty run slipped past: refuse an argument list
	# holding no harness name at all.
	case "$*" in
	*[![:space:]]*) harnesses=$* ;;
	*) echo "no harness named: bench/harbor.sh $bench takes microagent, opencode, kimi or a list of them" >&2; exit 2 ;;
	esac
else
	harnesses="microagent opencode"
fi
# A job directory holds every container log and agent transcript the run
# produced, and the scores in docs/benchmark.md are read out of it, so it is not
# scratch: it lands beside the home directory the adapter's venv goes in, on
# disk rather than on the tmpfs a /tmp is on a machine that keeps one.
jobs_dir=${JOBS_DIR:-$HOME/harbor-jobs}
jobs=${HARBOR_JOBS:-4}
# A jobs count that is not a positive whole number reaches harbor as `-n`
# anyway: `0` asks it for no parallelism and a word asks it to parse the word,
# both surfacing inside the run rather than at the name of the variable that
# caused them. Refused here, where the variable is named. Only ASCII digits
# count, the same spelling the harbor adapter's own ceiling reader accepts.
# Leading zeros are stripped on the way through: `00` is zero, not a positive
# count, and `04` reaches harbor as `4` rather than as a spelling its parser
# may read as octal. Parameter expansion, not a `sed` spawn: this runs at
# startup, where forking two processes to strip at most a handful of zeros
# is startup latency for no result difference (bench/instructions.sh
# spells the same strip the same way for the same reason).
case "$jobs" in
*[!0-9]*|'')
	echo "HARBOR_JOBS must be a positive whole number, got '$jobs'" >&2
	exit 2
	;;
esac
jobs=${jobs#"${jobs%%[!0]*}"}
if [ -z "$jobs" ]; then
	echo "HARBOR_JOBS must be a positive whole number, got '${HARBOR_JOBS:-4}'" >&2
	exit 2
fi
# A spelling past 2^53-1 (9007199254740991, 16 digits) is exact in no
# IEEE-754 double reader of the rows, the ceiling bench/counts.py refuses
# there; past that the count would read back as a different lanes number.
# Checked on the spelling, never in shell arithmetic, where a value past
# the shell's signed integer wraps to a small or negative count and would
# pass a numeric comparison: more than 16 digits, or a 16-digit spelling
# past the bound (every first position where it exceeds the bound's digit,
# with the bound's prefix before it), is refused with the same words. The
# prefixes below are the whole range past the bound: a shorter list that
# stopped at `9008...` let `9007199254741000` and `9007999999999999`
# through, both past 2^53-1 and neither exact in a double reader.
case "$jobs" in
?????????????????*)
	echo "HARBOR_JOBS must be a positive whole number, got '${HARBOR_JOBS:-4}'" >&2
	exit 2
	;;
9007199254740992 | 9007199254740993 | 9007199254740994 | 9007199254740995 | 9007199254740996 | 9007199254740997 | 9007199254740998 | 9007199254740999 | 9007199254741??? | 9007199254742??? | 9007199254743??? | 9007199254744??? | 9007199254745??? | 9007199254746??? | 9007199254747??? | 9007199254748??? | 9007199254749??? | 900719925475???? | 900719925476???? | 900719925477???? | 900719925478???? | 900719925479???? | 90071992548????? | 90071992549????? | 9007199255?????? | 9007199256?????? | 9007199257?????? | 9007199258?????? | 9007199259?????? | 900719926??????? | 900719927??????? | 900719928??????? | 900719929??????? | 90071993???????? | 90071994???????? | 90071995???????? | 90071996???????? | 90071997???????? | 90071998???????? | 90071999???????? | 90072??????????? | 90073??????????? | 90074??????????? | 90075??????????? | 90076??????????? | 90077??????????? | 90078??????????? | 90079??????????? | 9008???????????? | 9009???????????? | 901????????????? | 902????????????? | 903????????????? | 904????????????? | 905????????????? | 906????????????? | 907????????????? | 908????????????? | 909????????????? | 91?????????????? | 92?????????????? | 93?????????????? | 94?????????????? | 95?????????????? | 96?????????????? | 97?????????????? | 98?????????????? | 99??????????????)
	echo "HARBOR_JOBS must be a positive whole number, got '${HARBOR_JOBS:-4}'" >&2
	exit 2
	;;
esac
harbor=${HARBOR:-harbor}
python=${PYTHON:-python3}

# Per benchmark: the dataset, the prefix its task ids carry, the in-container
# process cap and working budget in seconds, and whether the task gives the agent
# no network. The registry's newer datasets namespace their task ids
# (`terminal-bench/<name>`, `datacurve/<name>`), and `-i <bare name>` matches
# nothing in them, so the sample files keep bare names and the prefix is added
# below.
#
# Terminal-Bench 4.0 gives every task an 8 hour agent timeout, and a harness run
# to that would spend hours on one task it cannot solve. `agent_timeout_multiplier`
# scales that limit for both harnesses alike, to 3600 s (0.125 of 28800 s). The
# in-container cap sits under it, as the TB2 and SWE-bench figures do.
id_prefix=""
agent_timeout_multiplier=""
agent_network_closed=""
case "$bench" in
tb2)
	dataset=terminal-bench@2.0
	default_tasks=$(cat "$root/bench/tb2-sample.txt" 2>/dev/null || true)
	agent_timeout=880
	budget=790
	;;
tb4)
	dataset=terminal-bench/terminal-bench@4.0.0
	id_prefix=terminal-bench/
	default_tasks=$(cat "$root/bench/tb4-sample.txt" 2>/dev/null || true)
	agent_timeout_multiplier=0.125
	agent_timeout=3480
	budget=3100
	;;
polyglot)
	# Small single-file exercises in six languages, the shortest tasks here: a trial is minutes,
	# where a Terminal-Bench 4.0 task can use its whole hour. Every task allows 1800 s, which the
	# multiplier halves for both harnesses; the exercises a model can do finish long before it.
	dataset=aider/aider-polyglot
	id_prefix=aider/
	default_tasks=$(cat "$root/bench/polyglot-sample.txt" 2>/dev/null || true)
	agent_timeout_multiplier=0.5
	agent_timeout=870
	budget=500
	;;
deepswe)
	dataset=datacurve/deep-swe-1-1
	id_prefix=datacurve/
	default_tasks=$(cat "$root/bench/deepswe-sample.txt" 2>/dev/null || true)
	agent_timeout=5000
	budget=4600
	agent_network_closed=1
	;;
swebench)
	dataset=swebench-verified@1.0
	default_tasks=$(cat "$root/bench/swe-sample.txt" 2>/dev/null || true)
	agent_timeout=2900
	budget=2700
	;;
*)
	echo "unknown benchmark '$bench': use tb2, tb4, polyglot, deepswe or swebench" >&2
	exit 2
	;;
esac

tasks=${TASKS:-$default_tasks}
[ -z "$tasks" ] && { echo "no tasks: set TASKS or provide bench/$bench-sample.txt" >&2; exit 2; }

include=""
task_count=0
seen_tasks=" "
for task in $tasks; do
	# A repeated task word is not a second case: harbor dedupes `-i` ids,
	# so counting it would make summarize.py refuse a whole 2-task run as
	# holding fewer trials than asked for, and a blank component in a
	# sample file (`task-c\r` from a CRLF file) names no task at all.
	# Refuse the spelling here, where the count is decided, rather than
	# letting the refusal surface as a short sample nobody can size.
	case "$task" in
	''|*"$id_prefix"*)
		# A bare name already carrying the dataset prefix would be asked
		# for twice-prefixed and match nothing: refuse rather than count
		# a case harbor cannot run.
		if [ -n "$id_prefix" ]; then
			case "$task" in
			"$id_prefix"*) echo "duplicate or prefixed task '$task' in TASKS/sample: expected bare task names, one per case" >&2; exit 2 ;;
			esac
		fi
		;;
	esac
	case "$seen_tasks" in
	*" $task "*)
		echo "duplicate task '$task' in TASKS/sample: one word per case, counted once for summarize.py" >&2
		exit 2
		;;
	esac
	seen_tasks="$seen_tasks$task "
	include="$include -i $id_prefix$task"
	task_count=$((task_count + 1))
done
# A tasks value of only whitespace (or CRs) is no tasks: the `[ -z "$tasks" ]`
# above reads the raw spelling, and a whitespace-only TASKS would otherwise
# reach harbor with no `-i` at all and summarize a sample nobody chose.
if [ "$task_count" -eq 0 ]; then
	echo "no tasks: TASKS/sample holds no task name" >&2
	exit 2
fi

allow_host=""
model_micro=deepseek/deepseek-v4-flash
model_open=openrouter/deepseek/deepseek-v4-flash
# The endpoint a provider other than the default serves, and the name opencode
# files it under. Empty for OpenRouter, which every harness already reaches.
provider_url=""
opencode_provider=""
opencode_name=""
opencode_model=""
key=""
case "${PROVIDER:-openrouter}" in
openrouter) ;;
nvidia)
	model_micro=deepseek-ai/deepseek-v4.1-flash
	model_open=nvidia/deepseek-ai/deepseek-v4.1-flash
	provider_url=${MICROAGENT_BASE_URL:-https://integrate.api.nvidia.com/v1}
	opencode_provider=nvidia
	opencode_name=NVIDIA
	opencode_model=deepseek-ai/deepseek-v4.1-flash
	;;
deepseek)
	# DeepSeek's own API, which names V4.1 Flash `deepseek-flash`.
	model_micro=deepseek-flash
	model_open=deepseek/deepseek-flash
	provider_url=${MICROAGENT_BASE_URL:-https://api.deepseek.com/v1}
	opencode_provider=deepseek
	opencode_name=DeepSeek
	opencode_model=deepseek-flash
	;;
*)
	echo "unknown PROVIDER '$PROVIDER': use openrouter, nvidia or deepseek" >&2
	exit 2
	;;
esac
# Use the endpoint actually passed to the harness, including custom proxies.
if [ -n "$agent_network_closed" ] || [ -n "$provider_url" ]; then
	allow_host=$("$python" -c '
import sys
from urllib.parse import urlsplit
try:
    url = sys.argv[1]
    parsed = urlsplit(url)
    port = parsed.port
    if any(ord(c) < 32 or ord(c) == 127 for c in url) or parsed.scheme not in ("http", "https") or not parsed.hostname:
        raise ValueError
except ValueError:
    sys.exit("bench/harbor.sh: invalid provider URL")
print(parsed.hostname)
' "${provider_url:-${MICROAGENT_BASE_URL:-https://openrouter.ai/api/v1}}") || exit 2
fi
# The window Kimi Code is told the model has; V4.1 Flash's is a million tokens.
kimi_context_size=1048576
opencode_config=""
if [ -n "$provider_url" ]; then
	# An empty key is refused here: harbor passes it into the container either
	# way, and the trial then runs to its timeout against a provider with no
	# credentials, which reads as a slow task rather than as a missing key.
	key=${MICROAGENT_API_KEY:-}
	if [ -z "$key" ]; then
		echo "PROVIDER=${PROVIDER} needs a key in MICROAGENT_API_KEY" >&2
		exit 2
	fi
	# The microagent adapter reads the endpoint from the environment.
	export MICROAGENT_BASE_URL="$provider_url"
	opencode_config=$("$python" -c '
import json, sys
provider, name, model, url = sys.argv[1:]
print(json.dumps({"provider": {provider: {"npm": "@ai-sdk/openai-compatible", "name": name, "options": {"baseURL": url, "apiKey": "{env:OPENAI_API_KEY}"}, "models": {model: {}}}}}))
' "$opencode_provider" "$opencode_name" "$opencode_model" "$provider_url") || exit 2
fi

# A job name no earlier run already holds, printed on stdout.
#
# The name is a directory under $jobs_dir, and harbor writes one trial
# directory per task into it. Two runs that pick the same name therefore share
# one directory: the second run's trials land beside the first run's, and the
# summary printed at the end of the second is a mean over the two runs' trials
# as if they were one, with a trial count nobody can explain. A rerun minutes
# after a run that died, or a rerun of the same script from a second shell, is
# the ordinary way to get there, so the name carries seconds and the pid, and
# a name whose directory is still there is given a counter rather than reused.
#
# A stale directory is left where it is: it is the record of a run somebody may
# still want, and this script is not the thing that decides which runs are
# worth keeping.
new_job() {
	# UTC (`date -u`), not host-local time: a job name for the same instant is
	# the same in every TZ, and a DST fall-back repeating a local hour cannot
	# make a second run reuse a name the collision check then had to repair.
	#
	# The name is claimed by creating its directory, not by scanning for its
	# absence: `[ -e "$jobs_dir/$base" ]` only names a free slot at the
	# instant it runs, and two runs starting in the same second (a rerun
	# from a second shell, a pid namespace that repeats pids) or a hostile
	# pre-created tree can both pass that scan for one name, after which
	# harbor writes both runs' trials into the one job directory and the
	# summary is a mean nobody can explain. `mkdir` without `-p` is the
	# claim: it succeeds for exactly one caller per name, and a name it
	# refuses is already held, so the next suffix is tried. A hundred
	# refusals means the names are being held by something that is not
	# going away, and a colliding name printed anyway would share the
	# directory this exists to keep separate, so it is refused instead.
	base="$1-$(date -u +%H%M%S)-$$"
	n=0
	while ! mkdir "$jobs_dir/$base" 2>/dev/null; do
		n=$((n + 1))
		if [ "$n" -ge 100 ]; then
			echo "bench/harbor.sh: no free job name for '$1' under $jobs_dir" >&2
			return 1
		fi
		base="$1-$(date -u +%H%M%S)-$$-$n"
	done
	printf '%s' "$base"
}

mkdir -p "$jobs_dir" || exit 2
# Cap an unset HARBOR_JOBS by the CPUs this process may run on, not the
# machine's total: `nproc` (os.sysconf _SC_NPROCESSORS_ONLN) reports every
# online CPU, so on a 2-CPU affinity mask of a large host the default 4
# still launched four containers on two cores and the timing read as
# machine load, not harness work. `taskset -pc $$` names this shell's
# affinity list (`1,3-5`, for example); count the CPUs it lists. A host
# without taskset, or a list that does not parse, keeps the default 4,
# but says so on stderr: launching the default on a mask nobody counted
# is load the row reads as harness work, so the uncapped count must not
# be silent. An explicit HARBOR_JOBS is the operator's own count and is
# never capped here.
if [ -z "${HARBOR_JOBS:-}" ]; then
	# `taskset` missing must leave the cap unset, not read as a count of
	# zero, so its failure empties `affinity_full` rather than falling
	# through a pipeline whose last command's status would mask it
	# (SC2312). The list after the last `: ` is the parameter-expansion
	# spelling of the `sed -n 's/.*: //p'` this replaced: one spawn fewer
	# at startup, and the `case` keeps the non-matching line empty
	# exactly as `sed -n` suppressed it.
	affinity_full=$(taskset -pc $$ 2>/dev/null) || affinity_full=
	affinity_list=
	case "$affinity_full" in
	*": "*) affinity_list=${affinity_full##*: } ;;
	esac
	# The range is checked as strings before any arithmetic: awks read
	# endpoints as doubles, so `0-9007199254740993` counted 9007199254740992
	# (one short, past 2^53) and a reversed `5-3` counted -1 -- both then
	# flowed into the `[ "$affinity_jobs" -lt "$jobs" ]` shell comparison
	# below, where the negative or wrapped count either capped jobs at a
	# nonsense value or, wrapped past the shell integer, was skipped and
	# the default 4 ran uncapped on a mask nobody counted. A range whose
	# end spells more CPUs than this script will ever launch (each bound
	# length checked on the spelling, never in a float) or whose end is
	# below its start makes the whole list unparseable: `bad` prints, the
	# guard below empties the cap, and the default stands.
	# No second printf/tr spawn to split the list: the list reaches awk as
	# one record and awk splits it on commas itself, so the startup spawns
	# one process fewer than the printf | tr | awk pipeline it was.
	affinity_jobs=$(printf '%s\n' "$affinity_list" | awk '
		BEGIN { n = 0; bad = 0 }
		{
			count = split($0, parts, ",")
			for (i = 1; i <= count; i++) {
				entry = parts[i]
				# A reversed or over-long range (`5-3`, a spelling past the
				# shell integer the compare below uses) is not a count the
				# parser can trust: refuse the whole list rather than let
				# `r[2] - r[1] + 1` go negative or wrap in a double and cap
				# the jobs by a number no core count spelled. Reject an
				# over-long endpoint on its spelling: more than 9 digits is
				# past any mask taskset names here, and comparing shorter
				# spellings as numbers (`r[2] + 0 < r[1] + 0`) is exact
				# (see above).
				if (entry ~ /^[0-9]+-[0-9]+$/) {
					split(entry, r, "-")
					if (length(r[1]) > 9 || length(r[2]) > 9) bad = 1
					else if (r[2] + 0 < r[1] + 0) bad = 1
					else n += r[2] - r[1] + 1
				} else if (entry ~ /^[0-9]+$/) {
					if (length(entry) > 9) bad = 1
					else n += 1
				} else if (entry != "") bad = 1
			}
		}
		END { print bad ? "bad" : n }') || affinity_jobs=
	case "$affinity_jobs" in
	''|*[!0-9]*|0) affinity_jobs= ;;
	esac
	if [ -z "$affinity_jobs" ]; then
		printf '%s: no CPU-affinity cap could be read (taskset missing or its list did not parse), so HARBOR_JOBS=%s launches uncapped on an uncounted mask; its timings read as machine load, not harness work\n' "$0" "$jobs" >&2
	elif [ "$affinity_jobs" -lt "$jobs" ]; then
		jobs=$affinity_jobs
	fi
fi
job_log=""
# The child `run_tail` is currently waiting on, or empty. A foreground child
# defers this shell's traps until it exits, so a TERM sent to this script
# alone (a supervisor's timeout, `kill <pid>`) waits out a harbor trial that
# may run for hours while the trap that would stop it never runs. The child
# is therefore backgrounded and joined with `wait`, which a trapped signal
# interrupts, and the trap forwards the signal to it before exiting.
# `child_pid` and `stop_child` come from bench/portable.sh, sourced above.
trap 'stop_child INT; exit 130' INT
trap 'stop_child TERM; exit 143' TERM
# scan_rc_file beside job_log: the objdump scan below creates it before its
# pipeline and removes it after, so a signal exit inside that pipeline
# would otherwise leave it in $jobs_dir forever (the EXIT trap removed
# only job_log). Both are removed here on the way out.
scan_rc_file=""
trap '[ -z "$job_log" ] || rm -f "$job_log"; [ -z "$scan_rc_file" ] || rm -f "$scan_rc_file"' EXIT

# Preserve the measured command's status while showing only its final lines.
run_tail() {
	line_count=$1
	shift
	job_log=$(mktemp "$jobs_dir/.harbor-log-XXXXXX") || return 2
	"$@" >"$job_log" 2>&1 &
	child_pid=$!
	wait "$child_pid"
	run_status=$?
	# Rejoin after an interruption, as `run_bounded` does: a trapped signal
	# interrupts `wait` and returns >128 at once, so taking that for the
	# child's status, clearing `child_pid` and removing `job_log` would
	# orphan the child (still writing to the now-deleted log) and lose its
	# real status. Harbor's own traps exit through `stop_child`, which
	# clears `child_pid` when it reaps the child; a trap that returns leaves
	# it set, and the poll below waits for the child itself to finish --
	# the shell reaps a finished child, so `kill -0` then fails -- before
	# the one reap that takes its real status. A direct second `wait`
	# cannot do this: dash reports 0 for a still-running child there, and
	# repeats the saved >128 status for a finished one, so a wait-only
	# rejoin either loses the status or spins on it forever.
	case "$run_status" in
	129|130|131|132|133|134|135|136|137|138|139|140|141|142|143|144|145|146|147|148|149|150|151|152|153|154|155|156|157|158|159|160|161|162|163|164|165)
		if [ -n "$child_pid" ]; then
			while kill -0 "$child_pid" 2>/dev/null; do sleep 0.05; done
			wait "$child_pid" 2>/dev/null
			run_status=$?
			[ "$run_status" -eq 127 ] && run_status=143
		fi
		;;
	esac
	child_pid=
	tail -n "$line_count" "$job_log"
	rm -f "$job_log"
	job_log=""
	return "$run_status"
}

for harness in $harnesses; do
	job=$(new_job "$harness-$bench") || exit 2
	echo "=== $job: $bench, ${jobs} at a time"
	# The flags both harnesses share, held as positional parameters rather
	# than in a string the shell splits and dequotes on the way in. The
	# harness list is already expanded by the loop, so nothing above reads $@
	# after this point.
	set --
	if [ -n "$allow_host" ]; then
		set -- "$@" --allow-agent-host "$allow_host"
	fi
	if [ -n "$agent_timeout_multiplier" ]; then
		set -- "$@" --agent-timeout-multiplier "$agent_timeout_multiplier"
	fi
	case "$harness" in
	microagent)
		# The scored binary must be the shipped build, mode and level both:
		# this arm uploads it and its trials are read as shipped figures
		# (ReleaseSmall at the baseline CPU `build.zig` defaults every
		# `-Dtarget=` build to), while the adapter only logs the
		# container's --version and scores any mode it finds -- and
		# `--version` names the mode but no CPU level, so a `-Dcpu=native`
		# ReleaseSmall binary badges identically and its wider lanes
		# would be credited to the shipped baseline. Refuse here, before
		# harbor starts a container, unless the binary the adapter will
		# upload names ReleaseSmall and, on x86_64, carries no YMM/ZMM
		# register the baseline level cannot emit. A missing binary is
		# the adapter's to name with its build hint, so a path that does
		# not run falls through to it rather than reading as a mode
		# refusal. The register scan is x86_64-only, and on x86_64 a scan
		# that cannot run decides nothing: `objdump` absent or failing
		# over the uploaded binary refuses here like `bench/run.sh`, not
		# warns while harbor runs, because a baseline `make musl` build
		# is caught by the completed scan and a native one is caught
		# here rather than credited to baseline. Another arch has no
		# YMM/ZMM spelling to scan for, so the mode check stands alone.
		host_arch=$(uname -m 2>/dev/null) || host_arch=
		# An unnameable arch is not x86_64: defaulting to it would demand
		# the x86_64 register scan (and the x86_64-musl binary path) on a
		# host whose level was never named, reading a wider build as
		# shipped or refusing a baseline one for a scan that cannot run.
		# Without a named arch no shipped-level figure is recorded, so
		# refuse here rather than guess the arch the verdict names.
		case "$host_arch" in
		'' | *[!A-Za-z0-9_.-]*)
			printf '%s: host arch could not be read, so the shipped binary path and CPU level were not checked and no shipped-level figure is recorded\n' "$0" >&2
			exit 2
			;;
		esac
		case "$host_arch" in
		amd64) host_arch=x86_64 ;;
		arm64) host_arch=aarch64 ;;
		esac
		microagent_binary=${MICROAGENT_BINARY:-"$root/integrations/harbor/microagent-$host_arch-linux-musl"}
		if [ -x "$microagent_binary" ]; then
			mode_line=$("$microagent_binary" --version 2>/dev/null || true)
			# One line only, as overhead.sh/run.sh guard the same read:
			# `*" (ReleaseSmall)"` over the whole capture matches a
			# banner whose last line ends in the badge while its first
			# line is garbled, so a multi-line capture read as shipped.
			# `microagent --version` is one line (clispec_check pins
			# its exact bytes), so anything carrying a newline is not
			# that line.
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
				printf '%s: %s built %s, not ReleaseSmall; rebuild with make musl or zig build -Doptimize=ReleaseSmall for a shipped-mode figure\n' "$0" "$microagent_binary" "$mode_line" >&2
				exit 2
				;;
			esac
			# The mode badge cannot see the CPU level, and a native
			# ReleaseSmall build faults on a baseline CPU while passing
			# every test on the machine that built it: on x86_64 the
			# baseline level (x86-64 baseline: SSE2 only) emits no
			# VEX-encoded instruction at all, so any VEX mnemonic
			# (`vmovaps`, `vzeroupper`, ...) or BMI/BMI2 mnemonic
			# (`bzhi`, `mulx`, `rorx`, ...) in the shipped binary is
			# a wider level than the one its trials are read at.
			# `%ymm`/`%zmm` alone is not enough: an AVX build can
			# keep double-width values in `%xmm` with VEX encoding
			# (128-bit lanes, AVX/FMA/BMI2 features still required
			# to run it), and a YMM-only scan credited such a build
			# to the baseline it faults on. Nor is VEX alone enough:
			# an x86-64-v2 build (SSE4.1/SSSE3/POPCNT, no AVX)
			# faults on a baseline CPU too, yet carries no VEX
			# mnemonic and no YMM register, so a VEX-only scan
			# credited it to baseline as surely as the YMM-only
			# scan credited AVX. Checked against real
				# review-loop: keep
			# `-Dcpu=baseline`, `-Dcpu=x86_64_v2` and `-Dcpu=haswell`
			# ReleaseSmall disassemblies: the widened pattern
			# matches nothing in the baseline binary, the SSE4.1
			# mnemonics (`ptest`, `pshufb`, `pmovsxbw`, ...) and
			# `popcnt` throughout the v2 one, and the VEX
			# mnemonics throughout the haswell one. Baseline
			# SSE2 mnemonics never start with `v` (its vector
			# mnemonics are `movaps` &c.), and `tzcnt`/`lzcnt`
			# share their bytes with `bsf`/`bsr` at baseline (a
			# v2-or-later build may still emit the legacy
			# spelling), so neither is matched; `popcnt` has no
			# legacy spelling -- baseline emits a shift sequence
			# instead -- so it is matched, as is `movbe`, whose
			# baseline spelling would be separate load/store
			# bytes. Refused with the mode's own words (`not
			# ReleaseSmall` stays out of it: the mode is right,
			# the level is not, and the rebuild line names both).
			if [ "$host_arch" = x86_64 ]; then
				# A text script stand-in (the tests' microagent, named
				# by MICROAGENT_BINARY) is not ELF/Mach-O objdump can
				# read and never claimed a CPU level, so its failed
				# scan stands alone as gauntlet.sh spells it; a real
				# binary objdump was asked to read and failed on was
				# never scanned. `objdump` absent refuses outright
				# below: no scan ran at all, for any binary.
				scan_is_binary=0
				# because: the pipeline status is od's, so a failed magic read cannot pass as no match
				# shellcheck disable=SC2312
				magic=$(head -c 4 "$microagent_binary" 2>/dev/null | od -An -tx1 2>/dev/null) || magic=
				case "$magic" in
				*'7f 45 4c 46' | *'cf fa ed fe'* | *'ce fa ed fe'* | *'ca fe ba be'* | *'be ba fe ca'*)
					scan_is_binary=1
					;;
				'')
					# An unreadable binary was never shown to be a text
					# stand-in: forgiving its failed scan below would
					# credit a real binary objdump could not read as
					# baseline. Refuse here, naming the unread read,
					# rather than let empty magic stand for script.
					printf '%s: could not read %s to check whether it is a shipped binary, so its CPU level was not checked and no shipped-level figure is recorded; rebuild with make musl or zig build -Doptimize=ReleaseSmall -Dcpu=baseline\n' "$0" "$microagent_binary" >&2
					exit 2
					;;
				esac
				if ! command -v objdump >/dev/null 2>&1; then
					printf '%s: no objdump on PATH, so the CPU level of %s was not checked and no shipped-level figure is recorded; install objdump or rebuild with make musl or zig build -Doptimize=ReleaseSmall -Dcpu=baseline\n' "$0" "$microagent_binary" >&2
					exit 2
				fi
				# One pass, streamed through grep without `-q`: the
				# status is kept beside the stream (a few bytes in
				# $jobs_dir, removed on both exits) because a pipeline
				# reports grep's status, so objdump's own failure
				# would read beside a wide match as a refusal for a
				# level never proven, or beside no match as a clean
				# baseline scan that never ran. Grep without `-q`
				# reads the whole stream, so a match early in a long
				# disassembly cannot SIGPIPE objdump into a spurious
				# failure; the recorded status decides first, so a
				# `%ymm` printed before objdump failed reads
				# unscanned, never proven wide. This also disassembles
				# once: the check-then-scan spelling ran objdump
				# twice over the same binary.
				scan_rc_file=$(mktemp "$jobs_dir/.harbor-objdump-rc-XXXXXX") || exit 2
				# because: the pipeline status is grep's, so objdump's own failure is masked without the recorded status beside it
				# shellcheck disable=SC2312
				if ( objdump -d "$microagent_binary" 2>/dev/null; echo "$?" >"$scan_rc_file" ) | grep '[[:space:]]vzeroupper\|[[:space:]]v[a-z][a-z0-9]*[[:space:]]\|[[:space:]]\(bzhi\|mulx\|rorx\|sarx\|shlx\|shrx\|pdep\|pext\|bextr\|adcx\|adox\|ptest\|pshufb\|pblendvb\|pblendw\|blendvps\|blendvpd\|blendps\|blendpd\|dpps\|dppd\|extractps\|insertps\|pinsrb\|pinsrd\|pinsrq\|pextrb\|pextrd\|pextrq\|pmovsxbw\|pmovsxbd\|pmovsxbq\|pmovsxwd\|pmovsxwq\|pmovsxdq\|pmovzxbw\|pmovzxbd\|pmovzxbq\|pmovzxwd\|pmovzxwq\|pmovzxdq\|pcmpgtq\|pmulld\|pmulhrsw\|phaddw\|phaddd\|phaddsw\|phsubw\|phsubd\|phsubsw\|psignb\|psignw\|psignd\|pmaddubsw\|phminposuw\|roundss\|roundsd\|roundps\|roundpd\|mpsadbw\|pcmpestra\|pcmpestri\|pcmpistri\|pcmpistrm\|pminuw\|pminud\|pmaxuw\|pmaxud\|pminsb\|pminsd\|pmaxsb\|pmaxsd\|pcmpeqq\|pmuldq\|movntdqa\|palignr\|crc32\|popcnt\|movbe\|aesenc\|aesdec\|aesenclast\|aesdeclast\|aesimc\|aeskeygenassist\|pclmulqdq\|pclmullqlqdq\|sha1rnds4\|sha1nexte\|sha1msg1\|sha1msg2\|sha256rnds2\|sha256msg1\|sha256msg2\)[[:space:]]\|%ymm\|%zmm' >/dev/null 2>&1; then
					scan_wide=1
				else
					scan_wide=0
				fi
				scan_rc=$(cat "$scan_rc_file" 2>/dev/null || printf '1')
				rm -f "$scan_rc_file"
				scan_rc_file=""
				if [ "$scan_rc" != 0 ] && [ "$scan_is_binary" -eq 0 ]; then
					scan_rc=0
					scan_wide=0
				fi
				if [ "$scan_rc" != 0 ]; then
					printf '%s: objdump could not disassemble %s, so its CPU level was not checked and no shipped-level figure is recorded; rebuild with make musl or zig build -Doptimize=ReleaseSmall -Dcpu=baseline\n' "$0" "$microagent_binary" >&2
					exit 2
				elif [ "$scan_wide" -eq 1 ]; then
					printf '%s: %s built %s with YMM/ZMM registers past the baseline CPU level; rebuild with make musl or zig build -Doptimize=ReleaseSmall -Dcpu=baseline for a shipped-level figure\n' "$0" "$microagent_binary" "$mode_line" >&2
					exit 2
				fi
			fi
		fi
		# The three ceilings the benchmark fixes are defaults, not overrides: an
		# operator who exported one of them meant it, and a value written here
		# in front of the command would silently win over it, so the trial set
		# ran under a ceiling nobody chose and the job log said a different one
		# from the one in force. Each is therefore only exported when the
		# environment holds no value for it.
		if [ -z "${MICROAGENT_AGENT_TIMEOUT_SEC:-}" ]; then
			MICROAGENT_AGENT_TIMEOUT_SEC=$agent_timeout
			export MICROAGENT_AGENT_TIMEOUT_SEC
		fi
		if [ -z "${MICROAGENT_BUDGET_SECONDS:-}" ]; then
			MICROAGENT_BUDGET_SECONDS=$budget
			export MICROAGENT_BUDGET_SECONDS
		fi
		if [ -z "${MICROAGENT_MAX_TURNS:-}" ]; then
			MICROAGENT_MAX_TURNS=1200
			export MICROAGENT_MAX_TURNS
		fi
		# because: $include is " -i task" per task, built above, and has to
		# reach harbor as that many words rather than as one argument
		# shellcheck disable=SC2086
		PYTHONPATH="$root/integrations/harbor" \
			run_tail 6 "$harbor" run -d "$dataset" $include "$@" \
			-a microagent_agent:Microagent -m "$model_micro" \
			--jobs-dir "$jobs_dir" -n "$jobs" --job-name "$job" || exit $?
		;;
	opencode)
		set -- "$@" -a opencode -m "$model_open"
		if [ -n "$opencode_config" ]; then
			set -- "$@" --ak "opencode_config=$opencode_config" --ae "OPENAI_API_KEY=$key"
		fi
		set -- "$@" --jobs-dir "$jobs_dir" -n "$jobs" --job-name "$job"
		# because: the same $include as the microagent arm above, split the same way
		# shellcheck disable=SC2086
		run_tail 6 "$harbor" run -d "$dataset" $include "$@" || exit $?
		;;
	kimi)
		# Kimi Code takes any OpenAI-compatible endpoint from these variables, so
		# it is only run against a provider this script has an endpoint and a key
		# for.
		if [ -z "$provider_url" ]; then
			echo "the kimi arm needs PROVIDER=deepseek or PROVIDER=nvidia" >&2
			exit 2
		fi
		set -- "$@" -a kimi-code -m "$model_micro" \
			--ae "KIMI_MODEL_BASE_URL=$provider_url" --ae "KIMI_MODEL_API_KEY=$key" \
			--ae "KIMI_MODEL_MAX_CONTEXT_SIZE=$kimi_context_size"
		set -- "$@" --jobs-dir "$jobs_dir" -n "$jobs" --job-name "$job"
		# because: the same $include as the microagent arm above, split the same way
		# shellcheck disable=SC2086
		run_tail 6 "$harbor" run -d "$dataset" $include "$@" || exit $?
		;;
	*)
		echo "unknown harness '$harness'" >&2
		exit 2
		;;
	esac
	# The count is how many tasks this run asked harbor for, and the summary
	# refuses a job holding fewer: a task id the dataset no longer carries, or a
	# job that stopped early, otherwise printed a mean over the trials that
	# landed, which reads as a score for the sample.
	run_tail 25 "$python" "$root/integrations/harbor/summarize.py" "$jobs_dir/$job" "$task_count" || exit $?
done
