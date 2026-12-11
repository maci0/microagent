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

bad=0
for tool in rg ast-grep; do
  found="$(command -v "$tool" 2>/dev/null || true)"
  if [ -z "$found" ]; then
    bad=1
    case "$tool" in
    rg)
      echo "check-delegated-tools: rg is not on PATH, so the tests that drive the search tool skip themselves and the runner counts a skip as a pass; install it (macOS: 'brew install ripgrep'; Debian/Ubuntu: 'apt-get install ripgrep')" >&2
      ;;
    ast-grep)
      echo "check-delegated-tools: ast-grep is not on PATH, so the tests that drive the ast tool skip themselves and the runner counts a skip as a pass; install it (macOS: 'brew install ast-grep'; or 'cargo install ast-grep')" >&2
      ;;
    esac
    continue
  fi
  # Found by name; now prove it spawns and answers. Output is discarded:
  # `--version` text differs by build and says nothing here beyond that the
  # program ran, which is all this gate is entitled to claim. The resolved
  # path is run, not the name: a PATH re-search (as `timeout` does) falls
  # through to a later match when the first cannot exec (a gone interpreter
  # reads as ENOENT) and answers for a program the tests -- which spawn the
  # first match -- never reach.
  # The bound is this shell's, not `timeout`'s (see the header): probe in
  # the background, reaped by `wait` the moment it exits, with a watchdog
  # that kills it past the five-second deadline. Only the probe process itself is
  # killed: a child it spawned and left running holds no pipe this gate
  # reads, and the probe's own exit is the verdict either way. A probe
  # that cannot spawn at all exits at once with the shell's 127, which
  # the `wait` below reads as the same cannot-run verdict, with no later
  # PATH match consulted.
  probe_rc=""
  "$found" --version >/dev/null 2>&1 &
  probe=$!
  # Wait for the probe itself rather than polling it: a background
  # watchdog kills it past the same five-second bound, so a probe that
  # exits at once is reaped at once with no polling interval before
  # the verdict, and a hung probe costs one watchdog sleep instead of
  # fifty poll sleeps before it is killed at five seconds. The
  # watchdog is killed and reaped below whether the probe answered or
  # timed out, and its output goes nowhere so a kill racing its sleep
  # cannot hold this gate's own output open.
  # KILL, not TERM: a probe that ignores TERM (or a shim whose exec'd
  # child inherits SIG_IGN) survives `kill` and the `wait` below then
  # blocks for its life, so the five-second bound refused nothing and
  # the gate hung reading as flake. KILL cannot be ignored; the wait
  # then reaps it at once and the verdict below is this probe's.
  ( sleep 5; kill -KILL "$probe" 2>/dev/null ) >/dev/null 2>&1 &
  watchdog=$!
  # Guarded: under `set -e` a bare `wait` of a killed or failed probe
  # (137 past the deadline, 127 when it cannot spawn) would exit here
  # with the probe's status before the refusal below could print.
  wait "$probe" 2>/dev/null || probe_rc=$?
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true
  case "$probe_rc" in
  '') probe_rc=0 ;;
  esac
  test "$probe_rc" -eq 0 && continue
  bad=1
  case "$tool" in
  rg)
    echo "check-delegated-tools: rg is on PATH but does not run (--version failed), so spawning it fails the way a missing rg does and the tests that drive the search tool skip themselves while the runner counts a skip as a pass; reinstall it (macOS: 'brew install ripgrep'; Debian/Ubuntu: 'apt-get install ripgrep')" >&2
    ;;
  ast-grep)
    echo "check-delegated-tools: ast-grep is on PATH but does not run (--version failed), so spawning it fails the way a missing ast-grep does and the tests that drive the ast tool skip themselves while the runner counts a skip as a pass; reinstall it (macOS: 'brew install ast-grep'; or 'cargo install ast-grep')" >&2
    ;;
  esac
done

test "$bad" -eq 0
