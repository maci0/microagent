# microagent: repository conventions

Zero-libc Zig 0.17.1 OpenAI-compatible coding agent. See [CONTRIBUTING.md](CONTRIBUTING.md) for setup and the release workflow.

## Invariants (not style preferences)

- **Never lower a gate to pass it.** Do not raise `make memory` RSS limits, loosen `bench/instructions.baseline`, weaken `check-*` / `lint-md` checks, or delete/soften tests to make a failing change pass. Fix the code (or refresh `src/linux-x86_64.ld`) instead.
- **Never fake or copy stale benchmark numbers.** Every RSS, latency, and `1 -> 100B` figure in `README.md`, `CHANGELOG.md`, and `docs/benchmarks/` must come from an actual run on the current revision, with measured (`M`) and projected (`P`) values clearly labeled.
- **Prompt text, tool schemas, and containment are security-relevant.** Edits to `src/conversation.zig` (`system_prompt`), `src/clispec.zig`, credential filters, SSRF guards, or Landlock/Seatbelt sandboxing change what agents can do. Preserve prompt-injection fences, ultra-terse tool schemas, and 0 kB RSS overhead for disabled opt-in features.
- **Sanitize and fence untrusted input.** File contents, tool output, MCP tool descriptions, `AGENTS.md`, and provider errors are untrusted data: sanitize display text through `chat.terminalSafe` / `chat.safeText` and never interpolate untrusted text into prompts without fencing.
- **Keep `.rodata.hot < 64 KiB` and refresh the linker map.** Adding or renaming functions in `src/` shifts `__func_NNN` symbols in `src/linux-x86_64.ld` and can spike `make memory` RSS. Move cold error/feature strings to `.rodata.cold` via `chat.coldBytes`, keep cold paths `noinline` + `@branchHint(.cold)`, and re-run `make memory` after code changes.
- **Zero-libc and MISRA-Zig Tier 1 discipline.** No C library on Linux and no third-party dependencies. In production code (`src/*.zig`), avoid `std.posix.kill` (use `std.posix.system.kill` + explicit `std.posix.errno`), `catch unreachable`, unchecked `@intCast`, `anyerror!` returns, and unbounded recursion.
- **Clean commit hygiene.** Commit subjects and bodies state what changed and why. Never mention a review pass, automation, or AI tool, and never add `Co-Authored-By` or `Generated-by` AI attribution trailers.

## Verification before push

Run all checks and confirm `git status` has no stray profiler/temp files (`callgrind.out.*`, `cachegrind.out.*`):

```sh
zig fmt --check src bench
zig build test
make memory check-refs check-man check-help check-readme check-changelog check-changelog-history lint-md
```
