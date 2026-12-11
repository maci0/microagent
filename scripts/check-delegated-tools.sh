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
# that cannot run, named with the same install command. The bound is
# `timeout`'s where the host has one (the Linux runners do); a host without
# it runs the probe unbounded, which for a program that does run is the
# same quick answer, and for one that does not is a hang here rather than
# a suite that skips to a pass in silence.
#
# A laptop without them is not refused work: `make test` still runs and its
# wrapper counts the skips out loud. What is refused is calling that run
# full coverage. CI runs this before the test steps, so a runner missing a
# tool fails the job there rather than passing the suite without it.
set -u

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
  # path is run, not the name: `timeout` searches PATH itself and, when the
  # first match cannot exec (a gone interpreter reads as ENOENT), falls
  # through to a later match and answers for a program the tests -- which
  # spawn the first match -- never reach.
  if command -v timeout >/dev/null 2>&1; then
    timeout 5 "$found" --version >/dev/null 2>&1 && continue
  else
    "$found" --version >/dev/null 2>&1 && continue
  fi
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
