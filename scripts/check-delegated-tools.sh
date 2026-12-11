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
# A laptop without them is not refused work: `make test` still runs and its
# wrapper counts the skips out loud. What is refused is calling that run
# full coverage. CI runs this before the test steps, so a runner missing a
# tool fails the job there rather than passing the suite without it.
set -u

bad=0
for tool in rg ast-grep; do
  command -v "$tool" >/dev/null 2>&1 && continue
  bad=1
  case "$tool" in
  rg)
    echo "check-delegated-tools: rg is not on PATH, so the tests that drive the search tool skip themselves and the runner counts a skip as a pass; install it (macOS: 'brew install ripgrep'; Debian/Ubuntu: 'apt-get install ripgrep')" >&2
    ;;
  ast-grep)
    echo "check-delegated-tools: ast-grep is not on PATH, so the tests that drive the ast tool skip themselves and the runner counts a skip as a pass; install it (macOS: 'brew install ast-grep'; or 'cargo install ast-grep')" >&2
    ;;
  esac
done

test "$bad" -eq 0
