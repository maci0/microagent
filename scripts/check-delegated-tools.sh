#!/bin/sh
# The programs the search and ast tools delegate to, asked for by name.
#
# `search` execs rg and `ast` execs ast-grep through PATH, and the tests that
# drive them return error.SkipZigTest when the program is absent, which the
# runner counts as a pass. A gate that only notes the absence therefore
# reports a green suite that never ran those delegation tests, and a hosted
# runner image that quietly drops one of the two would read the same green
# on every push. This check refuses that reading: either program missing
# from PATH fails here, with the install command the tool itself prints
# (ripgrep_install and ast_grep_install beside their spawns in src/tool.zig).
#
# Asked for by name is not enough: `command -v` also finds a file whose
# interpreter is gone, whose format the kernel refuses, or which otherwise
# cannot exec at all. Spawning one of those is the same FileNotFound the
# absent program gives (`missingProgram` in src/tool.zig), so the delegation
# tests skip themselves exactly as they do with nothing installed, while
# this gate -- which only asked PATH -- called the runner covered and let
# the suite pass over tests that ran nothing. So each program found is
# also run, `--version` being the one invocation both tools answer at once
# with no input and no walk: a program that cannot spawn, or that runs and
# fails, or that does not answer inside the bound, fails here as a program
# that cannot run, named with the same install command. The bound is not
# left to the host's `timeout`: that program is only found by name too, so
# a broken `timeout` shim on PATH failed every probe and blamed rg and
# ast-grep for a fault in the measuring tool, while a host with no
# `timeout` at all ran the probe unbounded -- a program that hangs on
# `--version` then hung the gate (which reads as infrastructure flake to
# retry, not as a refusal) beside the suite it was guarding. The probe is
# instead run in the background under this shell with a watchdog
# deadline, and killed past it: the same five seconds, from the shell
# running the gate, with no second named program in the verdict. A
# background probe that exits on its own is reaped by the `wait` that
# collects it, so no probe outlives the loop iteration that started it.
#
# A laptop without them is not refused work: `make test` still runs and its
# wrapper counts the skips out loud. What is refused is calling that run
# full coverage. CI runs this before the test steps, so a runner missing a
# tool fails the job there rather than passing the suite without it.
set -eu

# The two probes are independent -- neither verdict waits on the other tool
# answering -- so they run at once and the waits below collect them in the
# fixed rg, ast-grep order the messages print in. Probed one after the other
# with a hung first tool, an equally hung second paid a second full deadline
# (ten seconds on this host, where the installed ast-grep hangs its
# `--version`): the bound a reader waits out is the longest single probe,
# not their sum. `probe_one` runs in this shell (never in a command
# substitution, whose subshell would orphan the background pid it prints)
# and leaves the probe and watchdog pids in `probe_pid`/`watchdog_pid` for
# the caller to file per tool.
probe_one() {
  probe_pid=""
  "$1" --version >/dev/null 2>&1 &
  probe_pid=$!
  # The watchdog re-checks the pid is still a live child of this shell
  # (`kill -0` succeeds) before the KILL: past the deadline the probe is
  # ours to kill, but a probe that answered at the deadline is already
  # reaped and its pid is free for the kernel to hand to the next spawn
  # -- under load, or on a host whose pid space wraps fast, the bare
  # `kill -KILL $probe_pid` at five seconds wants a dead number and can
  # take an unrelated process that reused it. `kill -0` narrows that to
  # the pid still existing; the remaining reuse-after-check window is
  # one instruction wide and needs a full pid wrap inside it, which is
  # the ceiling a POSIX shell without pidfds cannot do better than.
  # The sleeper is a child of the watchdog subshell, killed by its TERM
  # trap when `reap_one` collects it: killing the subshell alone left the
  # `sleep` orphaned (reparented, outliving the gate by up to the rest of
  # its five seconds on every run), so the "no sleeper outlives" claim at
  # `reap_one` held only for the watchdog, never for its timer. The trap
  # is set before the sleeper is spawned, so a reap landing in between
  # names no sleeper (`kill` of the empty pid fails guarded) and exits
  # the subshell for `reap_one`'s `wait` to collect. Past the deadline
  # with no reap, the trap is dropped before the KILL below, so a reap
  # racing the deadline cannot exit the watchdog ahead of its own kill.
  (
    sleeper=""
    trap 'kill "$sleeper" 2>/dev/null; exit 0' TERM INT
    sleep 5 &
    sleeper=$!
    wait "$sleeper" 2>/dev/null || true
    trap - TERM INT
    kill -0 "$probe_pid" 2>/dev/null && kill -KILL "$probe_pid" 2>/dev/null
  ) >/dev/null 2>&1 &
  watchdog_pid=$!
}
# Reap one probe and its watchdog, leaving the probe's status in `reap_rc`:
# a probe answered (or killed past the deadline) is reaped by the `wait` on
# the probe itself, and the watchdog is killed and reaped here whether the
# probe answered or timed out, so no sleeper outlives the gate. Guarded
# throughout: under `set -e` a bare `wait` of a killed or failed probe (137
# past the deadline, 127 when it cannot spawn) would exit with the probe's
# status before the refusal below could print.
reap_one() {
  reap_rc=""
  wait "$1" 2>/dev/null || reap_rc=$?
  kill "$2" 2>/dev/null || true
  wait "$2" 2>/dev/null || true
  case "$reap_rc" in
  '') reap_rc=0 ;;
  esac
}

bad=0
# The watchdog's bound is `sleep`, found by name off the same PATH the
# header refuses to trust for `timeout`: a PATH with rg and ast-grep but
# no `sleep` left the watchdog dead on its first command, so a hung probe
# hung the gate unbounded (reading as flake to retry, never as a refusal)
# and a fast probe passed with no bound behind it at all -- either way a
# verdict about the tools from a gate whose own timer never ran. Refuse
# in this script's own words, naming the missing timer, before any probe
# starts: the refusal decides nothing about either tool.
if ! command -v sleep >/dev/null 2>&1; then
  echo "check-delegated-tools: sleep is not on PATH, so the watchdog bound behind each probe cannot run and no probe verdict from this gate would decide whether rg or ast-grep runs; restore sleep (POSIX base utilities) and rerun" >&2
  exit 1
fi
found_rg="$(command -v rg 2>/dev/null || true)"
found_ast="$(command -v ast-grep 2>/dev/null || true)"
if [ -z "$found_rg" ]; then
  bad=1
  echo "check-delegated-tools: rg is not on PATH, so the tests that drive the search tool skip themselves and the runner counts a skip as a pass; install it (macOS: 'brew install ripgrep'; Debian/Ubuntu: 'apt-get install ripgrep')" >&2
fi
if [ -z "$found_ast" ]; then
  bad=1
  echo "check-delegated-tools: ast-grep is not on PATH, so the tests that drive the ast tool skip themselves and the runner counts a skip as a pass; install it (macOS: 'brew install ast-grep'; or 'cargo install ast-grep')" >&2
fi
# Found by name; now prove each spawns and answers. Output is discarded:
# `--version` text differs by build and says nothing here beyond that the
# program ran, which is all this gate is entitled to claim. The resolved
# path is run, not the name: a PATH re-search (as `timeout` does) falls
# through to a later match when the first cannot exec (a gone interpreter
# reads as ENOENT) and answers for a program the tests -- which spawn the
# first match -- never reach.
# The bound is this shell's, not `timeout`'s (see the header): each probe
# runs in the background, reaped by `wait` the moment it exits, with a
# watchdog that kills it past the five-second deadline. Only the probe
# process itself is killed: a child it spawned and left running holds no
# pipe this gate reads, and the probe's own exit is the verdict either way.
# A probe that cannot spawn at all exits at once with the shell's 127,
# which the reap reads as the same cannot-run verdict, with no later PATH
# match consulted.
# Wait for each probe itself rather than polling it: a background watchdog
# kills it past the same five-second bound, so a probe that exits at once
# is reaped at once with no polling interval before the verdict, and a hung
# probe costs one watchdog sleep instead of fifty poll sleeps before it is
# killed at five seconds. The watchdog is killed and reaped in `reap_one`
# whether the probe answered or timed out, and its output goes nowhere so a
# kill racing its sleep cannot hold this gate's own output open. KILL, not
# TERM: a probe that ignores TERM (or a shim whose exec'd child inherits
# SIG_IGN) survives `kill` and the `wait` then blocks for its life, so the
# five-second bound refused nothing and the gate hung reading as flake.
# KILL cannot be ignored; the wait then reaps it at once and the verdict
# below is this probe's.
probe_rg=""; watchdog_rg=""; probe_ast=""; watchdog_ast=""
if [ -n "$found_rg" ]; then
  probe_one "$found_rg"; probe_rg=$probe_pid; watchdog_rg=$watchdog_pid
fi
if [ -n "$found_ast" ]; then
  probe_one "$found_ast"; probe_ast=$probe_pid; watchdog_ast=$watchdog_pid
fi
if [ -n "$probe_rg" ]; then
  reap_one "$probe_rg" "$watchdog_rg"
  if [ "$reap_rc" -ne 0 ]; then
    bad=1
    echo "check-delegated-tools: rg is on PATH but does not run (--version failed), so spawning it fails the way a missing rg does and the tests that drive the search tool skip themselves while the runner counts a skip as a pass; reinstall it (macOS: 'brew install ripgrep'; Debian/Ubuntu: 'apt-get install ripgrep')" >&2
  fi
fi
if [ -n "$probe_ast" ]; then
  reap_one "$probe_ast" "$watchdog_ast"
  if [ "$reap_rc" -ne 0 ]; then
    bad=1
    echo "check-delegated-tools: ast-grep is on PATH but does not run (--version failed), so spawning it fails the way a missing ast-grep does and the tests that drive the ast tool skip themselves while the runner counts a skip as a pass; reinstall it (macOS: 'brew install ast-grep'; or 'cargo install ast-grep')" >&2
  fi
fi

test "$bad" -eq 0
