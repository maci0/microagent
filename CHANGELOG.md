# Changelog

Notable changes follow [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
The project follows [SemVer](https://semver.org) from `0.1.0`, with a stricter
policy during `0.y`: features, default-behavior changes, removals and security
fixes require a minor release. Patches contain fixes that preserve existing
invocations. Version 0.34.1 is a one-time exception for the `upgrade` alias.

`build.zig.zon` declares the version. `make check-readme` and `make check-man`
check its copies in the README and man page; the release workflow checks the tag.
See [Contributing](CONTRIBUTING.md#version-and-changelog) for the release process.

[SECURITY.md](SECURITY.md#supported-versions) says which releases are supported.

## [Unreleased]

### Added

- ACP clients can append system instructions for a new session through the
  advertised `microagent.dev/systemPrompt` metadata key.

## [0.73.1] - 2026-12-30

### Fixed

- `read_many` printed the raw bytes of a PNG, JPEG, WebP or GIF into the conversation. It now answers
  `[<type>: open it with the read tool to see it]` for that file and reads the rest
  (`src/read_many.zig`).
- `bench/instructions.sh` counts user mode only. It counted the kernel too wherever
  `kernel.perf_event_paranoid` was 1 or lower, so the request-body and ranged-read rows failed there
  against a baseline recorded without it. Four rows of `bench/instructions.baseline` are tightened to
  today's lower counts; the ranged-read row is unchanged.
- Refreshed `src/linux-x86_64.ld` (`make memory`: `808 / 820 / 1028 kB` median, under the
  `1050 / 1200 / 1600 kB` limits).
- `bench/test_scripts.py` hung until its 15 s deadline when its own stdin was an open pipe or socket:
  the `awk` stand-in reads stdin to its end. The scripts it runs now get an empty stdin.

## [0.73.0] - 2026-12-30

### Added

- `read` opens images (`src/tool.zig`, `src/image.zig`, `src/main.zig`). A PNG, JPEG, WebP or GIF up
  to 10 MiB, known by its first bytes, used to come back as binary text or an error. `read` now
  answers `[image attached: <path> (<type>, <size> bytes)]`, and one `user` message after the turn's
  tool results carries up to 8 images as `image_url` data URIs, labelled as tool output and not
  instructions. The credential and blocking-path refusals still run first.
- A provider that refuses a request carrying those images is asked once more without them, on HTTP
  400 or 413, or on 404, 415, 422 or 500 when the error names image input. One that never accepted an
  image is sent none for the rest of the run.

### Changed

- Compaction counts an image as 9 KiB rather than by its base64 (`src/conversation.zig`), so a
  screenshot neither pushes text results out of the conversation nor uses up a configured
  `context_window`. Images the model has seen are replaced before tool results are, and also when the
  conversation carries more than 8 MiB of encoded images.
- The `read` tool description names the image formats.
- Refreshed `src/linux-x86_64.ld` (`make memory`: `808 / 820 / 824 kB` median, under the
  `1050 / 1200 / 1600 kB` limits).

### Fixed

- `--image` sent a `messages` array without its opening `[`, so every such request was invalid JSON
  (`appendPromptWithImages`, `src/main.zig`).
- `--resume` and `--fork` failed on every saved session: `<id>.msgs.json` was written with a second
  `[` and could not be read back (`src/session.zig`, `restoreSession` in `src/main.zig`). The file
  also holds `[image omitted in saved session]` in place of each image's base64.
- The changelog's `0.72.0` compare link and a ShellCheck finding in `install.sh`, which stopped the
  `v0.72.0` release workflow before it published. This release carries the `0.72.0` changes.

## [0.72.0] - 2026-12-25

### Changed

- `src/stream.zig`: extracted `tool_calls` dispatch from `applyFrame` into `noinline`
  `applyCompactToolCallOrSlow`, removed redundant byte pre-checks before `eqlLit`, copied short
  unescape prefixes (`<= 16 B`) inline instead of calling `memcpyFast`, and fast-pathed `\"`,
  `\\`, and `\n` before the rare-escape switch; alternating `1B` `sse_tool_args`:
  `753.42 ms` -> `671.29 ms` (`-10.9%`, `1.12x`), `sse_content`: `116.63 ms` -> `114.27 ms`
  (`-2.0%`).
- `src/image.zig`: packed overlapping big-endian `u32` words into `u64` pairs bitcast from
  `@Vector(2, u64)` in `encode16Sse2` so LLVM emits `bswap64` instead of 10 port-5
  shuffle/unpack/pack ops; alternating `1B` `image` (`-mcpu=baseline`): `544.34 ms` ->
  `487.73 ms` (`-10.4%`, `1.12x`, `2.05 GB/s`).
- `src/fetch.zig`: split the `>= 64 B` vector scan and fallback out of `findClosingTagInline`
  into `noinline` `findClosingTagSlow`, converted 1024 B AoS `tag_table64` into 576 B SoA
  `tag_expected64` / `tag_kind64`, checked `html[pos + 1] == '>'` directly, and added `continue`
  inside the fast `&` branch to avoid `decodeEntitySlow` XMM reloads; alternating `1B` `fetch`
  (`-mcpu=baseline`): `1137.97 ms` -> `1063.85 ms` (`-6.5%`, `1.07x`, `0.94 GB/s`).
- `src/glob.zig`: inlined `compile` and `CompiledGlob.matches` so `matchGlob` avoids a 40 B
  sret union copy and lets LLVM hoist constant patterns, and checked `endsWithFast` before
  `startsWithFast` in `.prefix_ext`; alternating `1B` `glob` (`-mcpu=baseline`): `278.16 ms` ->
  `232.05 ms` (`-16.6%`, `1.20x`, `4.31 GB/s`).
- `src/json_edit.zig`: split `skipWs`'s 16 B SIMD loop into `noinline` cold `skipWsLong`,
  fast-pathed string values in `validateJsonValue`, and replaced `std.mem.splitScalar` in
  `findPointerStart` with a scalar `'/'` scan; alternating `1B` `json_edit` (`-mcpu=baseline`):
  `249.43 ms` -> `225.65 ms` (`-9.5%`, `1.11x`, `4.43 GB/s`).
- `src/outline.zig`: marked `extractOutlineLang` `noinline` to eliminate cross-language register
  pressure and frame spills, and used `readInt` for `"pub "`, `"const "`, and `"test \""` in
  `matchZig`; alternating `1B` `outline` (`-mcpu=baseline`): `344.68 ms` -> `328.31 ms`
  (`-4.7%`, `1.05x`, `3.05 GB/s`).
- Added POSIX `install.sh` (platform detection, latest-release download, SHA-256 verification)
  and refreshed `src/linux-x86_64.ld` (`make memory`: `876 / 1028 / 1412 kB` median, under the
  `1050 / 1200 / 1600 kB` limits).

## [0.71.0] - 2026-12-24

### Changed

- CI installs uv 0.14.0.
- Documented the `v0.70.0` SIMD optimizations, reverted experiments (`compact_unescape_lut` and
  little-endian `encode16Sse2`), and `v0.70.1` power/wakeup audit (sensor inventory, `strace`
  idle scaling table, empty-flush skip, `Io.Event` stop wait, and bounded spinlocks) in
  `docs/performance.md`, and updated `README.md`.

## [0.70.1] - 2026-12-23

### Fixed

- `src/otel.zig`, `src/net.zig`, `src/tool.zig`: replaced the 100 ms interrupt polling loop in
  `Telemetry.tick` with a non-blocking `CLOEXEC` Linux `pipe2` self-pipe woken by
  `tool.onInterrupt` and `Telemetry.finish`, so idle runs block in one `poll()` for the full
  export interval (2 s idle `--repl` with OTLP: `futex` calls `46` -> `24`, `futex` errors
  `22` -> `3`; 5 s idle stays flat at `27` `futex` / `1` `poll` / `153` total syscalls;
  `--version` unchanged at `15` syscalls).
- `src/otel.zig`: skipped spawning `net.withDeadline` worker threads and allocating export
  buffers in `Telemetry.flush` when no spans, metrics, or drops are pending.
- `src/bg_process.zig`: replaced the `10 x 5 ms` sleep polling loop in `stop()` with a single
  `Io.Event.waitTimeout(50 ms)` signaled from `drainSlot` on child exit.
- `src/bg_process.zig`, `src/mcp.zig`: bounded `SpinLock.lock` and `lockTools` spinning to
  64 `spinLoopHint()` iterations before calling `std.Thread.yield()` to prevent 100% `C0` CPU
  burn if a lock holder is preempted.
- Refreshed `src/linux-x86_64.ld` (`make memory`: `516 / 644 / 1028 kB` median, under the
  `1050 / 1200 / 1600 kB` limits).

## [0.70.0] - 2026-12-22

### Changed

- `src/stat.zig`: replaced the per-16-byte software `@popCount` loop in `countNewlines` with a
  `4x16` batched bytewise SSE2 accumulator (flushing every 63 iterations before `u8` overflow);
  alternating `1B` `stat`: `172.17 / 168.41 / 170.10 ms` -> `38.34 / 38.55 / 37.69 ms` (`-77.6%`,
  `4.46x` faster, `26.18 GB/s`).
- `src/chat.zig`: unrolled `firstNonJsonLiteral`, `firstNonPrintable`, and `firstNonAnswerSafe`
  to `4 * simd_len` per iteration with a single combined mask check; alternating `1B`
  `terminal_safe_answer`: `50.62 / 50.12 ms` -> `25.55 / 25.89 ms` (`-48.9%`, `1.96x` faster,
  `38.88 GB/s`), `terminal_safe`: `41.75 / 40.54 ms` -> `24.38 / 24.62 ms` (`-40.5%`, `1.68x`
  faster, `40.82 GB/s`), `write_json_content`: `47.43 / 48.34 ms` -> `39.06 / 38.18 ms`
  (`-19.3%`, `1.24x` faster, `25.90 GB/s`).
- `src/glob.zig`: replaced out-of-line `std.mem.eql` calls in `CompiledGlob.matches` with inline
  short-slice word comparisons; alternating `1B` `glob`: `446.55 / 430.78 ms` ->
  `291.97 / 281.92 ms` (`-34.6%`, `1.53x` faster, `3.49 GB/s`).
- `src/json_edit.zig`: inlined `decodePointerTokenFast`, added a single-digit fast path to
  `parseArrayIndex`, and split `jsonKeyEquals` into an inline unescaped fast path with
  short-slice word comparisons and a cold `jsonKeyEqualsEscaped` helper; alternating `1B`
  `json_edit`: `391.42 / 386.66 ms` -> `351.86 / 367.70 ms` (`-7.5%`), then
  `304.61 / 347.76 ms` -> `269.93 / 293.60 ms` (`-13.6%`, `1.16x` faster).
- `src/memory.zig`: unrolled the 16-byte SSE2 `looksLikeSecret` scan to `4x16` (64 bytes/iter)
  with a single combined mask check; alternating `1B` `memory`: `191.33 / 196.93 ms` ->
  `177.41 / 186.96 ms` (`-6.2%`, `1.07x` faster).
- `src/fetch.zig`: unrolled `findClosingTagInline` SIMD scan loop to `4x16` (64 bytes/iter)
  with a single combined mask check; alternating `1B` `fetch`: `1109.87 / 1180.56 ms` ->
  `1102.65 / 1103.00 ms` (`-3.7%`).
- `src/tool.zig`: switched `scanPlainAsciiJsonStringBody` to a native 16-byte SSE2
  `@Vector(16, u8)` loop and replaced sequential status `mem.eql` checks in `tryFastToolTodo`
  with a byte switch; alternating `1B` `todo`: `233.21 / 236.00 ms` -> `230.49 / 233.14 ms`
  (`-1.2%`).
- Refreshed `src/linux-x86_64.ld` (`make memory`: `424 / 516 / 900 kB` median, under the
  `1050 / 1200 / 1600 kB` limits).

## [0.69.1] - 2026-12-21

### Fixed

- Aligned `scripts/check-hardening.py` and `make check-hardening` with `build.zig`'s
  `link_z_relro = false` on Linux (static libc-free builds omit `PT_GNU_RELRO` for Rosetta
  compatibility); `PT_DYNAMIC` refusal and non-executable `GNU_STACK` checks remain enforced.

## [0.69.0] - 2026-12-21

### Added

- FrontierHarness full-suite result on DeepSeek-V4.1-Flash-1017 (165/248, 66.5%, tied 8th of 23)
  in `docs/benchmarks/frontier-harness-deepseek.md`, with its chart
  `docs/charts/frontier-harness-deepseek.svg` from `bench/gen_frontier_chart.py`.
- `MICROAGENT_ALLOW_CLEARTEXT_BASE_URL=1` allows a plain http base url that is not loopback,
  for an inference box on a trusted LAN that serves http only; the Harbor adapter accepts it
  and passes it into the container. The key then crosses that network in the clear. Unset, or
  any value but `1`, keeps the refusal.

### Changed

- A run that edited a file or ran a shell command is asked once, before its final answer, to
  re-read the task and check each stated requirement (paths, formats, lengths, permissions,
  exact output text) against the real output of what it produced. Wrong answers often broke a
  requirement the task states while the run's own summary claimed it met; the check costs one
  turn, and the turn ceiling and budget still bound it.
- The Harbor adapter skips its host `--version` check when the binary is for another
  architecture (an x86_64 build uploaded from an arm64 Mac into amd64 task images), where it
  stopped every trial; the container's own `--version` line still refuses any mode but
  ReleaseSmall.

- The Harbor adapter leaves 60 s between the budget and the agent timeout instead of 360 s,
  so a 900 s task runs an 840 s budget where it ran 540 s. The 300 s final-push grace no
  longer comes out of working time: harbor grades a run killed at its timeout, and writes
  are atomic renames.
- A turn lost after its request was sent in full, or part way through the stream, is sent
  again under the shared retry counter instead of ending the run. The provider may bill the
  lost attempt; before, one stalled response ended runs of 15 to 30 minutes on tasks allowed
  8 hours. A lost turn whose usage was reported, or that sent an unreadable frame, still
  ends the run, so the run's token counts stay exact.
- A budgeted run's final turn starts once the time left is shorter than the longest turn so far
  (at most a tenth of the budget early), instead of only after the budget, when a turn in flight
  was discarded and the task's files were often never written. Tool timeouts end at that
  window, so a slow command no longer starts the final turn after the budget. The model is
  told its minutes at the start and again at a quarter of the budget left.
- `apply_patch` reports a patch that changes nothing as an error, and names files a patch leaves
  unchanged, where it reported them as patched.
- The Harbor adapter stops a run 30 s before the agent timeout and reads its output back from
  files in the container, so a run stopped there keeps its transcript and token counts; harbor's
  own deadline recorded neither.

### Fixed

- A provider refusal that is retried (HTTP 429 or 5xx) read its `retry-after` from response
  head bytes the body reader had already reused. A debug build on macOS crashed there; release
  builds read whatever the buffer held. The head is now copied before the body is read.
- The x86_64 Linux binary runs under Rosetta (amd64 containers on Apple silicon), where it
  stopped before `main` with "bss_size overflow". Linux builds link without a RELRO segment,
  which nothing in a static, libc-free binary applied.

## [0.68.0] - 2026-12-15

### Added

- `guard_credentials` in the config file switches every tool's credentials-file refusal,
  and the Harbor adapter's `MICROAGENT_GUARD_CREDENTIALS` writes it into the container's
  config.
- `MICROAGENT_PROVIDER_ORDER` for the Harbor adapter pins OpenRouter upstream providers
  (`provider_order` with `provider_fallbacks = false` in the container's config), so a
  benchmark run reaches the same serving provider as a published comparison.

### Changed

- The Harbor adapter runs each trial under harbor's own agent timeout for the task
  (`task.toml` `[agent] timeout_sec`, with the trial's override, cap and multiplier)
  instead of a fixed 1500 s, and an unset `MICROAGENT_BUDGET_SECONDS` now means that
  timeout less 360 s instead of 600 s. Before, every FrontierHarness task (900 s to
  8 h) ran a 600 s budget while other harnesses got the full window.
  `MICROAGENT_AGENT_TIMEOUT_SEC` and `MICROAGENT_BUDGET_SECONDS` still override both.

### Security

- The credentials-file refusals (`.env`, key files, `.ssh`, `.secrets` and the rest, in
  `read`, `write`, `edit`, `bash`, `git`, `search` and `ast` arguments) are now off by default,
  like the sandbox. Before, they were always on. A run that can reach real keys needs
  `guard_credentials = true`; off, a key file's contents can reach a tool result and the
  provider. A task that creates `/app/ssl/server.key` could not be done with the guard on.

## [0.67.1] - 2026-12-15

### Fixed

- **Python lint & format compliance in `bench/gen_frontier_chart.py`**: split `build_svg()` into
  focused section helpers, set executable permissions, and formatted with `ruff 0.17.7` so
  `make lint-python` and the release workflow pass cleanly while producing a byte-identical
  `docs/charts/frontier-harness-muse.svg`.

## [0.67.0] - 2026-12-15

### Changed

- **Stream-drop resilience, prompt steering, and FrontierHarness Eval v1.1.0 benchmarks**
  (`src/main.zig`, `src/conversation.zig`, `src/tool.zig`, `README.md`,
  `bench/gen_frontier_chart.py`, `docs/charts/frontier-harness-muse.svg`,
  `docs/benchmarks/frontier-harness-muse.md`, `src/linux-x86_64.ld`):
  - **Unbilled 0-token empty-stream retry** (`streamChatOnce` in `src/main.zig`): retries
    (`error.StreamRetryable`) when a provider completes with zero content, zero tool calls,
    zero billed prompt/completion tokens, and `finish_reason != "content_filter"`, while
    preserving the billed empty-response `exit 3` contract.
  - **Empty `[DONE]`-less truncated-stream retry** (`handleStreamEndCold` in `src/main.zig`):
    retries when a stream ends without `[DONE]` before any content, tool calls, or
    billed/reasoning tokens arrive (symmetric with `stream_error`), turning
    `polyglot-rust-c` from `StreamTruncated` into a clean pass.
  - **Prompt & glob-refusal guidance** (`src/conversation.zig`, `src/tool.zig`): steers the
    model to prefer `write`/`edit` over `bash` heredocs, pass `timeout_ms` on hang-prone
    commands, and keep reasoning/answers concise; adds an actionable `write`/wildcard hint on
    `bash` credential-glob refusals without weakening enforcement.
  - **FrontierHarness Eval v1.1.0 visual & reproduction guide** (`README.md`,
    `docs/charts/frontier-harness-muse.svg`, `bench/gen_frontier_chart.py`,
    `docs/benchmarks/frontier-harness-muse.md`): embeds the 24-task aggregate (`19/20 = 95.0%`
    pass within 10-min cap, `87.8%` cache hit) and 5-task × 10-harness (`50`-trial) chart
    (`#1` input tokens at `600.0k` and `#1` end-to-end wall time at `720.8 s`), plus a full
    faster-VM reproduction guide for running all 62 tasks.
- The lint gate runs ruff 0.17.7 and CI installs uv 0.13.15.

### Fixed

- Restored `--stall-timeout` single-attempt behavior in `streamChatOnce` (`src/main.zig`) by
  retrying only empty-stream `error.ReadFailed` (not `error.Timeout`), fixing `check_timeouts`
  in `bench/test_cli.py`.

### Security

- `search` without `rg` no longer returns credential files. The `grep` fallback
  excluded only `.env`, `.env.*`, `*.pem`, `*.key` and two key names, so
  `app.env`, `credentials`, `.netrc`, `.secrets/`, `.ssh/` and case variants
  such as `ID_RSA` came back, and a `glob` of `*.env` re-included them. It now
  takes the same case-folded set `rg` does, after the model's `glob`, and reads
  a `!`-prefixed `glob` as an exclusion as `rg` does.

## [0.66.0] - 2026-12-14

### Changed

- **FrontierHarness Eval v1.1.0 turn-efficiency, slim-container, and reliability upgrades**
  (`src/main.zig`, `src/tool.zig`, `src/conversation.zig`, `integrations/harbor/microagent_agent.py`,
  `docs/benchmarks/frontier-harness-muse.md`, `src/linux-x86_64.ld`):
  - **Post-edit verification recognition** (`isPostEditRun` in `src/main.zig`): recognizes
    post-edit `python3`/`python`/`perl`/`node`/`ruby`/`gcc`/`g++`/`cc`/`clang`/`rustc`/
    `javac`/`java`/`bash`/`sh`/`./` runs so tasks verified without a formal test runner do
    not trigger `verify_push` false-positive verification loops.
  - **Cold `grep -rnE` fallback in `search`** (`toolSearchGrepFallback` in `src/tool.zig`):
    when `rg` is absent on `PATH` (such as slim Docker images), falls back to
    `grep -rnE --binary-files=without-match` with VCS and credential exclusions while
    preserving the missing-ripgrep error when neither tool is available.
  - **Turn-efficiency & parallel-batch prompt steering** (`src/conversation.zig`): removes
    the `todo`-tracking nudge that caused standalone `todo`-only turns and instructs the
    model to batch independent read-only calls in parallel and stop once verified.
  - **Empty-stream `ReadFailed` and `Timeout` retry** (`src/main.zig`): returns
    `error.StreamRetryable` when a provider closes or times out an SSE stream before emitting
    any content or tool calls (`content == 0 && calls == 0`), avoiding fatal aborts on
    transient provider drops.
  - **Harbor cache-token telemetry** (`integrations/harbor/microagent_agent.py`): publishes
    `cached_tokens` to Harbor's `context.n_cache_tokens`.
  - **Benchmark report** (`docs/benchmarks/frontier-harness-muse.md`): documents the
    10-harness isolated Docker evaluation on FrontierHarness Eval v1.1.0 (`meta/muse-ember-1.1:free`),
    where `v0.66.0` passed `3/3` with `0` timeouts, `491,288` total input tokens (#1 of all
    reporting harnesses, -49.4% on `regex-log` and -50.2% on `fix-code-vulnerability` vs
    `v0.64.0`), `84.8%` cache hit, and `608.8 s` total wall time.

## [0.65.0] - 2026-12-14

### Changed

- Repository housekeeping release: no source or behavior change since `0.64.1`.

## [0.64.1] - 2026-12-14

### Fixed

- Updated stale source line citations in `docs/threat-model.md` and `docs/usage.md`
  after the `0.64.0` changes so `make check-refs` and the release lint job pass.

## [0.64.0] - 2026-12-14

### Changed

- **Token efficiency, prompt cache reuse, and LLM coding-ability upgrades (~270 prod LoC,
  ~0 kB RSS)** (`src/chat.zig`, `src/tool.zig`, `src/conversation.zig`, `src/config.zig`,
  `src/main.zig`, `src/linux-x86_64.ld`):
  - **Head + tail truncation for `bash` output** (`chat.toolResultHeadTail`): keeps ~6 KiB
    head + `\n... [N bytes omitted] ...\n` + ~18 KiB tail (UTF-8 codepoint-safe at both
    cuts), preserving test failure summaries and stack traces at the end of long logs.
  - **Zero-alloc ANSI & progress-bar stripping** (`stripAnsiAndProgress`): fast-paths clean
    output with zero allocations, strips CSI escape sequences, normalizes `\r\n`, and
    collapses `\r`-overwritten spinner/progress lines before capping `bash` output.
  - **Tighter `system_prompt` (~860 bytes / ~220+ tokens saved per run)**: trims prose
    repetition while preserving all security/fencing/compaction contracts and steering the
    model to `outline`, `find_symbol`, `glob`, `tree`, `read_many`, `diff`, `apply_patch`,
    and `json_edit`.
  - **1-line header in compaction elision markers**: emits
    `[earlier tool output elided: N bytes; head: ...]` (up to 60 printable single-line ASCII
    bytes, zero re-escaping) so the model remembers what was elided without re-reading.
  - **Configurable `conversation_soft_limit` & `limit / 2` compaction target**: adds
    optional `conversation_soft_limit` (`32 KiB ..= 64 MiB`) to `config.toml` and doubles
    retained context per compaction (`limit / 2` vs `limit / 4`) to reduce cache churn.
  - **Prompt cache hardening**: guards empty content blocks in wire-only sliding
    `cache_control` (`WireMessages`/`lastContentSpan`) and salts OpenAI `prompt_cache_key`
    with a deterministic `(cwd, disabled_tools)` Wyhash (`cacheSalt`) so concurrent runs on
    different repositories do not thrash each other's cache routing shard.
  - **Actionable `edit` failure hints & post-edit context**: cold-path `notFoundEditHint`
    reports the closest trimmed line match (`closest match at line N: ...`),
    `ambiguousEditHint` lists up to 5 matching 1-based line numbers, and `formatEditContext`
    returns the changed line range plus a compact 1-line-before/after snippet.
  - **Identical-failure doom-loop nudge**: tracks an 8-byte `Wyhash` of the last failing
    `(tool, args)` call (`Progress.last_failed_call_hash`) and appends a one-line nudge when
    the model repeats the exact same failing call consecutively.

### Fixed

- The setup terminal test drains prompts while the wizard runs so a full
  pseudo-terminal buffer cannot block the conflict check on macOS.

## [0.63.1] - 2026-12-13

### Fixed

- With OpenTelemetry enabled, SIGINT and SIGTERM now trigger a final export
  and exit during stalled requests without waiting for the full export interval.
- Updated setup tests for all 21 built-in prompts, fixed benchmark script lint
  failures and taught the documentation checker to recognize Zig `noinline` functions.

## [0.63.0] - 2026-12-13

### Fixed

- **MISRA-Zig Tier 1 safety hardening (0 remaining Tier 1 production findings under
  `misra_lint`)** (`src/net.zig`, `src/bg_process.zig`, `src/hooks.zig`, `src/lsp.zig`,
  `src/mcp.zig`, `src/subagent.zig`, `src/ask_user.zig`, `src/chat.zig`, `src/diff.zig`,
  `src/fetch.zig`, `src/http_tool.zig`, `src/json_edit.zig`, `src/otel.zig`,
  `src/outline.zig`, `src/sandbox.zig`, `src/skill.zig`, `src/stat.zig`, `src/update.zig`,
  `src/linux-x86_64.ld`):
  - Eliminated all 5 `posix_assumes_errno` (`Dir 4.1`) calls by replacing `std.posix.kill`
    with `std.posix.system.kill` + explicit `std.posix.errno` handling (`net.killProcessGroup`
    and standalone module helpers), preventing `unreachable` UB on unexpected errnos such as
    `EPERM` in containers.
  - Eliminated all 10 production `catch_unreachable` (`Dir 4.1`) sites, all 3
    `unchecked_intcast` (`Rule 10.3`) sites (via `std.math.cast`), all 4 `anyerror_return`
    sites (switched to inferred `!T`), all 4+ `empty_else_prong` (`Rule 16.4`) sites, and
    the comptime `memcpy_alias` (`Rule 19.1`) finding in `chat.repeat` (`@memmove`).
  - Converted `json_edit.skipJsonValue` from recursive to an iterative fixed-stack loop
    (`[max_json_depth + 1]`), preventing stack overflow on deeply nested adversarial JSON
    and eliminating `recursion` (`Rule 17.2`) in `src/json_edit.zig`.
  - Documented the two intentional deferred SIGINT `std.process.exit(130)` calls after OTLP
    flush in `src/otel.zig` with explicit `misra-lint: allow` rationale.
  - Refreshed `src/linux-x86_64.ld` with zero RSS regression (`ReleaseSmall` peak RSS:
    **`392 kB`** 1 frame, **`392 kB`** 5,000 frames, **`904 kB`** 50,000 frames).

## [0.62.0] - 2026-12-13

### Changed

- **Peak RSS cut below 400 kB (`392 kB` / `0.38 MB`, down `-56 kB`) and all-features RSS
  cut by `-204..-276 kB`** (`src/main.zig`, `src/mcp.zig`, `src/otel.zig`, `src/skill.zig`,
  `src/session.zig`, `src/acp.zig`, `src/hooks.zig`, `src/config.zig`, `src/linux-x86_64.ld`):
  - Removed 64 KiB `io_scratch` and `std.http.Decompress` from `streamChatOnce`'s stack
    frame (reusing `transfer[0..8 KiB]` for `sendRequest` and allocating decompress state
    lazily on `arena` only for compressed responses), arena-allocated `otel_mod.Telemetry`
    and `readPromptFile`'s 64 KiB buffer only in their cold branches, and outlined cold
    retry/error/config helpers (`waitBeforeRetry` non-generic `RetryCause`, `handleSendError`,
    `handleHeadError`, `handleNonOkResponse`, `traceConfig`, `writeTemperatureCold`, etc.),
    shrinking `.hot` by `-33.3 KiB` (`216.5 -> 183.2 KiB`) and `.rodata.hot` by `-4.7 KiB`.
  - Replaced `Io.Select` + `Io.Timeout.sleep` in `openChatRequest` with `Io.Event`
    wait-on-caller (eliminating the `clock_nanosleep` timer thread and `SIGIO`), kept
    `streamChat` unbudgeted/uncancellable fast-path thread-free, and fast-pathed buffered
    SSE reads before arming `withStallTimeout`.
  - Default `ReleaseSmall` peak RSS: **`392 kB`** (1 frame, samples down to `360 kB`),
    **`520 kB`** (5,000 frames), **`904 kB`** (50,000 frames). Startup `--version` median
    wall `0.576 ms -> 0.392 ms` (`1.47x` faster); 1-frame loopback wall `2.642 ms -> 2.257 ms`.
  - All-features `ReleaseSmall` peak RSS: **`1,652 kB`** (1 frame, down `-204 kB` / `-11.0%`)
    and **`1,672 kB`** (5,000 frames, down `-276 kB` / `-14.2%`) by gating MCP CA-bundle
    loading on `https://`, inlining 1-server HTTP MCP handshakes, moving MCP decompress
    buffers to cold paths, replacing the OTEL 100 ms sleep-poll with `Io.Event`, removing
    the 1,168-byte `.tbss` `threadlocal` cache in `acp.zig`, and cutting redundant startup
    syscalls and arena leaks in `session`, `skill`, `hooks`, and `config`.
- **SIMD & zero-allocation I/O speedups across 9 tools (`280B` concurrent sweep `1.24x`
  faster at `9.50 GB/s`)** (`src/read_many.zig`, `src/diff.zig`, `src/tree.zig`, `src/glob.zig`,
  `src/lsp.zig`, `src/image.zig`, `src/file_ops.zig`, `src/stat.zig`, `src/find_symbol.zig`):
  - `read_many` (100B): `3.57 -> 15.81 GB/s` (`28.00 s -> 6.33 s`, **`4.43x`** baseline;
    `32.58 GB/s` / `9.13x` native) via SIMD newline popcount in `sliceLines` and streaming
    16 KiB stack reads (zero arena leak).
  - `diff` (100B): `1.93 -> 7.16 GB/s` (`51.71 s -> 13.96 s`, **`3.71x`** baseline;
    `10.19 GB/s` native) via fused 64B SIMD prefix/newline scan, 64B SIMD suffix/split,
    and stack buffers for `<= 64`-line windows.
  - `tree` (100B): `2.29 -> 6.03 GB/s` (`43.75 s -> 16.59 s`, **`2.63x`**) via inlined
    `formatTreeEntry`, narrow `u16` formatting, and flat per-directory name buffers.
  - `glob` (100B): `1.43 -> 2.40 GB/s` (`69.97 s -> 41.63 s`, **`1.68x`**) via
    `CompiledGlob` single-pass dispatch, directory prefix pruning (`canMatchUnderDir`), and
    reusable `rel_buf`.
  - `lsp` (100B): `2.53 -> 4.20 GB/s` (`39.52 s -> 23.80 s`, **`1.66x`**) via hoisted bounds
    checks, 16B/word key compares, SIMD `findCloseBrace`, narrow `u16`/`u32` decimal
    formatting, and 64 KiB pipe `read_buf`.
  - `image` (100B): `1.91 -> 2.03 GB/s` baseline (**`9.33 GB/s` / `4.88x`** AVX2/native)
    via 3-tier Muła–Lemire SIMD Base64 encoder (dropping the 8 KiB `.rodata` LUT) and early
    12-byte MIME sniffing in `loadImage`.
  - `file_ops` (100B): `3.95 -> 4.32 GB/s` (**`1.09x`**) plus 64 KiB copy buffer, Linux
    `copy_file_range` fast path, and lazy `ensureParentDir` on `error.FileNotFound`.
  - `stat` & `find_symbol`: 0-heap 64 KiB streaming line count in `stat` (saves up to 4 MiB
    arena RSS + 1 `fstat`), and reusable scratch buffer + early 4 KiB NUL sniff in
    `find_symbol`.
  - All-28-tools concurrent sweep: `28B` in **`2.95 s`** (`9.49 GB/s`, **`1.22x`**) and
    `280B` in **`29.46 s`** (**`9.50 GB/s`**, **`1.24x`**, flat `14.30 MB` VmHWM).

## [0.61.0] - 2026-12-12

### Changed

- **1-frame peak RSS cut to `448 kB` (`0.44 MB`, down `-80 kB`) with all 28 tools**
  (`src/clispec.zig`, `src/acp.zig`, `src/main.zig`, `src/linux-x86_64.ld`):
  - Moved cold `clispec` schema descriptions, `acp` mode/configOptions templates, `skill`
    schema, and opt-in disabled error strings into `.rodata.cold` via `chat.coldBytes`,
    shrinking `.rodata.hot` to `0x00fd20` (strictly below the 64 kB kernel readahead
    window) and saving an entire 64 kB page-readahead window on every startup.
  - Default `ReleaseSmall` peak RSS: **`448 kB`** (1 frame, samples down to `432 kB`),
    **`576 kB`** (5,000 frames, down to `452 kB`), **`960 kB`** (50,000 frames, down to
    `828 kB`).
- **Core SSE streaming `11.9x` faster (`138.36M frames/s` / `6.78 GB/s`)** (`src/stream.zig`):
  - Shared 23-byte inline prefix dispatch (`eqlLit`), single-SIMD-load overlapping ASCII
    string validation, zero-allocation `applyCompactToolCall` fast path, and `noinline`
    slow-path split (removing a 3.7 KB stack frame from hot `applyFrame`).
  - `sse_content` (100B): `0.57 -> 6.78 GB/s` (`175.82 s -> 14.75 s`, **`11.89x`**, peak
    `6.98 GB/s`, flat `1.64 MB` RSS).
  - `sse_tool_args` (100B): `0.28 -> 1.34 GB/s` (`352.34 s -> 74.58 s`, **`4.79x`**, peak
    `1.43 GB/s`, flat `0.96 MB` RSS).
- **SIMD speedups across `multi_edit`, `bash`, `edit`, and `fetch`** (`src/tool.zig`,
  `src/fetch.zig`):
  - `multi_edit` (100B): `1.18 -> 4.70 GB/s` (`84.96 s -> 21.28 s`, **`3.98x`**) via
    64-byte (4x16) SSE2 single-anchor `indexOfPosSimd`.
  - `bash` (100B): `1.10 -> 3.16 GB/s` (`31.67 s` @ 100B, **`2.87x`**) via fused 32-byte
    SSE2 pre-filter (`scanCommandSafety`) and branchless `scanCleanC2Simd`.
  - `edit` (100B): `6.41 -> 12.63 GB/s` (`15.60 s -> 7.92 s`, **`1.97x`**).
  - `fetch`: `0.79 -> 0.93 GB/s` on ultra-dense synthetic HTML (**`1.18x`**, 99.7% fewer
    indirect branches via 64-entry perfect-hash `tag_table64` & SWAR tag scanner) and
    **`3.31 GB/s`** (**`1.75x`**) on prose-heavy HTML.
- **28-tool concurrent sweep reaches `7.67 GB/s` aggregate across `280B` bytes**
  (`docs/benchmarks/`, `docs/charts/tools/`):
  - `28B` aggregate: **`3.76 s`** (`7.45 GB/s` agg, `14.26 MB` RSS).
  - `280B` aggregate: **`36.51 s`** (**`7.67 GB/s`** agg, peak `7.88 GB/s`, flat `14.28 MB` RSS).

## [0.60.0] - 2026-12-12

### Changed

- **Peak RSS cut by 37.8% at 50,000 frames (under 1 MB!)** (`src/session.zig`, `src/main.zig`,
  `src/linux-x86_64.ld`):
  - Added zero-allocation streaming `session.saveConversationWithTail` (4 KiB stack writer) so
    terminal one-shot answers stream `<id>.msgs.json` directly to disk without allocating a
    duplicate heap copy of the response in `msgs`.
  - Reordered `.rodata.str1.1` to the tail of `.rodata.hot` in `src/linux-x86_64.ld` so hot
    rodata tables stay inside the first 64 kB kernel readahead window.
  - Default `ReleaseSmall` peak RSS dropped to **`528 kB`** (1 frame, down to `496 kB`),
    **`576 kB`** (5,000 frames, `-72 kB`), **`960 kB`** (50,000 frames, **`-584 kB` / `-37.8%`**),
    and **`1,712 kB` (1.67 MB)** with every opt-in feature enabled (`-72 kB`).
- **SIMD & fast-path CPU speedups across 6 more tools** (`src/tool.zig`, `src/outline.zig`,
  `src/lsp.zig`, `src/image.zig`, `src/fetch.zig`):
  - **`todo` (`16.2x`)**: `0.24 -> 3.88 GB/s` (100B in `25.75 s` vs `416.99 s`; `1.23 us`, `261.6K ops/s`).
  - **`bash` (`6.1x`)**: `0.18 -> 1.10 GB/s` (`9.09 s` @ 10B, peak `1.15 GB/s`).
  - **`lsp` (`3.12x`)**: `0.81 -> 2.53 GB/s` (100B in `39.52 s`; `1.33 us`, `715.0K ops/s`).
  - **`outline` (`2.64x`)**: `1.30 -> 3.43 GB/s` (100B in `29.12 s`; `4.62 us`, `205.5K ops/s`).
  - **`image` (`1.85x`)**: `1.03 -> 1.91 GB/s` (100B in `52.43 s`; `8.27 us`, `112.6K ops/s`).
  - **`fetch` (`1.11x`)**: `0.71 -> 0.79 GB/s` (`12.61 s` @ 10B).
- **28-tool concurrent sweep reaches `280B` aggregate at `7.20 GB/s`** (`docs/benchmarks/`,
  `docs/charts/tools/`):
  - `28B` aggregate (`1B` x 28t): `6.30 s` (`4.44 GB/s`) -> **`3.90 s` (`7.17 GB/s`, `1.61x` faster)**.
  - `280B` aggregate (`10B` x 28t): **`38.88 s`** at **`7.20 GB/s` aggregate**, flat **`14.44 MB`** VmHWM.

## [0.59.0] - 2026-12-12

### Changed

- **Major Callgrind-guided SIMD and zero-DOM speedups across 5 tools** (`src/json_edit.zig`,
  `src/patch.zig`, `src/find_symbol.zig`, `src/tree.zig`, `src/file_ops.zig`):
  - **`json_edit` (`62x` throughput / `56x` median latency)**: replaced full `std.json.Value`
    DOM parse + `std.json.Stringify` re-serialization with a zero-DOM 16-byte SIMD byte-range
    JSON scanner (`skipWs`, `scanJsonString`, `skipJsonValue`, `findPointerStart`) and
    single-allocation splice emitter (`28.11 us -> 0.50 us`, `1,990,097 ops/s`; `0.06 GB/s`
    at 1B -> **`3.74 GB/s`** across full `1 -> 100B` in `26.74 s`).
  - **`apply_patch` (`10.9x` throughput / `6.9x` median latency)**: replaced full-file
    `splitLines` + per-line output copy with direct `(cur_line, cur_byte)` cursor tracking,
    32-byte SIMD newline-skipping, direct byte-slice hunk verification (preserving `+/-2`-line
    fuzz and `\ No newline at end of file`), and bulk `memcpy` of unchanged byte spans
    (`13.25 us -> 2.01 us`, `466,805 ops/s`; `1.03 -> 11.24 GB/s`, 100B in `8.89 s`).
  - **`find_symbol` (`5.2x` throughput / `4.1x` median latency)**: replaced full-file
    `outline.extractOutline` extraction with a single-pass, zero-temporary-allocation
    2x-unrolled 16-byte SIMD query-first scanner (`indexOfPosCountLines`) and inline
    per-line signature classification (`18.65 us -> 4.60 us`, `204,979 ops/s`; `0.84 -> 4.40 GB/s`,
    100B in `22.73 s`).
  - **`tree` (`1.77x` throughput / `1.94x` median latency)**: single-capacity-check direct
    pointer writes, inline small-string copy (`<=32 B`), and 200-byte `digit_pairs` size
    formatter (`5.14 us -> 2.65 us`, `358,307 ops/s`; `1.29 -> 2.29 GB/s`, 100B in `43.75 s`).
  - **`file_ops` (`1.53x` throughput / `1.84x` median latency)**: O(1) first-byte guard plus
    branchless 16-byte SIMD `@min` (`pminub`) NUL scan in `validatePath` (`6.57 us -> 3.58 us`,
    `242,551 ops/s`; `2.59 -> 3.95 GB/s`, 100B in `25.29 s`).
- **28-tool concurrent sweep `3.85x` faster & 28/28 tools reach `100B`**
  (`docs/benchmarks/`, `docs/charts/tools/`):
  - All 28 tools now complete full `1 -> 100B` sweeps at O(1) flat memory (~3.6 MB).
  - 28-thread concurrent `28B` aggregate sweep dropped from `24.25 s` (`1.15 GB/s`) to
    **`6.30 s` (`4.44 GB/s` aggregate, peak `4.50 GB/s`, flat `14.50 MB` VmHWM)**.
- **Refreshed `src/linux-x86_64.ld`**: default peak RSS at **`532 kB`** (1 frame),
  **`648 kB`** (5,000 frames), **`1,544 kB`** (50,000 frames), and **`1,784 kB` (1.74 MB)**
  with every opt-in feature enabled.

## [0.58.0] - 2026-12-12

### Added

- **11 new zero-RSS-overhead built-in tools** (`src/glob.zig`, `src/tree.zig`,
  `src/read_many.zig`, `src/diff.zig`, `src/patch.zig`, `src/json_edit.zig`,
  `src/memory.zig`, `src/file_ops.zig`, `src/stat.zig`, `src/find_symbol.zig`,
  `src/think.zig`):
  - `glob`: iterative non-backtracking glob matcher (`*`, `?`, `**`) with fast-path
    prefix/suffix matching (`1.43 GB/s` @ 100B), skipping VCS/build/hidden/credential paths.
  - `tree`: bounded ASCII directory tree renderer with configurable depth/entry cap and
    optional file sizes (`1.29 GB/s` @ 100B).
  - `read_many`: single-pass batched multi-file reader with per-file line ranges, shared
    byte budget, and per-file credential refusal (`3.57 GB/s` @ 100B).
  - `diff`: SIMD byte-windowed + Wyhash-accelerated Myers unified diff generator
    (`1.93 GB/s` @ 100B, bounded fallback above 8,192 changed lines).
  - `apply_patch`: zero-copy unified diff parser and atomic multi-file applier with
    `+/-2`-line fuzz and `\ No newline at end of file` support (`1.03 GB/s` @ 100B).
  - `json_edit`: generic RFC 6901 JSON Pointer reader/editor (`get`, `set`, `delete`,
    `append`, `~0`/`~1`, `/-`) working on `.json`, `.ipynb`, `package.json`, and configs.
  - `memory`: persistent per-project notes in `.microagent/memory/<key>.md` (`list`,
    `get`, `set`, `delete`, mode `0600`) with SIMD secret-detection guard (`4.78 GB/s` @ 100B).
  - `file_ops`: native `mv`, `cp`, `rm`, and `mkdir` without spawning `/bin/sh`, honoring
    credentials and sandbox writable roots (`2.59 GB/s` @ 100B).
  - `stat`: file/directory metadata (`kind`, `size`, `mode`, `mtime`, `symlink_target`,
    and 16-byte SIMD line counter at `5.87 GB/s` @ 100B).
  - `find_symbol`: repo-wide symbol definition search reusing `src/outline.zig` across
    all supported languages (`0.84 GB/s` @ 10B, no LSP required).
  - `think`: zero-alloc structured reasoning scratchpad (`19.15 GB/s` @ 100B).
- **3 new opt-in zero-cost tools** (`src/bg_process.zig`, `src/http_tool.zig`,
  `src/ask_user.zig`, `src/config.zig`):
  - `bg_process = true`: O(1) 8-slot background process manager (`start`/`logs`/`list`/`stop`)
    with 32 KiB ring buffers and isolated process-group cleanup (`12.73 GB/s` @ 100B).
  - `http = true`: minimal `GET`/`POST`/`PUT`/`DELETE`/`PATCH`/`HEAD` HTTP client reusing
    SSRF protection (`fetch.isBlockedHost`) with optional `allow_loopback` (`16.35 GB/s` @ 100B).
  - `ask_user = true`: interactive clarification prompt with numbered choices on TTY / `--repl`
    and automatic refusal in headless runs (`11.35 GB/s` @ 100B).
- **28-tool `1 -> 100B` benchmark suite and Callgrind profiles** (`bench/tools.zig`,
  `bench/concurrent_all.zig`, `bench/gen_tool_docs.py`, `docs/benchmarks/`,
  `docs/charts/tools/`):
  - All 28 tools benchmarked across `1 -> 100B` (30 SVGs, 31 Markdown docs) plus a
    28-thread concurrent sweep (`28B` aggregate in `24.25 s`, `1.15 GB/s`, flat `14.49 MB` RSS).

### Changed

- **Ultra-terse tool schemas** (`src/main.zig`): compressed all 21 built-in and 6 opt-in
  tool definitions to the fewest words and letters possible (~65% fewer schema bytes per
  tool) while preserving required defaults (`bash.timeout_ms`, `git.limit`).
- **Callgrind-guided optimizations & linker layout** (`src/glob.zig`, `src/diff.zig`,
  `src/linux-x86_64.ld`):
  - `glob.matchGlob`: `6.3x` faster (`62.49 us -> 9.97 us`, `0.25 -> 1.43 GB/s`) via O(1)
    prefix/suffix fast paths for `**/*.ext`, `dir/**`, and `dir/**/*.ext`.
  - `diff.unifiedDiff`: `3.5x` faster (`24.83 us -> 7.04 us`, `0.55 -> 1.93 GB/s`) via SIMD
    byte-level prefix/suffix windowing before line splitting.
  - Refreshed `src/linux-x86_64.ld` via LLD `--Map`, Lackey, and native `INT3` probing:
    default peak RSS stays flat at **`528 kB`** (1 frame), **`652 kB`** (5,000 frames), and
    **`1,548 kB`** (50,000 frames) — **0 kB regression** across 14 new tools — with
    all-features-on RSS at **`1,724 kB` (1.68 MB)**.

## [0.57.0] - 2026-12-12

### Added

- **Opt-in scoped `subagent` tool via self-exec** (`src/subagent.zig`, `src/config.zig`,
  `src/tool.zig`, `src/main.zig`):
  - Enable via `subagent = true` in `config.toml` (off by default, 0 kB RSS overhead when disabled).
  - Spawns a child `microagent` with isolated context, capped turn budget (`1..32`, default `8`),
    timeout kill in an isolated process group, and `MICROAGENT_SUBAGENT_DEPTH` nesting limit
    (max depth 2) to prevent recursive fork bombs.
- **Opt-in lightweight `[lsp]` diagnostics tool** (`src/lsp.zig`, `src/config.zig`,
  `src/tool.zig`, `src/main.zig`):
  - Configure `[lsp]` (`command = "zls"` / `pyright-langserver --stdio` / `rust-analyzer`,
    `timeout_ms = 10000`) in `config.toml` (unconfigured by default, 0 kB RSS overhead).
  - Queries compiler/type diagnostics over bounded stdio JSON-RPC (`Content-Length` framing) with
    a single-pass 16-byte SIMD `textDocument/publishDiagnostics` parser (`4.17 us` per 4 KiB
    frame, `0.74 GB/s`).
- **All-features-on benchmark and 14-tool `1 -> 100B` benchmark suite**
  (`bench/memory_all_features.py`, `docs/benchmarks/`, `docs/charts/tools/`):
  - Expanded `bench/memory_all_features.py` to enable every opt-in feature simultaneously
    (Landlock sandbox, `AGENTS.md`, `SKILL.md`, live HTTP MCP, OTLP OTEL, `[hooks]`, `fetch`,
    `subagent`, `[lsp]`, `--image`, `--output-schema`, `--output-file`, `deny_commands`,
    and session logs).
  - Added `1 -> 100B` per-tool benchmark docs and SVGs for `outline`, `fetch`, `image`,
    `subagent`, and `lsp`, and expanded the concurrent all-tools benchmark to all 14 tools.

## [0.56.0] - 2026-12-12

### Added

- **Built-in `outline` tool** (`src/outline.zig`, `src/tool.zig`, `src/chat.zig`, `src/main.zig`):
  - Zero-dependency multi-language symbol outline and repo-map tool (`Zig`, `Rust`, `Go`, `C/C++`,
    `Python`, `JS/TS`, `Shell`, `Markdown`) emitting compact `L<line>: <signature>` summaries for
    single files or bounded directory trees while refusing credential paths.
  - Eligible for parallel read-only tool batching; cold-guarded for zero default-run RSS overhead.
- **Opt-in built-in `fetch` tool** (`src/fetch.zig`, `src/config.zig`, `src/tool.zig`, `src/main.zig`):
  - Enable via `fetch = true` in `config.toml` (off by default, 0 kB RSS overhead when disabled).
  - Zero-libc HTTP/HTTPS GET with SSRF protection (blocks loopback, RFC1918, link-local, CGNAT,
    multicast, IPv4-mapped IPv6, and `.local`/`.internal` hostnames across redirect hops),
    bounded body reads, and a 16-byte SIMD HTML-to-text extractor (`0.65 GB/s`, 2.93x faster
    after Callgrind profiling).
- **Multimodal `--image <path>` flag** (`src/image.zig`, `src/main.zig`, `docs/microagent.1`,
  `docs/usage.md`):
  - Repeatable flag (up to 8 attachments) that validates magic bytes (`PNG`, `JPEG`, `WebP`,
    `GIF`, 10 MiB cap), base64-encodes data URIs, and emits OpenAI `image_url` content parts,
    guarded on `image_count != 0` so text-only runs pay 0 kB.
- **14-tool microbenchmarks and concurrent `1 -> 100B` harness** (`bench/tools.zig`,
  `bench/concurrent_all.zig`, `build.zig`):
  - Added `outline`, `fetch`, `image`, `subagent`, and `lsp` kernels to both `bench-tools` and
    `bench-concurrent-all` (14 barrier-synchronized threads, flat 9.05 MB `VmHWM` through 10B).
  - Callgrind-guided SIMD optimizations cut `lsp.formatPublishDiagnostics` by 3.68x
    (`15.46 us -> 4.17 us`) and `fetch.stripHtmlToText` by 2.93x (`63.65 us -> 22.74 us`).

## [0.55.0] - 2026-12-12

### Added

- **Session resume and fork** (`src/session.zig`, `src/main.zig`, `docs/microagent.1`,
  `docs/usage.md`):
  - Completed runs persist their conversation snapshot beside the JSONL log as
    `<id>.msgs.json` (`0600`, atomic replace via `session.saveConversation`), pruned
    alongside its sibling `.jsonl` log.
  - `--resume <id|last>` restores a saved conversation (`last` selects the most recent
    snapshot) and reopens `<id>.jsonl` for appending.
  - `--fork <id>` restores a saved conversation into a fresh session log. Using both
    `--resume` and `--fork` together, or passing either to `microagent acp`, is rejected.
- **Lifecycle hooks** (`src/hooks.zig`, `src/config.zig`, `src/main.zig`, `docs/usage.md`):
  - Opt-in `[hooks]` table in `config.toml` supporting `pre_tool`, `post_tool`, `on_edit`,
    `on_stop`, and `timeout_ms` (default `10000`, range `1..=600000`).
  - Hooks execute via `/bin/sh -c` in an isolated process group with `MICROAGENT_HOOK_EVENT`,
    `MICROAGENT_TOOL_NAME`, `MICROAGENT_TOOL_ARGS` (clamped to 4 KiB), and
    `MICROAGENT_TOOL_OUTCOME` exported on the scrubbed tool environment.
  - A non-zero `pre_tool` exit blocks tool dispatch and returns the hook output as a tool
    error (`error: blocked by pre_tool hook: ...`). Parallel read-only batching is disabled
    when `pre_tool` or `post_tool` is configured so hooks run in deterministic order.
  - All new code is cold-guarded (`noinline` + `@branchHint(.cold)`) for zero default-run
    RSS regression when unconfigured.
- **Nonblocking kernel writeback with `fsync` config toggle** (`src/net.zig`,
  `src/session.zig`, `src/config.zig`, `src/main.zig`, `config.example.toml`):
  - Default `fsync = false` uses the Linux kernel page-cache writeback cache (atomic
    temp-file write + `rename()` without blocking on disk barriers), eliminating
    synchronous `fsync()` stalls on `write`, `edit`, `multi_edit`, and session logs; set
    `fsync = true` in `config.toml` for strict power-loss durability.

## [0.54.0] - 2026-12-12

### Added

- **Parallel read-only tool calls** (`src/main.zig`): contiguous batches of 2–16 read-only
  calls (`read`, `search`, `git`, `skill`, and non-rewrite `ast`) execute concurrently
  over `std.Io.Group` + `chat.LockedArena` inside `runTurnTools`, while recording tool
  outputs, usage, telemetry, and ACP events in deterministic original call order.
- **Structured output and atomic answer capture** (`src/main.zig`, `docs/microagent.1`,
  `docs/usage.md`):
  - `--output-schema <file>` validates a JSON Schema object (up to 256 KiB) and emits
    `response_format` (`json_schema`, `strict: true`) in the request prefix.
  - `--output-file <path>` extracts the final assistant answer and writes it atomically
    via `net.writeFileAtomic`, honouring sandbox `writable_roots` when enabled.
- **Per-tool microbenchmark & 10 → 10B scale sweep suite** (`bench/tools.zig`,
  `bench/flamegraph.py`, `build.zig`): `zig build bench-tools -Doptimize=ReleaseFast`
  benchmarks all 9 built-in tools, `zig build bench-tools-sweep -Doptimize=ReleaseFast`
  sweeps all 9 tools from 10 to 10,000,000,000 bytes in 10x steps, and
  `bench/flamegraph.py` converts Valgrind Callgrind traces into SVG flamegraphs.

### Changed

- **Flamegraph-driven tool hotpath optimizations** (`src/tool.zig`, `bench/tools.zig`):
  - `bash` command-safety scanners (`credentialInCommand`, `credentialWordIn`,
    `deniedInCommand`): 32-byte SIMD pre-scans, 256-byte separator LUTs, 128-bit ASCII
    first-char mask, and single-pass tokenization cut 10B sweep time **14.0x–17.0x**
    (`49.7 s @ 1B → 3.55 s @ 1B` / `29.18 s @ 10B`, `0.02 → 0.34 GB/s`).
  - `edit` & `multi_edit` (`applyEditImpl`): 32-byte SIMD first+last-byte substring
    search (`indexOfPosSimd`) speeds up `edit` **7.25x** (`10.43 s → 1.44 s` at 10B,
    `6.95 GB/s`) and `multi_edit` **8.94x** (`40.18 s → 4.50 s` at 10B, `2.22 GB/s`).
  - `todo` (`tryFastToolTodo`): zero-DOM streaming JSON parser/formatter speeds up
    10B sweep **5.97x** (`129.7 s → 21.72 s`, `1.38 us` median for 2 items).
  - `git` & `search`: single-pass `countNewlinesSimd` cut and pre-sized blame redaction.
- **README charts & documentation sync** (`docs/charts/*.svg`, `README.md`,
  `docs/performance.md`, `docs/benchmark.md`, `bench/memory_all_features.py`): switched
  `memory-footprint.svg` to a true linear scale with sub-MB and all-features-on (`1,436 kB`
  / `1.40 MB`) bars and callouts, updated `v0.54.0` `ReleaseSmall` peak RSS to **408 kB**
  (`0.40 MB`, `-65%` vs `v0.42.0`) for 1 frame, **700 kB** (`0.68 MB`) for `--version`, and
  **1,436 kB** (`1.40 MB`) with every opt-in feature enabled simultaneously, fixed unlabeled
  log bars in `billion-scale.svg`, recovered the 38.05% HTTP reader thread in
  `flamegraph-loopback.svg` for 100% Ir coverage, and synced all README/doc claims to
  `v0.54.0`.

## [0.53.0] - 2026-12-12

### Changed

- Flamegraph-driven SSE hotpath cuts (`src/stream.zig`, `src/linux-x86_64.ld`,
  `docs/charts/flamegraph-loopback.svg`, `docs/todo.md`):
  - Eliminated the 6.08% `memset` in `FastFrameParser.parseRoot` by initializing only
    active header fields instead of zeroing the full `FastFrame` struct (`usage` +
    `tool_calls`).
  - Guarded `chat.recordServed` in `applyDeclared` on `ff.model != null or
    ff.system_fingerprint != null`, eliminating 1.93% overhead on frames without model
    metadata.
  - Extended `plainDelta` to match both compact (`{"choices":[{"delta":{"content":"`)
    and colon-spaced (`{"choices": [{"delta": {"content": "`) JSON frames.
  - Cuts total retired instructions on a full 5,000-frame loopback run (`ReleaseFast`,
    Valgrind Callgrind) from **6.99 M → 4.50 M Ir** (**-35.7%** vs `v0.52.0`, **-83.3% /
    6.0x** vs the 27.0 M baseline), while holding `make memory` peak RSS at **468 / 536 /
    920 kB** (`1 / 5k / 50k` frames).
  - Documented zero-footprint roadmap candidates in `docs/todo.md`.

## [0.52.0] - 2026-12-12

### Changed

- Billion-scale hotpaths & `.hot` compaction (`src/stream.zig`, `src/chat.zig`, `src/skill.zig`,
  `src/main.zig`, `src/linux-x86_64.ld`):
  - Eliminated 112-byte `FastUsage` stack zeroing per SSE frame, removed redundant BOM
    stripping in `applyDeclared`, bypassed `std.json.Value` boxing and index parsing via
    `applyCallDeltaIdx`, upgraded `scanAsciiJsonString` to signed `i8` SIMD, and skipped
    `ArenaAllocator.reset` in `applyStreamLine` when zero scratch bytes were allocated
    (1,000,000,000 SSE content frames in **36.09 s** / **27.71 M frames/s** / **1.36 GB/s**
    at **1.63 MB** flat peak RSS).
  - Gated `\n`/`\t`/`\r` SIMD comparisons in `chat.firstNonAnswerSafe` behind a non-zero
    printable mask, boosting `chat.terminalSafeAnswer` on 1 GB from **14.42 GB/s → 22.58 GB/s**
    (**+56.6%**).
  - Removed 46.6 kB of zero-work cold code from `.hot` (`250.3 kB → 203.7 kB`): skipped
    `config.parse(arena, "")` on empty config, guarded `telemetryConfig` (`hasOtelEnv`),
    `mcp.withKeys`/`connect`/`shutdown`, and `skill.discover`/`sortByName` on empty inputs,
    and outlined `readerDecompressingCold`, `retryBadRequest`, and `runTurnTools` (from
    `finishTurn`). Refreshed `src/linux-x86_64.ld`, dropping `make memory` peak RSS to
    **468 kB** (1 frame), **536 kB** (5,000 frames), and **920 kB** (50,000 frames).

## [0.51.0] - 2026-12-12

### Fixed

- Restore source references for release validation. This build includes the reasoning retry fix from the unpublished 0.50.0 build.

## [0.50.0] - 2026-12-12

### Fixed

- When an endpoint explicitly requires reasoning, retry without the disable request and retain cache settings, temperature and routing.

## [0.49.0] - 2026-12-12

### Changed

- Sub-500 kB peak RSS & `.rodata.hot` / `.hot` compaction (`src/chat.zig`, `src/setup.zig`,
  `src/update.zig`, `src/clispec.zig`, `src/mcp.zig`, `src/main.zig`, `src/linux-x86_64.ld`):
  - Computed `setup.templateExtra()` at compile time, eliminating the 13.7 kB duplicate copy
    of `config.example.toml` from `.rodata.str1.1` (and from the binary).
  - Promoted `chat.coldBytes` to a shared helper placing cold usage text, CLI schema
    descriptions, bundled MCP preset descriptions/schemas, and budget/verification prompts
    into `.rodata.cold`, shrinking `.rodata.hot` from 80.4 kB to **59.4 kB** (under one
    64 kB Linux readahead window, cutting `.rodata` RSS from 128 kB to **64 kB**).
  - Outlined cold subcommand and `help <subcommand>` dispatch out of `runMain` into
    `noinline` `@branchHint(.cold)` helpers (`runSubcommand`, `runHelpSubcommand`),
    shrinking `.hot` and refreshing `src/linux-x86_64.ld` with Valgrind Lackey plus native
    multi-threaded `INT3` profiling.
  - Drops `make memory` (`ReleaseSmall`, x86_64 Linux) peak RSS to **464 kB** (1 frame,
    -64 kB vs `v0.48.0` and -59.2% vs `v0.45.0`), **488 kB** (5,000 frames, -168 kB vs
    `v0.48.0` and -60.1% vs `v0.42.0`), and **920 kB** (50,000 frames, -120 kB vs `v0.48.0`
    and -42.8% vs `v0.42.0`).

## [0.48.0] - 2026-12-12

### Changed

- Startup & runtime RSS (`build.zig`, `src/linux-x86_64.ld`, `src/main.zig`):
  - Enabled `-fdata-sections` (`link_data_sections = true`) for `ReleaseSmall` x86_64 Linux,
    grouped 103 hot `.rodata.*` sections + `.rodata.str1.1` into `.rodata.hot` ahead of
    cold `.rodata`, moved 27.5 kB of cold `help_text`, `config_template`, and `acp_usage`
    literals into `.rodata.cold`, and refreshed `.hot` text placement. Drops `make memory`
    peak RSS by **440 kB** across every tier: **528 kB** (1 frame, -45.5% vs `v0.47.0`),
    **656 kB** (5,000 frames, -40.1%), and **1040 kB** (50,000 frames, -29.7%).
  - Added `shrinkAfterCompaction` (`msgs.shrinkAndFree` when capacity exceeds 4x the
    compaction limit) so huge context spikes do not pin excess memory across turns.
  - Gated startup `derivePromptCacheKey` on `sendsOpenAiCache` with direct hex formatting,
    computed `cacheTtl` once per `buildBody`, and added first-byte dispatch to model
    cache-capability checks.
- Tools, skills, MCP, and networking (`src/tool.zig`, `src/skill.zig`, `src/mcp.zig`,
  `src/net.zig`):
  - Unified `toolEdit`/`applyEdit` so edits run before `alreadyApplied` (only checked on
    `found == 0`), lazily hash `FileDigest` only on mutation, and use an O(1) single-match
    splice fast path (54–57% faster on 128 KiB edits).
  - Replaced `runCapped`'s 128 KiB stack chunks + extra copy with direct reads into `out[i]`
    up to the cap plus an 8 KiB total discard buffer (-93.8% stack), added a non-blocking
    `waitpid(..., WNOHANG)` fast path in `waitBounded`, and added 32-byte SIMD
    `countNewlinesSimd` in `readLines` (54% faster on 128 KiB LF files).
  - Captured `page_bytes` during MCP `scanFrame` (eliminating `tools/list` DOM
    re-stringification), allocated tool schemas directly into the arena, added an inline
    `PIPE_BUF` `writeStdio` fast path, removed redundant `statFile`/`fcntl` syscalls in
    `skill.load` (-60% pre-read syscalls), and added inline fast paths in `net.withDeadline`,
    `net.note`, `parsedUrlHost`, and `asciiLabelSuffix`.
- Chat, compaction, and sessions (`src/chat.zig`, `src/conversation.zig`, `src/session.zig`):
  - Interned standard `finish_reason` literals in a comptime pool with O(1) range check
    (zero heap allocations on standard reasons), upgraded JSON/terminal SIMD byte scanners
    to native vector width with signed-byte range tricks (+28–44% throughput), added a
    comptime `hex_val_table` in `percentDecode`, and unified `safeText`'s clean-prefix fast
    path.
  - Skipped un-shrinkable spans in `ToolIndex`, replaced division-loop `markerLen` with
    O(1) `@clz` + `pow10_table`, wrote elision markers directly in place, and added O(1)
    `endsWith` in `isElisionMarker` plus post-spike `spans.shrinkAndFree`.
  - Added fast `u64` timestamp parsing/formatting, direct `page_allocator` overflow (~2x
    lower peak memory at 10k+ logs), and O(N) introselect (`selectOldest`) in
    `pruneSessionsToShown`.

## [0.47.0] - 2026-12-12

### Changed

- Comptime precomputation & request building (`src/conversation.zig`, `src/main.zig`,
  `src/linux-x86_64.ld`):
  - Reused the comptime-escaped `system_message_json` prefix in `openConversation`
    whenever the system prompt starts with `system_prompt`, eliminating runtime JSON
    escaping of the 3.5 KB stock system prompt on every startup.
  - Added a comptime `digits_100` two-digit lookup table in `ToolIndex.formatElisionMarker`
    (cutting compaction of a 1 MB conversation to 2.27 ms, 3.19x faster than `v0.42.0`).
  - Added a direct default-tools fast path and inline `writeU64Decimal` in `writeBodyPrefix`,
    a stack `FixedBuffer` prefix path in `buildBody` (exact single allocation for the
    request body), and refreshed the Lackey-profiled `.hot` layout (416 sections,
    holding `make memory` at 968 / 1096 / 1480 kB).

## [0.46.0] - 2026-12-12

### Changed

- Memory & code layout (`src/linux-x86_64.ld`, `src/main.zig`, `src/stream.zig`):
  - Re-profiled Linux x86_64 `ReleaseSmall` hot text layout (`src/linux-x86_64.ld`)
    with Valgrind Lackey across 1-frame and 1,200-frame traces (418 hot sections
    including generic stdlib instantiations), dropping `make memory` peak RSS to
    **968 kB** (1 frame, -168 kB vs `v0.45.0`), **1096 kB** (5,000 frames,
    -128 kB vs `d426d0d`), and **1480 kB** (50,000 frames, -128 kB vs `d426d0d`),
    passing all three RSS budgets with zero variance.
  - Lazily initialized the 64 KiB REPL `stdin` buffer in `runMain` only when
    reading REPL input and trimmed `sendRequest`'s write chunk to 8 KiB on
    `io_scratch`, cutting `VmStk` from 340 kB to 204 kB (-40%) on one-shot runs.
  - Switched `appendStreamed` (`src/stream.zig`) to grow `result.content` in
    64 KiB linear steps past 64 KiB instead of 2x doubling, reducing peak RSS
    on long streaming responses.

## [0.45.0] - 2026-12-12

### Changed

- Single-pass fused conversation compaction (`src/conversation.zig`): pre-computes
  Pass 1 savings in `ToolIndex.compact` and fuses Pass 1 + Pass 2 into a single
  `@memmove` sweep (`elideCombined`) whenever Pass 2 is needed, halving memory
  moves on heavy compaction.
- Ranged file reads (`src/tool.zig`): added lazy `fstat` pre-reservation in
  `readLines` when a kept line spans a full 64 KiB chunk, eliminating arena
  doubling-ladder reallocations and copies on huge lines.
- HTTP streaming & request building (`src/main.zig`): merged disjoint 64 KiB
  `body_chunk` and `decompress_buffer` into one stack buffer in `streamChatOnce`,
  bypassed `readerDecompressing` on `.identity` responses, backed `prompt_state`
  with `std.heap.page_allocator` (4 KiB page granularity instead of `gpa`'s
  128 KiB slab), and precomputed `tools_json_last_brace` at comptime in
  `writeToolsJson`.

## [0.44.0] - 2026-12-12

### Changed

- Plain content SSE delta fast path (`src/stream.zig`): replaced `std.json.Scanner`
  in `plainDelta` with a zero-allocation `@Vector(16, u8)` SIMD prefix/suffix/ASCII
  check, outlined the `std.json.parseFromSliceLeaky` fallback into cold
  `applyDeclaredSlow`, and passed `FastFrame` by out-pointer to `parseRoot`. Cuts
  `stream content frame` `ReleaseFast` wall time to 1.88 ms (7.6x faster than
  `v0.42.0`, ~97% net CPU reduction) and drops 50,000-frame peak RSS to 1596 kB.
- Conversation compaction and message appending (`src/conversation.zig`): replaced
  `std.mem.print` in `ToolIndex.elide` with a direct integer-to-ASCII marker writer,
  added an early return when `removed == 0` at target, and pre-reserved buffer
  capacity in `appendMessage`.
- Prompt-cache span scanning (`src/main.zig`): vectorized `systemContentSpan` with
  `@Vector(16, u8)` and switched `lastContentSpan` to SIMD `std.mem.lastIndexOfScalar`.

### Fixed

- Refreshed source line citations in `docs/threat-model.md`, `docs/performance.md`,
  and `docs/usage.md` via `make check-refs FIX=1`.

## [0.43.0] - 2026-12-12

### Added

- `make memory` checks peak resident memory for short and long responses on x86_64 Linux.

### Changed

- Streaming borrows plain content from JSON frames, prints from the response
  buffer and reuses I/O worker storage. Reads no longer start a separate timer task.
- Single-prompt runs skip serializing the final answer when no later turn needs it.
  Conversation compaction now replaces old tool output in place using byte offsets
  recorded while escaping each result.
- Linux x86_64 ReleaseSmall builds group frequently used functions together
  to reduce resident memory on short requests.
- Stream frame parsing (`src/stream.zig`): added a single-pass, zero-allocation
  `@Vector(16, u8)` SIMD JSON fast path (`FastFrameParser`) and a stack-backed
  JSON object validator for tool arguments, falling back to `std.json` for
  `\uXXXX`, non-ASCII, or malformed frames.
- JSON and terminal escaping (`src/chat.zig`, `src/net.zig`): upgraded
  `writeJsonString`, `safeText`, `terminalSafe`, `terminalSafeAnswer`,
  `hasHeaderControlBytes`, and `allAscii` to `@Vector(16, u8)` SIMD scanning
  with batched `\u00xx` writes and a fast-reject check in `isInvisibleFormat`.
- File reading and editing (`src/tool.zig`): rewrote `readLines` to stream
  directly into a 64 KiB stack chunk with zero heap allocations during skipped
  offsets and no intermediate `rest` doubling buffer; replaced full-file
  snapshots and rereads in `toolEdit`/`toolMultiEdit`/`changedSinceRead` with
  a 32-byte Blake3 `FileDigest` and streaming hash verification (saving up to
  16 MB per edited file).
- Request building, MCP, ACP, and copy runtime (`src/main.zig`, `src/mcp.zig`,
  `src/acp.zig`, `src/copy.zig`, `build.zig`): wrote `buildBody` in a single
  allocation, cached pre-serialized per-server MCP `toolsJson` fragments,
  shared MCP HTTP/decompress buffers and bypassed decompression on `identity`
  responses, reused per-server MCP scratch arenas and cursor-based stdio
  framing, zero-copied single-text ACP prompts, upgraded `ReleaseSmall`
  `memcpy`/`memmove` to 16-byte SIMD (64 B/iter) with a SIMD `memset` export,
  and stripped unwind tables from `copy_module`.

### Fixed

- The instruction benchmark preserves the final newline in the embedded configuration
  and counts one test import block again.
- Per-turn (`turn_state`) and per-frame (`frame_arena_state`) arenas in
  `src/main.zig` are now backed by `std.heap.page_allocator` instead of the
  process-lifetime run arena, so `reset(.{ .retain_with_limit = ... })` and
  `deinit()` actually release excess memory back to the OS on long/REPL/ACP
  runs while keeping 4 KiB page granularity.
- `pruneSessionsTo` in `src/session.zig` no longer leaks filename copies and
  sort buffers into the process-lifetime run arena, uses a stack buffer for up
  to 256 session logs (temporary local arena beyond that), and skips sorting
  when no logs are expired or over the retention limit.
- `terminalSafeAnswer` in `src/chat.zig` no longer falls back permanently to
  byte-by-byte scanning after the first newline/tab/CR and no longer
  over-reserves 4x the input length in the arena.
- `readAgentsFile` in `src/main.zig` sizes its allocation from `fstat` instead
  of unconditionally reserving 128 KiB per instruction file, and `isEdit`
  fast-rejects non-rewrite `ast` calls and parses on a stack buffer before
  falling back to `page_allocator`.

## [0.42.0] - 2026-12-12

### Added

- `make lintenv` builds the pinned linter venv in gitignored `.scratch/lintenv`
  from `lint-requirements.txt`, the local spelling of CI's setup-linters step.
  `make preflight` now names it as the remedy for a missing `ruff`, `yamllint`
  or PyYAML instead of a global `uv tool install`.
- The Makefile now defaults `SOURCE_DATE_EPOCH` to the commit's author date
  for every build (not only `make sbom`), and `bench/portable.sh` pins
  `LC_ALL`, `TZ` and `SOURCE_DATE_EPOCH` for direct bench runs, so a build
  or measurement is a function of the source rather than the host clock
  and locale. The missing-`uv` remedy in `make lintenv` no longer suggests
  piping an installer into a shell.
- Text-only runs: a config that disables every built-in tool, with no skill or
  MCP tool, now runs instead of stopping with exit status 2. The request carries
  no `tools` member and the system message is `system_prompt_extra` (plus any
  repository instructions) without the coding-agent prompt, which described
  tools such a run does not have.
- OpenTelemetry export: with `OTEL_EXPORTER_OTLP_ENDPOINT` set, a run posts
  GenAI spans (`invoke_agent microagent`, `chat {model}`, `execute_tool {tool}`)
  and the `gen_ai.client.token.usage` and `gen_ai.client.operation.duration`
  histograms to `/v1/traces` and `/v1/metrics` as OTLP/HTTP JSON, with a valid
  `TRACEPARENT` as the root span's parent. Unset, nothing is sent. The
  `OTEL_*` variables were ignored before; now `OTEL_EXPORTER_OTLP_PROTOCOL`
  other than `http/json`, an `OTEL_TRACES_EXPORTER` or `OTEL_METRICS_EXPORTER`
  naming anything but `otlp` or `none`, or any other set
  `OTEL_EXPORTER_OTLP_*` variable but the logs ones, exits 2 naming it.
  A SIGINT or SIGTERM exports what is held, the root span ERROR naming the
  signal, before exiting 130; a failed ACP prompt marks the root span ERROR.
  `OTEL_EXPORTER_OTLP_HEADERS` is removed from every tool's environment, and
  `TRACEPARENT` and `TRACESTATE` are while export is on.

### Changed

- `make bench`, `make overhead` and `make gauntlet` now build `ReleaseSmall`,
  the shipped mode, instead of inheriting `OPT`, so an ambient
  `OPT=Debug` or `OPT=ReleaseFast` cannot put an unshipped mode's figures
  into a bench record with no sign on the row. A filtered
  `zig build test -Dtest-filter=...` (the edit loop) no longer compiles the
  program or runs `clispec_check`; the unfiltered run still does both.
- `make musl` now builds `ReleaseSmall`, the shipped mode, instead of
  inheriting `OPT`, for the same reason: the Harbor adapter runs that
  binary in scored containers, so an ambient `OPT=Debug` would have put
  an unshipped mode's binary where the shipped one is expected. The
  import-graph test now also refuses a module missing from the test
  collection block in `src/main.zig`, whose tests a filtered run would
  otherwise never collect.
- `make install` now builds `ReleaseSmall`, the shipped mode, instead of
  inheriting `OPT`, for the same reason, and `make check-hardening` now
  refuses a dynamically linked Linux asset, whose partial RELRO would
  otherwise pass as the full RELRO the fully static assets carry.
- `microagent --version` now names the build mode in its text line and in
  its JSON document (`optimize`), and `make check-binary` pins the shipped
  `ReleaseSmall` spelling, so a timing, benchmark or profile figure records
  the mode that produced it instead of reading as the shipped mode's whatever
  mode was on PATH. The direct-script reproductions in `docs/benchmark.md`
  and the Harbor adapter's `MICROAGENT_BINARY` row now say to build
  `ReleaseSmall`, and `bench/overhead.sh` warns when a `microagent` on PATH
  names another mode. The packed mode shape and its line buffer carry
  compile-time size checks, so the byte-packed form cannot widen back to a
  word-wide backing integer whose every access is a whole-width load, shift
  and truncate.
- `make test-cli` now builds `ReleaseSmall`, the shipped mode, instead of
  inheriting `OPT`, and also runs the Harbor adapter tests
  (`integrations/harbor/test_summarize.py`,
  `integrations/harbor/test_agent_concurrency.py`), which no gate ran
  before. `bench/instructions.sh` now names `ReleaseFast` in its table
  header beside the figures it gates on, since that is the mode its test
  binaries are built in, not the shipped `ReleaseSmall`.

### Fixed

- `scripts/lint-lock.sh` reads a manifest's pins on macOS: its sed used
  the GNU-only `\?`, `\+` and bracketed `\t`, which BSD sed reads as
  literals, so every manifest read as pinning no package. It now uses
  `sed -E` with POSIX classes, matching the same lines.
- `bench/instructions.sh` finds the cached `options.zig` on macOS: it listed
  candidates with GNU `find -printf` and read versions with GNU sed's `T`,
  both refused there in silence, so every run asked for `zig build test`
  first. It now orders candidates with `ls -t` and reads the first version
  line with POSIX sed.
- `bench/overhead.sh` reads a harness's pong answer and token total under
  macOS awk again: an unparenthesized `print t == "" ? ...` was a syntax
  error there, the failure was swallowed, and every row read `no-answer`.
  Its tests now name an x86_64 host through a stand-in `uname`, so the CPU
  level scan cases run on arm64 runners too, and a stand-in answers the
  Linux-only `maxrss` probe so the answered control measures on macOS.
  The scan-signal check names an x86_64 host the same way.
  The check-man failure check accepts make's error line with or without
  the `Makefile:N:` location, which macOS's GNU make 3.81 leaves out.
- `--repl` no longer crashes on its second prompt with a session log open:
  the log's reused line buffer was grown from the per-prompt arena, which
  the REPL frees between prompts. It now grows from the arena the log was
  opened with.
- The unit tests build on macOS again: the CPU count for the threaded overlap
  tests called `sched_getaffinity`, which the standard library offers only on
  Linux, on every platform but Linux. Linux counts the affinity mask as before;
  elsewhere the count is the host's.
  The two setup save-lock tests, which feed answers through a Linux pipe,
  now skip there instead of reading the skip as a wrong error.
  The lazy MCP handshake deadline test no longer fits `/bin/sh` startup
  into a 40ms margin, which macOS runners never met: only `tools/list` is
  delayed (2s, against a 1s call deadline), and the exact request count
  it asserts is unchanged.
- A repository instructions file that is a named pipe no longer hangs
  startup: it is opened non-blocking, as skill files are, and refused as
  `NotFile`. The open had become a plain blocking one, which waited forever
  for a writer.
- `make check-assets` expects the `microagent X.Y.Z (ReleaseSmall)` line
  `--version` now prints, as `make check-binary` does; it refused every
  release build since the mode was added. Its mismatch message now shows the
  line the asset printed instead of a stray `ot`.
- CI's test jobs and the release gate install ripgrep 16.0.0 and ast-grep
  0.51.3, pinned by sha256 (`.github/actions/setup-delegated-tools`), before
  `make check-delegated-tools`; no runner had either, so the check refused
  every job. `make lint` no longer runs that check: the lint jobs run no
  tests, and `make check` still runs it before the suite.
- `make lint` passes again: the bench scripts, `scripts/check-targets.sh`
  and the Harbor tests are formatted and clear the pinned ShellCheck and
  Ruff checks (a dead `gate_cached_mode` in `bench/gauntlet.sh`, a masked
  pipeline status, over-long lines and over-branched functions), with no
  rule silenced.
- `bench/row.py` now refuses a blank `task` and a `result` outside the
  verdict spellings `bench/run.sh` passes (`pass`, `fail(check=…,agent=…)`
  and its harness errors), so a caller bug cannot commit a row to
  `bench/results.jsonl` that per-task and per-verdict totals silently drop;
  the test cases that passed an invented `ok` verdict now pass `pass`.
- The copy and clispec test binaries now take the same tracked file
  inputs as the main suites (`build.zig` names them on every Run step), so
  Zig no longer reuses their recorded pass after a file their tests read
  changes; `scripts/run-test.sh` now counts how many binaries were cached
  and repeats each re-ran binary's timed summary line, so a warm cache's
  silence is never read as a counted zero or a zero-second step.
- Test runs now count their skips out loud (`scripts/run-test.sh` repeats
  each `skipped:` reason and prints the total on every `make test`,
  `make test-sanitize` and `watch` run), and `make check` refuses a run
  whose `rg` or `ast-grep` is absent (`make check-delegated-tools`, also a
  CI step before the suite), so a green gate no longer passes over the
  search and ast delegation tests that skipped for want of a tool. The
  reproducibility check's dirty-tree probe now uses `--no-renames`, so a
  renamed build input is named rather than missed.
- A `clispec` test built through the bare name instead of through the `chat`
  module it already imports, so `make` stopped at compile time until the
  test runner happened to reach it; release builds no longer fail on it.
- `make install DESTDIR=...`, `make release-assets` and `make sbom` now
  stamp the mtimes of the files they stage from `SOURCE_DATE_EPOCH`, so a
  package built from `DESTDIR` or a tarball of `dist/` records the commit
  date instead of the minute the build ran; a live `make install` keeps
  its wall-clock mtime. `make lintenv` refuses an empty Python floor rather
  than naming no interpreter, and `bench/harbor.sh` and
  `bench/instructions.sh` pin `LC_ALL`, `TZ` and `SOURCE_DATE_EPOCH` like
  the other bench scripts when run directly.
- Sync the results file after `record_run_row` appends or repairs a row, and
  its directory when the call created the file, so a row reported as recorded
  survives a power loss; the Harbor adapter's `write_atomic` now syncs its
  staging file before the rename and its directory after it, the order the
  binary's own atomic writer uses.
- The test run steps now depend on the directory `src/` and name every
  `src/*.zig` file present at graph time, so adding a module no listed file
  changed re-runs the import-graph test instead of reusing a cached pass
  that never read the new file.
- `check-changelog-entry` now names the skip or the entry it read on every
  pass, so a green gate line shows the question was asked rather than an
  empty diff being mistaken for one.
- The three threaded tests in `src/clispec.zig` that skip on a one-CPU host
  or when no two jobs overlapped now print the reason they ran nothing,
  matching every other skip in the tree, so a skipped threaded proof is
  visible in the log rather than a silent pass.
- The workflow self-test now checks that the project cache key in
  `setup-zig` hashes exactly the non-`src/` inputs `build.zig` names for
  its test run steps (and `src/**` for the rest), so a path added to one
  list and not the other fails the gate instead of silently restoring a
  stale cache or missing every push.
- `bench/limit.py`'s one `type: ignore` now carries the `# because:` line
  `lint-python` asks for, so the gate reaches the ruff checks behind it
  on this tree instead of stopping at the marker pre-check.
- The contributor gate now reaches the checks behind its own pre-checks:
  every `noqa` and `type: ignore` in the Harbor tests carries the
  `# because:` line `lint-python` requires, `bench/test_scripts.py`'s
  `check()` delegates its Harbor block to a helper so it stays within the
  statement limit, the two files `ruff format` would rewrite are formatted,
  and the stale `src/*.zig:line` citations in `docs/threat-model.md` are
  rewritten by `make check-refs FIX=1`, so a fresh clone reaches a green
  `make check` instead of failing one gate step at a time.

- A response that failed after the provider reported usage (an error frame
  after the usage frame) now adds those counts to the stdout usage line and its
  session failure record; both read zero before.
- The session log's `elapsed_ms` starts at the attempt that answered. It used
  to include retry waits (a 429's `Retry-After`) and context-length refusals,
  so tokens per second read low after any retry.

## [0.41.0] - 2026-12-09

### Fixed

- Preserve tool-call IDs and names across blank metadata in argument deltas. Ignore
  unused indices and report why actual malformed calls were rejected.

## [0.40.0] - 2026-12-09

### Fixed

- Retry transient socket failures during incomplete request uploads and report
  the underlying error.

## [0.39.0] - 2026-12-09

### Fixed

- Apply the configured attempt limit and jittered Fibonacci backoff to retryable
  provider failures, including dropped connections and early stream errors.

## [0.38.0] - 2026-12-09

### Added

- Read large prompts from a file or stdin with `--prompt-file`.

### Changed

- Base conversation compaction on the selected model's context window, using
  provider metadata or config. Start at 80% by default, with a per-model
  `compaction_ratio` override.
- Accept up to 32 MiB of prompt text on each REPL line and in each ACP prompt.

## [0.37.0] - 2026-12-08

### Changed

- `systemText` now places operator-global sections (`system_prompt_extra`,
  `SKILLS`, disabled tools) ahead of directory-specific ones (`cwd` and
  `AGENTS.md`), and MCP `readTools` sorts each server's tools by `exposed`
  name, extending the shared KV-cache prefix across directories and runs.
- Explicit `cache_control` markers now also attach to the last `tools` entry,
  split the `system` message at the `cwd` boundary so the global prefix
  caches independently of `cwd`/`AGENTS.md`, apply to Gemini models as well
  as Claude, place a sliding `cache_control` breakpoint on the trailing
  `user`/`tool` message when top-level `cache_control` is shed, and fall
  back to omitting `"ttl"` on HTTP 400 before dropping markers.
- ACP `sessionServers` sorts client-supplied MCP servers by name for
  deterministic `tools` prefix ordering.
- OpenAI models (`gpt-4o`, `gpt-4.1`, `gpt-5`, `o1`, `o3`, `o4`) now send a
  deterministic `prompt_cache_key` (and `prompt_cache_retention: "24h"` on
  `gpt-4.1`/`gpt-5`/`o3`/`o4` when `prompt_cache = "1h"`), shedding on 400.
- `provider_order` and `provider_fallbacks` config keys emit OpenRouter
  `provider` routing preferences for sticky upstream KV-cache routing.
- `compactMessagesAt` compacts to a quarter of `conversation_soft_limit`
  (100 KB) instead of half (200 KB), reducing how often compaction
  invalidates the cached suffix.

## [0.36.0] - 2026-12-08

### Added

- Fuzz harnesses, through `std.testing.fuzz`, for two untrusted-input paths
  that had none: an MCP `tools/call` result's `structuredContent` beside its
  `content` blocks, held to the tool-output cap on a codepoint boundary and
  to its uncut payload read back as the value the server wrote; and the
  trim every environment value and flag value passes through, held to
  keeping its interior bytes and to taking nothing a second pass would;
  and a whole tool call for the file tools that spawn no process (`read`,
  `todo`, `write`, `edit`, `multi_edit`), dispatched through `runTool` and
  held to its pair across the sandbox: a credential behind an ordinary name
  or a link is neither returned nor changed, and a refusal leaves the files
  it named as they were. Each runs its corpus on every `zig build test`.
- Session log records now carry the `turn`, `http_status` and `attempts`
  fields and the turn's `tool_calls` (name, outcome, elapsed milliseconds)
  that the 0.34.0 entry announced, plus a `turn` on failure records, so a
  log reader can correlate a record with its tool outcomes and retries.
- A terminal run now leaves one summary line on stderr when it ends:
  `microagent: run answered in 1834ms (2 turn(s), 0 failed tool(s), 910
  prompt / 18 completion / 928 total tokens)`, with the ending word
  (`answered`, `cut_off`, `max_tokens` or `refusal`), elapsed
  milliseconds, turn and failed-tool counts and cumulative usage, so a
  supervisor reading stderr alone can tell a finished run from one stopped
  at a ceiling. Before, a clean run left stderr empty. A run that errors
  instead ends with `microagent: the run against <url> failed after <ms>ms:
  <error>`. ACP prompts keep their own prompt line and gain no second
  summary.
- Memory bounds now apply to what a run keeps: ACP sessions are capped at
  1024 (past the bound the oldest live session is dropped with a line on
  stderr saying so) and a run retains at most 1024 skills (past the bound
  the rest of a root is not read, and the run is told where it stopped).
  Before, both grew without a bound.

### Changed

- The tool-result cap, its truncation note and failure classification, and
  the terminal escaping for provider error bodies now live in `chat`, beside
  the turn types and the other diagnostic escaping they classify and escape,
  so `mcp` and the agent loop read one result shape from the leaf module
  instead of reaching into the tool module for it. No behavior change.

### Fixed

- `make lint-python` no longer refuses a covered `noqa` in
  `bench/test_scripts.py` and now asks a `because:` reason of a
  `# type: ignore` as it already did of a `noqa`; the pydocstyle rules the
  tree passes and the Django/gettext rule groups are now enabled in
  `ruff.toml`, so a new docstring shape or Django/gettext call is linted
  rather than passing unchecked.
- The `setup` rollback copy `<path>.bak` is tightened to 0600 before and after
  the atomic write, which carries an existing destination's mode over: a loose
  or fresh `.bak` previously kept the previous config, api key included, at
  0644. A tighten that fails beside a readable `.bak` keeps no copy.
- `make install` to a live prefix now keeps the binary it replaces as
  `microagent.prev` beside it (the way `microagent update` keeps `<path>.prev`)
  and fsyncs the staged binary before the rename and its directory after, so a
  bad install rolls back with no rebuild and a power loss cannot leave the
  installed name over unsynced bytes. A DESTDIR staging install keeps no copy.
- A session store prune now stops after 10 age-window deletions per run and
  names the stop, so a clock set forward cannot empty the store in one pass;
  a later run continues the prune. Count-window deletions are unchanged.
- `make check-release` no longer runs `check-hardening`, which reads the
  built assets in `dist/` and so refused every tag on a clean checkout
  (including the release workflow's own runner) before anything was built.
  `check-assets` runs it after `release-assets`, where the assets exist.
- The ShellCheck download in `setup-linters` now bounds each attempt with
  connect and overall timeouts and refuses a runner without `sha256sum`
  instead of piping the digest check through a missing tool.
- The whole-tool-call fuzz harness named `resultFailed` without its
  module, so the tree did not compile; it now calls `chat.resultFailed`,
  as every other caller does.
- The published macOS assets now stamp macOS 13 (Ventura) as their minimum
  version instead of the pinned toolchain's default (today 15.0.0), which
  refused the file at exec on every older Mac with no version named: the
  `Makefile` pins the floor in the triples `release-assets` builds with
  (`MACOS_FLOOR`), and `make check-assets` reads the `LC_BUILD_VERSION`
  stamp back off each asset (`scripts/check-macos-floor.py`, covered in
  `bench/test_scripts.py`) so a compiler update cannot drift it silently.
- A re-issued `edit` or `multi_edit` on a CRLF file is now recognised as
  already applied instead of refused as not found: the resume check read the
  LF spelling the call carries against CRLF bytes, so a retry stranded on the
  first file of a batch whose first run had already landed.
- `make test` and `make check` now ask `python-floor` before the Zig suite
  runs, so a `python3` below the floor is refused by name up front instead of
  after the suite, and `make help` lists the target.
- A session store prune past the age window, or of more than one log at once,
  is named on stderr with both counts, as the usage reference already promised:
  a store emptied by a jumped clock now has a line to connect it to.
- `microagent setup` keeps the config it replaces beside the save as
  `<path>.bak` (0600, one copy), so a bad save rolls back by copying it back.
- Documentation corrected against the implementation: optimized builds
  (not only `make install`) require the exact Zig `build.zig.zon` pins;
  `fmt-check` covers only Zig, the Python format check being `lint-python`;
  the reproducible check does not vary output directories; the release
  job's attestation scopes were missing from the contributor guide; the
  man page's stdout claim is scoped to an ordinary run; and `make help`
  no longer lists `python-floor` twice or omits the Markdown and citation
  checks from `lint`.
- `microagent update` syncs the directory entry of the `<path>.prev` hard link
  it keeps, so the rollback copy it names is durable, not only its bytes.
- The release workflow now publishes its draft only after the read-back step
  has compared every asset against `dist/` and its sidecar, so a mismatch
  leaves a draft the next run can finish instead of a public release no run
  will replace. `scripts/lint-actions.sh` now asks a composite action's
  checkout for `persist-credentials: false` and refuses an attacker-writable
  `${{ }}` context (`github.event.*`, the head/base/ref names, `inputs.*`)
  interpolated into a `run:` body, where Actions substitutes before the
  shell parses and quoting the expansion quotes nothing.
- Benchmark harnesses named on the command line that are not on PATH now
  refuse the run (exit 2) instead of skipping them and exiting 0 with no
  rows, and a results file that cannot be locked refuses its row the same
  way, so a missing harness or an unlocked append cannot read as a
  completed measurement. A failing perl clock refuses its reading rather
  than falling through to the suspend-inclusive uptime clock, the
  `overhead` startup column fails its run when hyperfine measured nothing,
  and the Harbor summary refuses a mean whose unscored trials would drop
  out of its denominator.
- Tests that skip themselves now print the reason they ran nothing, instead
  of counting as a pass with no line naming the skip, so a green run that
  measured less says so where it ran.
- `make check-asset-run` on a host whose architecture the release does not
  publish (for example riscv64 Linux) no longer composes that architecture
  into a target name and reports running the published asset: `HOST_TARGET`
  is now set only for the two published architectures, so an unpublished
  host reads as one the release publishes nothing for, as `check-assets`
  already reported it.
- The changelog no longer lists a `0.21.0` release. No such version was
  tagged or published: `build.zig.zon` went from `0.20.0` to `0.22.0`, so
  the allocation and lint changes the phantom heading claimed ship in
  `0.22.0`, and the compare links now run from `0.20.0` to `0.22.0`.
  `make check-changelog-tags` now asks every released heading but the
  newest for its tag, and every version tag for its heading.

### Security
- A stdio MCP server's stderr is now piped and drained through the
  terminal escaping every other untrusted byte gets (`drainStderr`,
  `src/mcp.zig`), instead of inherited raw onto the operator's terminal,
  where a hostile or compromised server could repaint it or answer a
  terminal query.
- Doubled-separator and dot-component spellings of a process
  environment file under `/proc/self/environ` are refused like
  the plain spelling (`isProcfsCredential`, `src/tool.zig`): the kernel
  resolves them onto the same file, so a prefix check on the literal
  bytes let the read through.
- `--stall-timeout` and `MICROAGENT_STALL_TIMEOUT` are capped at 600 s: each
  read re-arms the deadline, so an uncapped value let a silent provider hold
  one read open for the run's whole life. Values past the cap are refused
  before any turn, on the flag and the environment path alike.
- Release assets now carry a SLSA provenance attestation
  (`actions/attest-build-provenance`, pinned by commit SHA like every other
  action in the workflows) signed through the release job's OIDC identity and
  verifiable with `gh attestation verify`. The `.sha256` sidecars prove a
  download was not corrupted in transit; the attestation binds each asset
  digest to the workflow, commit and compiler that produced it, so a
  consumer no longer has to trust the release account alone.

## [0.35.0] - 2026-12-08

### Changed

- Provider connection retries use the same jittered backoff as HTTP 5xx
  retries and show the planned delay in milliseconds.

## [0.34.1] - 2026-12-07

### Added

- `microagent upgrade` is an alias for `microagent update` and accepts the same flags.

## [0.34.0] - 2026-12-07

### Added

- Session log records were announced here as carrying a 1-based `turn`
  number, the provider `http_status` and `attempts`, and a `tool_calls`
  list (name, outcome, elapsed milliseconds) for the calls each turn
  dispatched. That serializer wiring did not survive the merges behind
  this release, so `0.34.0` (and `0.35.0`) records carry none of those
  fields; the fields land in the next release. A budget-cut turn already
  gets a failure record instead of vanishing from the log.
- `microagent update` keeps the binary it supersedes beside the install as
  `<path>.prev` and names it on the install line, so a bad deploy rolls back
  by copying that file back, with no network or re-download. And a session
  store prune past the age window, or of more than one log at once, is named
  on stderr with both counts, so a store emptied by a jumped clock has a line
  to connect it to.
- Fuzz harnesses, through `std.testing.fuzz`, for the two parser surfaces that
  had none: the ACP `session/new` and `session/prompt` params a client sends,
  and the provider's `GET /models` answer `discover_models` reads. The params
  harness holds an accepted session to absolute directories, the servers the
  params named, env keys and header names that cannot split a line, and the
  credential a header actually spelled, and an accepted prompt to its text,
  resource bodies and blob rule (base64 omitted, never carried through). The
  model-list harness holds the ids to the valid, once-each, sorted list the
  body spells under the length and count ceilings, and a refusal to a defect
  an independent scan can find. Both run their corpus on every
  `zig build test`.
- A fuzz harness for the byte-budget cut (`clamp`) that truncates tool output
  and streamed text for request bodies, asserting the kept bytes stay a
  whole-text prefix inside the budget at every corpus cut.
- `make list-tests [FILTER=...]`, listing every declared unit-test name (or
  only those `FILTER` names) for use as `make test FILTER=...`, and
  `make preflight`/`make lint-versions` now name the pinned
  `lint-requirements.txt` venv for a missing or wrong `ruff`/`yamllint`
  instead of an unpinned `uv tool install`.

### Fixed

- `make check` on a clean clone no longer stops at `fmt-check` on a doubled
  blank line in `src/chat.zig`.
- Retry the current provider turn when the connection closes before sending any
  response headers. The existing attempt limit, backoff and time budget apply.
  The provider may still have billed the original request.
- A duplicate ACP `session/prompt` frame (same JSON-RPC id, as a client retry
  after a lost reply sends it) now replays the first run's response instead of
  running the prompt again: the provider is billed and tools are dispatched
  once, and the user message is carried once. The last 128 completed prompt
  responses are remembered per connection; older ids run again.
- A config path named by `--config` or `MICROAGENT_CONFIG` that cannot be
  read (missing, a directory, over the 64 KB cap) now stops the run before
  any request with exit 2 instead of silently running on the built-in
  defaults; an unreadable file at the default path is still only named on
  stderr.
- `microagent update` names a `GITHUB_TOKEN` holding a control character on
  stderr and fetches anonymously, instead of dropping the token in silence.
- The release workflow refuses an immutable GitHub release instead of failing
  partway through replacing its assets or notes, and `make check-unreleased`
  now asks for an entry when a change is new or untracked files only, or
  edits `config.example.toml`, which the binary embeds. `make check-man`
  now holds the man page date to the release date the changelog records
  for the declared version.
- `make check-assets` reads each asset's magic and machine with POSIX `dd`
  instead of GNU `od -j`/`-N`, which BSD `od` on macOS does not spell, so
  the check now runs on the hosts whose assets it verifies. The
  `setup-linters` action likewise fetches the ShellCheck tarball for the
  runner's own OS and architecture instead of the Linux x86_64 one.
- Keep the provider URL intact when retrying a 429 or 5xx. The release
  binary could discard live stack data and fail with `UnsupportedUriScheme`.

## [0.33.0] - 2026-12-05

### Fixed

- The unit suite passes on Linux again. The two tests that write a path in the other Unicode
  normalization of a directory's name assumed the filesystem resolves one spelling to the other,
  as APFS does; ext4 compares names byte for byte, so the other spelling named no directory and
  both tests failed there, which kept 0.32.0 from being published. Each now skips when the other
  spelling does not open the directory, and still runs where it does.

## [0.32.0] - 2026-12-05

### Added

- Two more fuzz harnesses over the ACP params a client sends, which splice the fuzzer's raw bytes
  into a `session/new` (the `cwd`, one entry per MCP server with its command line, environment and
  headers, and the additional directories) and a `session/prompt` (the text, link and resource
  blocks a prompt is flattened from) instead of building each field from a template. Each holds an
  accepted shape to what its caller relies on (an absolute directory, a NUL-free argv, URL and
  name, a header name without a colon or a line break, and every accepted block still in the
  flattened text, which is never longer than the params could supply) rather than only failing on
  a crash.

- Two more fuzz harnesses over the two parsers that turn outside bytes into a name: the provider's
  `GET /models` answer, whose ids become the ACP model selector, and the percent-encoded `file://`
  path an ACP client links, whose escapes are read back into a name the run's own tools open. The
  first holds an accepted list to the selector it becomes (at most `max_discovered_models` ids, each
  printable ASCII and named once, and every id round-tripped through the request body's escaper);
  the second holds the decoder to the spelling a URI sends it in (each escape costs three bytes and
  comes back as one, and escaping the `%` of what came out decodes to the same bytes), so a dropped
  or invented byte is a path naming a file nobody linked rather than a silent pass.

- `make check-targets`, run by `make lint`, pins the release asset names three files spell on
  their own: `RELEASE_TARGETS` in the Makefile, the names `microagent update` asks for in
  `src/update.zig`, and the musl binary the Harbor adapter uploads. A rename in one of them used to
  pass every gate and leave an update that found no asset, or a benchmark that found no binary.

- `make check-man` compares the man page's `.TH` date with the date `CHANGELOG.md` gives the
  version the page names, and refuses a version heading with no date. A release bump that moved
  the version and left the date behind used to install a page dated to the previous release.

### Changed

- CI installs the `uv` the Makefile names (`UV_VERSION`, read through `make required-uv-version`)
  instead of the newest release setup-uv finds, and `make lint-versions` refuses a setup-linters
  action that stops asking the Makefile for it. The lock still decides what lands in the linter
  venv; the version of the program that reads it no longer changes on a push that changed no file.

### Fixed

- A config table written twice is named on stderr, and a second `[sandbox]` or
  `[tools.<name>]` table stops the run. The reader kept whichever table came last without a word,
  so `enabled = false` in one `[tools.<name>]` table and a pasted later table saying `true` left
  the tool on, and a `[sandbox]` table written twice confined the run by the second one alone. The
  two tables that decide what the run may do now stop it, like a `[sandbox]` line and a
  `[tools.<name>]` key the reader cannot use; any other table is passed over with the last one in
  force and the table named. A key written twice in one table is unchanged: the last line wins.
  Both files also say what the reader has always done with a table it does not know, which is to
  pass it over with every key under it, so a misspelled `[sandbx]` left the sandbox off in silence.

- A path whose name the filesystem stores in one Unicode normalization is writable through the
  other spelling again. `isPathWritable` compared the path as it was spelled against the roots, so
  on APFS a `write` under a directory created with a decomposed `ö` was refused as outside the
  sandbox when the path carried the precomposed character, although the kernel opens that same
  directory. The check now compares the deepest existing ancestor in the spelling `realpath`
  reports, which is the spelling the root carries, and the part that does not exist yet is under
  it. The `cwd` of a session record cuts the home the same way: a `HOME` holding the precomposed
  spelling of a directory `getcwd` reports decomposed used to leave the whole path, account name
  included, in every record written from under it.

- `make check-unreleased` reads every path a release note describes out of the working tree, so a
  change it exists to ask about no longer passes without an entry. Three did: an edit to
  `config.example.toml` was in no list, though `build.zig` embeds it into the binary and a first
  run writes it out; a file `git mv`'d out of `src/` into the prose was read under the destination
  alone, because the diff detects the rename and names one end of it; and a new source file that
  is written and not staged yet was in neither half of the comparison, which is the tree a
  contributor runs `make check` on. The template is in the pathspec list now, the diff is asked
  with `--no-renames` so a rename names both ends, and untracked files are read over the same
  pathspecs, the pair the Makefile's file lists are built from.

### Security

- An HTTP MCP server an ACP client names in `session/new` is held to the header rule the config
  file's `headers` table already was. A header name has to be a token (no space or control byte)
  and a value may carry no control byte but tab, nor DEL. Before, the client's list was refused
  only for a colon in the name or a CR, LF or NUL in either half, so an escape or other control
  byte reached the header line this program writes. Both readers now call one pair of checks.

## [0.31.0] - 2026-12-05

### Added

- `microagent acp` says on stderr how every prompt ended: the session it belonged to, how long it
  took, the stop reason or the failure, and the tokens its responses cost. A terminal run answers
  the same questions with its stdout usage line, and an ACP client owns stdout, so a connection that
  answered prompt after prompt left no line at all: a script following one could not tell a server
  that was working from one that was idle. A frame that cannot be written to the client's stdout is
  now named once instead of dropped in silence, which is the one failure a dead client used to
  leave unsaid while the prompts it asked for kept running.

- The CLI check runs one scenario twice in one directory and requires the two runs' stdout,
  stderr and request bodies to be byte for byte identical, so a value drawn off OS entropy, a hash
  map's order reaching a request, or a wall-clock reading on stdout is a diff rather than a run
  that looked fine.

- The CLI check's replay scenario covers a run that dispatches tools, not only one that answers.
  Two turns against the loopback provider, so the second request carries the first turn's tool
  result, and the two runs' stdout, stderr, request bodies and session records have to match once
  the two readings a run takes off a clock (how long a call took, the stamp a record carries) are
  held to a placeholder. A tool path that leaked a value drawn off OS entropy, a name off the clock
  or a hash map's order into a request or a record is a diff now rather than a run that looked fine.

- The Zig sources are checked by the compiler's own front end, not by the build
  alone. `zig fmt` reads a file's layout and stops, and `zig build` analyzes only
  what one of its targets reaches, so a declaration nothing calls was compiled
  by neither and an unused local inside it passed a push; so did a `src/*.zig`
  that has not been wired into `build.zig` yet, which the build never opens.
  `make check-zig` runs `zig ast-check` over each tracked `.zig` and `.zon` file
  on its own, reporting every compile error that needs no target and no type
  information. `make check` runs it, and so does the step beside `fmt-check` in
  ci.yml and release.yml, so it gates a push and a tag.

- `microagent acp` reads a `session/new` whose `mcpServers` is omitted as a session with no
  client servers, which is what the parser's own documentation already promised. Before, a client
  with no servers to offer had to send an empty list the ACP schema calls required.

- The `python3` `make test` runs the bench scripts on is asked its version before the CLI check
  starts. `bench/test_cli.py` imports `tomllib`, which arrives in 3.11, and a stock macOS ships
  Apple's 3.9 as `python3`, so the check stopped on an import traceback after the whole Zig suite
  had already run instead of naming the interpreter it needed. `make python-floor` reads the floor
  out of `ruff.toml`'s `target-version`, the one line `lint-versions` already holds the linter
  venv, both locks and setup-linters to, and names the interpreter, the floor and the remedy.

### Changed

- An ACP prompt's `session/update` frames are built into one buffer the prompt keeps, instead of
  two allocations per frame, one of them a `page_allocator` mapping each. A streaming answer is
  thousands of frames, so the chunk that first needed the frame now allocates it and every chunk
  after it reuses it: measured on this machine at 6.6 us per frame against 1.4 us, about 100 ms per
  20,000 frames, and 40,000 fewer `mmap`/`munmap` syscalls per prompt. The bytes on the wire do not
  change; the params builders and the frame writer are pinned to each other by a test, and
  `session/load`'s replay builds its frames the same way.

- `microagent update` keeps the binary it replaced beside the installed one as `<name>.prev`. A
  release that installs but cannot start left the host with no working copy, and with the network
  or the release page unavailable the only recovery was an install from outside. The previous
  file is copied aside, flushed, and its directory entry published before the new binary is
  written, one generation only; config and session logs are untouched either way.

- An ACP `tool_call_update` no longer repeats the call's arguments. `rawInput` travels on the
  `tool_call` frame that opens the call and is left off the `in_progress`, `completed` and `failed`
  frames after it, which a client merges into the call it already holds by `toolCallId`. A call is
  emitted three times, and the arguments of a `write` are the file it writes, so every later status
  carried a second copy of that text and validated it again. A client that read `rawInput` from a
  status frame rather than the opening one reads it from the opening one now, and arguments that are
  not a JSON value are still left out rather than written into the notification.

- An ACP client whose stdin read fails is told so instead of the session ending as though the client
  had hung up. End of stream is the one way the reader stops without a fault, and a frame past the
  byte ceiling, a stream that refused the read and a buffer that could not be grown all stopped it
  the same way: the protocol loop saw the mailbox finish and returned 0, so a client was left with a
  session that ended and nothing saying why. The failure is reported on stderr now, as
  `microagent: acp: reading the client's stdin failed (<error>)`.

- A `session/new` that cannot write its reply, and a session start that fails after its MCP servers
  are connected, no longer leave what they started running. The session was recorded before its
  reply was built, so a writer that failed kept a session in the map whose id no client was ever
  told: its MCP child processes and its open log survived the rest of the connection, and a client
  that retried `session/new` accumulated one per attempt, since `session/close` can only name a
  session the client knows. A failed reply and a failed start are torn down like every other end of
  a session now.

- An HTTP MCP call whose deadline does not fit in a whole millisecond count no longer times out the
  moment it is sent. A `--budget` past `u64` milliseconds (the flag takes seconds, the run holds
  nanoseconds) made the cast to milliseconds fail, and the failed cast was read as zero, which is
  what the wait takes for an expiry: every HTTP MCP call answered with an instant timeout and the
  server was marked dead for the rest of the run. The cast saturates now, so a deadline that far out
  falls back to the server's own `http.timeout_ms`, while a deadline already behind the reading
  keeps answering `Timeout` without sending anything.

### Fixed

- A `HOME` spelled with a trailing separator, which a container image or a wrapper that writes the
  environment from a file can export, no longer keeps the account name in a session log: the
  separator is not part of the home, so a run in `/home/me/src` records `~/src` where it recorded
  the whole absolute path.

- A benchmark row recorded after a crashed append wrote onto the fragment the crash left. The
  recorder appends the row and its newline as one write, so a process killed part way through
  leaves a tail that neither ends the line nor parses as a row; the restart's append then landed on
  that same line, and the row it recorded was one no reader could parse — the measurement lost
  rather than duplicated, in the file every later run reads. The tail is repaired under the same
  lock, before anything is compared or written: a fragment that is not a row is dropped, and a
  whole row whose newline never landed is terminated, which makes it the row that run already
  recorded so the repeat is skipped instead of appended.

- An ACP session that ended while its stdin reader was still blocked freed the reader's mailbox
  under it. The reader thread owns the frame list it pushes into, and the protocol loop freed that
  list before detaching the thread, so a frame arriving as the loop returned was written into
  memory the allocator had already taken back. A reader that has finished is joined and its mailbox
  handed back as before; one still blocked on stdin is detached, and its mailbox is left to process
  exit rather than freed under a live thread.

- The instruction gate no longer gives a verdict on a measurement that did not repeat. A perf
  counter the kernel could only schedule for part of a run is printed with the share it covered
  beside it, and the figure is then an extrapolation from the part it saw rather than what the path
  retired; `bench/instructions.sh` read it as a plain count, so a row measured over half the run
  moved with whatever else shared the hardware while the gate answered pass or fail. A share below
  99.9% is refused now, and so is a row whose own repeats spread wider than the +/-10% band it is
  judged in. Both exit 2, the code the gate already used for a row it could not measure, instead of
  a verdict nothing supports.

- An ACP connection built each prompt's request prefix and endpoint on the arena the process keeps
  for its whole life, so a long-lived editor session retained the tool schema — a few kilobytes
  before any MCP server adds its own — plus the endpoint's URL, headers and session id for every
  prompt it ever answered. Both are built from the prompt's own arena now, which is where the rest
  of a prompt's allocation already lived and which is handed back when the prompt ends.

- A JSON error envelope whose message or hint ran past its budget cut the text at a byte, not at a
  character: a message quoting a long value that ended in, say, `日本語` kept one byte of a
  three-byte character, which the JSON writer spelled as U+FFFD, so `-o json` callers read a
  replacement glyph in the middle of the value the error was reporting. The cut backs up to the
  character before the budget now, and the envelope's buffer is sized for the escaped form of its
  worst case, where a message of C0 control characters used to overflow it and leave the run exiting
  2 with nothing on stderr.

- A bench results file with one unreadable line no longer stops every later measurement from being
  recorded. `record_run_row` reads the file to skip a row it already holds, and a line that was not a
  JSON object (a run killed between the row and its newline, or a half-written line from an editor)
  raised there, so every `bench/run.sh` and `bench/gauntlet.sh` invocation after it exited nonzero and
  appended nothing until someone repaired the file by hand. Such a line is passed over now: it cannot
  be the row the run is about to record, and the rows beside it are read as before.

- A configuration error's `-o json` envelope names the option its message names. A missing or invalid
  base url answered with the API key's hint, so a caller was sent to the wrong flag; the hint now
  names `--base-url`, `MICROAGENT_BASE_URL`, or `base_url` for those errors and keeps the API key's
  hint where the key is the value at fault. The help's exit-status list says exit 2 covers a bad
  configuration as well as a bad command line, and `setup`, `update` and `acp` list the global `-o`
  they already accept.

- Two copies of `bench/run.sh` or `bench/gauntlet.sh` recording under one run id at the same moment
  no longer append two rows for one measurement. `record_run_row` read the results file, found the
  row absent and appended it as two steps, so a restarted run that overlapped the copy it replaced
  left the row twice and a mean over that run averaged one number twice. The read and the append are
  one step under an exclusive `flock` on the file now, so the second copy reads after the first has
  written and skips the row it already holds. A filesystem that refuses `flock` keeps the unlocked
  behaviour rather than losing the row.

- The run that finds no config at the default path is configured by the template it writes there.
  The template's `system_prompt_extra` is a live setting and not a commented example, and the run
  that wrote the file went on with the built-in defaults, so the first run of a fresh install sent
  the stock system prompt and every run after it sent the shipped one, with nothing on the machine
  edited in between. The bytes just written are this run's config now, so the two agree, and the
  line naming the new file says the run is using it.

- `microagent acp` answers a `session/cancel` that arrives as a request with an empty result, and
  sends no reply for a notification whose params it rejects, as JSON-RPC requires; before, the
  request went unanswered and the rejected notification got an `id: null` error no client can match
  to anything. A prompt with no provider configured names that rather than `Internal error`, and
  `session/load` refuses a `cwd` that is not the session's, as `session/resume` already did.

- The CLI check's setup-terminal scenario says so and returns when the host has no
  pseudo-terminal. `bench/test_cli.py` opened one with no guard, so a container without `/dev/ptmx`
  or a sandboxed runner ended `make test` on an `OSError: out of pty devices` traceback, before any
  of the twenty checks that follow it had run; the remaining checks need no terminal, and the skip
  is printed by name on stderr the way the memory probe already reports its Linux-only skip.

## [0.30.0] - 2026-12-05

### Fixed

- A `file://` link in an ACP prompt reaches the model as the path its tools can open: the URI's
  percent-encoding is read back, so `file:///tmp/caf%C3%A9%20r%C3%A9sum%C3%A9.txt` is handed to the
  model as `/tmp/café résumé.txt`, the name the filesystem holds, with the URI as sent still named
  beside it. Before, the path arrived with its escapes intact, so a link to any file whose name
  carries a space or a non-ASCII character named a file no tool could open. A URI that is not
  `file://` is passed through unchanged.

## [0.29.0] - 2026-12-04

### Added

- Config keys `rate_limit_attempts` (default 16, the first request included) and
  `rate_limit_backoff_ms` (default 1000) set how often and how patiently an HTTP 429 is retried.

### Changed

- An HTTP 429 gets sixteen attempts, not three, counted apart from the three a 5xx or a dropped
  connection gets. A retried 5xx or 429 waits the longer of a Fibonacci backoff (1, 1, 2, 3, 5,
  ... steps, capped at 60 s) and `Retry-After`, plus up to half of that again at random, so a
  5xx's second wait is 1-1.5 s where it was 2 s. Before, a broker answering many parallel runs
  with `Retry-After: 1` had every run send three requests in two seconds, one second apart, and
  fail together.

## [0.28.0] - 2026-12-04

### Added

- Requests for a Claude model (an ID segment, split at `/`, `.` and `:`, starting with `claude`)
  carry 1-hour prompt cache markers: on the system message, now sent as a one-element text array,
  and as a top-level `cache_control`. Before, Claude behind a gateway cached nothing. The config key
  `prompt_cache` sets the TTL: `"1h"` (default), `"5m"` or `"off"`. A provider that answers HTTP
  400 gets the turn again without the top-level marker, then without the system message's, its
  `reasoning` and `temperature` kept unless that request is refused too. The rest of the run (under
  ACP, the prompt) leaves out what the provider refused.
  Other models' request bodies are unchanged.

### Changed

- A provider that refuses `reasoning` or `temperature` with HTTP 400 and takes the request without
  them gets neither for the rest of the run (under ACP, the prompt). Before, every turn paid a
  refused request first.

### Fixed

- An HTTP 429 from the provider is retried like a 5xx: up to three attempts, waiting the
  `Retry-After` it names (at most 120 s, never past `--budget`) or 1 s then 2 s. Before, one
  rate-limit refusal ended the run.
- `microagent acp` no longer crashes at the end of its input: the process waits for the stdin
  reader to free its buffers before freeing what the reader still uses. Before, it could segfault
  on exit; a debug build did so on every run and reported the reader's buffers as leaked.

## [0.27.0] - 2026-12-03

### Added

- Set context windows and output caps per model in `[model_limits."model-id"]`.
  CLI runs and ACP model switches use the selected model's settings.

## [0.26.0] - 2026-12-02

### Added

- Configure provider client identities with `impersonate` and override the
  `User-Agent` header. Explicit headers take precedence over preset headers.
- `microagent setup --version` (and `-V`) prints the version, honoring
  `-o json` like the top-level `--version`. Before, setup refused it.
  `microagent help acp` prints the ACP usage text.

### Changed

- Require Zig 0.17.1 for builds, CI, and releases. Use the current formatting,
  target, and build APIs, and track the files that the tests read at runtime.
- Show setup questions and the REPL prompt only on a terminal. Scripts can
  still supply input on stdin.

### Fixed

- Honor `--output` for ACP startup and usage errors without changing JSON-RPC
  frames. Print a short help pointer for invalid arguments.
- Report `changed: true` in setup JSON when a new config is created.
- Report a structured conflict if setup finds the config changed while it
  was collecting answers.
- Keep benchmark change counts scoped to the run's own Git checkout.

## [0.25.0] - 2026-11-13

### Changed

- `microagent acp` sessions connect the config's `[[mcp]]` servers and enabled
  `[tools.<preset>]` servers as well as the ones `session/new` names; a client
  server replaces a config server of the same name. Before, a session
  connected only the client's servers.
- The `-o` text in `--help` and in `microagent schema` now says `auto` is
  text and that `schema` prints JSON whatever `-o` says. Before, it said
  `auto` was text only when stdout was not a terminal and that `-o json`
  selected JSON for `schema`.

### Fixed

- `microagent acp` prints the kernel-sandbox warning when Landlock or Seatbelt
  cannot be applied, as a terminal run does, and names a session whose `cwd`
  is outside the writable roots fixed at launch.
- Documentation, the man page and the comments in the `setup` config template
  now match the code: stale limits, defaults, gate steps and review
  instructions are corrected, and repeated guidance is removed. The template
  that `setup` and a first run write has new comments; no key, default or
  invocation changed.

### Security

- `microagent acp` removes `MICROAGENT_API_KEY`, `GITHUB_TOKEN` and each
  `api_key_env` variable from the environment tools and MCP servers inherit,
  as a terminal run does. Before, `bash: env` in an ACP session put the
  provider key in the conversation and on to the provider.
- A config file readable beyond its owner is named on stderr when a `headers`
  entry whose name contains `key`, `token`, `secret`, `auth`, `cookie` or
  `password` holds a value, as it already was for `api_key` and an
  `[[mcp]] env` value.

## [0.24.0] - 2026-11-13

### Added

- The config key `discover_models`, which adds the provider's `GET /models`
  ids to the ACP model list once, when a client opens its first session. A
  failure keeps the configured list and is named on stderr.

### Changed

- The ACP model option describes each entry as "A model this session may
  switch to", since a discovered one was not named by the configuration.

## [0.23.0] - 2026-11-13

### Added

- The config key `headers`, an inline table of extra headers sent on every
  provider request, e.g. `headers = { "x-grok-client-version" = "1.0.77" }`
  for a Grok CLI proxy or fastrouter's Grok preset. A name the client already sends, a repeated
  name, or a value with a control byte refuses the table.
- The config key `models`, the model ids an ACP client may switch a session
  among through the `model` config option; `model` is the default and must be
  listed, and a `--model` or `MICROAGENT_MODEL` outside the list joins it.

### Fixed

- A turn the provider has already accepted is no longer sent again. A 408, 425
  or 429 was retried the way a 5xx is, but each of those is an answer to a
  request the provider has parsed, so the retry was a second billable
  completion of the same turn. The turn now ends there, the way a lost response
  head does. A 5xx is still retried, because that is the server failing before
  it produced anything, and `microagent update` still retries all three,
  because a release download is a GET.

- A write this program reports as done now survives an unclean stop with its
  name intact, not only its bytes. The session log, an installed binary, the
  first-run config template, and a file `write`, `edit` or `multi_edit` saved
  were synced and then published by a rename or a link, and nothing synced the
  directory that holds the new name. A power loss in that gap dropped the name
  while the old file was already replaced, so a log a monitor had counted, a
  binary `update` had just installed, or a source file the tool said it wrote
  came back missing. The parent directory is now synced after the file, and a
  directory that cannot be synced is named rather than reported as success.

- An HTTP MCP server no longer keeps one copy of its request headers and one
  copy of each response body for the rest of the run. Both were grown from the
  run's arena, which never hands memory back, so a long run talking to a remote
  server kept every request's worth until it ended.

- The session log now records `stream_error`, the line a provider put in a
  frame when it abandoned a stream that still carries choices. It was the one
  of the four stream strings the record left out, so a reader of the log could
  not tell that turn from one the provider finished.

- ACP's `mode` session config option now reports `auto` as its current value
  and lists both `auto` and `code`, matching the modes a session advertises
  and the values `session/set_mode` accepts.

- A `409` is no longer retried. The run and `microagent update` both retried
  it alongside `408`, `425`, `429` and the `5xx`s, but a `409` is how a
  provider says this turn is already being worked on, so the retry sent a
  second billable completion of the same request. It now fails at once, the
  way `401` and `404` do.

## [0.22.2] - 2026-11-06

### Fixed

- ACP now accepts `auto` as the default session mode, so Paseo no longer
  rejects its default mode for the microagent provider. `code` remains a
  valid explicit mode.

## [0.22.1] - 2026-11-05

### Fixed

- ACP sessions now advertise a `model` session config option, so clients that
  build their model list from `configOptions` detect the configured model
  instead of reporting no models.

## [0.22.0] - 2026-11-04

### Added

- `microagent acp` serves the Agent Client Protocol v1 over stdin and stdout.
  It implements initialization, session creation, prompts, streaming message
  and tool-call updates, cancellation, session list/resume/load/delete/close,
  and stdio and HTTP MCP servers supplied by the client.

### Changed

- Reduce allocations when suggesting corrections for misspelled options.
- Enable additional Python and YAML lint checks.

## [0.20.0] - 2026-11-04

### Changed

- Update the linter setup action to setup-uv 10.3.0.
- Correct the security policy version and threat-model citations.

## [0.19.1] - 2026-11-04

### Fixed

- Send the updater HTTP GET request before reading its response, fixing
  `HttpConnectionClosing` when checking for or downloading releases.

## [0.19.0] - 2026-11-04

### Fixed

- Create the default configuration atomically and leave an existing file untouched.
- Treat a repeated edit as already applied instead of changing the file again.
- Serialize concurrent stderr notes and MCP handshake arena writes.
- Record benchmark run timestamps in UTC regardless of the host timezone.
- Check repeated tool-call IDs and names by buffer identity, avoiding a
  platform-dependent allocator-capacity assertion on macOS.
- Build with Homebrew's Zig layout on macOS by discovering the compiler's
  library directory instead of assuming it sits beside the executable.

## [0.18.0] - 2026-10-15

### Added

- `microagent schema` prints a CLI Spec 0.3 document and exits 0. It reads no
  config, no credentials, and no network. `microagent schema <command>` keeps
  that command and any command whose path starts with it. `schema` is a
  subcommand only as the first argument; a task of that name goes after `--`
  or `--print`.
- `-o` / `--output` selects `auto`, `text`, or `json` (default `auto`) and is
  accepted before the subcommand. The pipe contract stays the model's text, so
  `auto` stays text on a pipe and an explicit `-o json` is what asks for JSON.
  `--version`, `setup`, and `update` (including `--check`) then print one JSON
  document. `update` and `setup` include `changed`. A JSON-mode error's last
  stderr line is `{"error":{"kind","message","hint"}}`, and the exit status
  stays 2 for a bad command line or bad configuration, 1 for a failure, 3 for
  a run that stopped without an answer, and 130 for an interrupt. The model's
  own stdout is unchanged, and the session log's JSON keys are unchanged.

## [0.17.0] - 2026-10-14

### Changed

- Upgrade the toolchain to Zig 0.17.0. Migrated build configurations, module
  definitions, and standard library APIs across the codebase to Zig 0.17
  conventions (`std.Io`, `std.process.Environ.Map`, `std.posix`, and arena
  allocator semantics).

### Fixed

- Support IPv6 loopback URI host literals (`[::1]`) in network client host
  validation (`urlCarriesKey`), extracting raw URI host strings rather than
  strictly parsing RFC 1123 DNS hostnames.

- Maintain POSIX child process spawning pipe and child cleanup on `execvpe`
  failure under Zig 0.17, preventing file descriptor leaks during failed tool
  and MCP server launches.

- Fix static storage for test suite repeated byte buffers, avoiding runtime
  stack exhaustion during response ceiling boundary tests.

## [0.16.0] - 2026-10-03

### Changed

- The `bash` tool tells the model which shell it runs. The name is `bash` and
  the shell has always been `/bin/sh -c`, so a model writing `[[ ]]`, arrays,
  `local`, `$'...'` or process substitution saw a tool called `bash` and wrote
  bash into a `sh`. The description sent on every run now says POSIX sh and
  names the syntax that fails, and the tool table in docs/usage.md says it
  too. Nothing about how a call is executed changed: a command that failed
  before fails the same way, and the only thing that changes is what the model
  is told before it writes one.

### Fixed

- A `write`, `edit`, `multi_edit` or `microagent setup` that reports success now
  survives the machine stopping. `writeFileAtomic` renamed the temporary file
  over the destination without first flushing it, so a power loss between the
  rename and the disk taking the bytes came back with the name in place and
  nothing behind it: a source file the tool said it wrote, read back empty or
  half-written. The flush is before the rename and costs one disk round trip per
  file written, and a flush that fails leaves the destination exactly as it was.
  `microagent update` and the first-run config write already did this; this was
  the one writer that did not.

- Read a compressed answer from a remote HTTP MCP server. The client sends
  `accept-encoding: gzip, deflate` and now reads a body its own `Content-Encoding`
  header names, for a frame and for a refusal alike, rather than passing the
  compressed bytes to the JSON parser. A `tools/list` catalog is the answer that
  benefits most; the 4 MB response ceiling and the 256-level nesting guard
  already count decoded bytes, so neither is widened by this.

- `microagent update` spends the `Retry-After` a refusal names, where the agent
  run already did. The wait is capped at 30 s, this command's own backoff cap, so
  a person watching the command is not left waiting on a run that has given up on
  their side. A refusal that names no wait keeps the previous backoff, and so does
  one naming a wait already spent (`retry-after: 0`, or a date this machine's
  clock has passed), which took the backoff's place and sent every attempt
  milliseconds apart.

- The benchmark venv is built for the interpreter its lock resolves for. The
  README's `uv venv` named none, so `uv` took whichever interpreter it found
  first on PATH: a host whose default is 3.11 installed a lock compiled with
  `--python-version 3.12` into an interpreter a release below the floor the
  manifest states, and the adapter's own `from datetime import UTC` is a 3.11
  name, so the run failed at the first summarize rather than at the install.
  `make lint-versions` now holds that `--python` against the floor the linter
  manifest, the Harbor manifest and `ruff.toml` are already held to, and its
  self-test asks the same question of it as of the other four.

- The `git` tool honors `rev` on `cmd = "log"` to narrow commit history. The
  tool schema declared the field for the commands taking one, but `log` dropped
  it silently and returned the entire log. `cmd = "status"` now explicitly
  refuses `rev`, explaining that status reports the working tree against HEAD.

- Remote preset configuration keys (`url`, `api_key_env`, `api_key_header`,
  `timeout`) written under built-in tool tables like `[tools.bash]` report the
  table name in the diagnostic message instead of an unspecific unknown-key
  notice.

## [0.15.0] - 2026-10-02

### Added

- The top-level config key `reasoning_effort` sets the same optional reasoning
  level as `--reasoning-effort`. The flag overrides `MICROAGENT_REASONING_EFFORT`,
  which overrides the file; omitted or empty keeps the provider's default.
  OpenCode receives its native `reasoning_effort` field, or `thinking.type`
  set to `disabled` for `none`.

### Fixed

- Preserve streamed `reasoning_content` on assistant messages so OpenCode Zen
  and Go thinking models can continue after tool calls and across REPL prompts.
  Reasoning shares the response byte ceiling and is kept out of stdout and
  session logs; a stream failure after reasoning is generated is not retried.
  Document both gateway base URLs, bare model IDs and the Chat Completions API limit.

- Send a stable `x-opencode-session` header to OpenCode for each conversation;
  Go otherwise rejects requests with `MissingSessionID`. Decode compressed
  provider error bodies so their reason is readable instead of compressed bytes.

## [0.14.0] - 2026-10-02

### Added

- `microagent setup` initializes a missing config from the embedded template
  and asks about provider settings, built-in tools, remote tool endpoints,
  repository instructions, skills, the system prompt addendum and sandboxing.
  Enter keeps existing values; EOF cancels edits. Existing comments and custom
  MCP servers survive, API key input is hidden, and edits are saved atomically
  with owner-only permissions. `--config` selects another file.

### Fixed

- CI and release jobs install a checksummed ShellCheck 0.11.0 binary. The
  runner's older version lacked an enabled optional check and stopped both
  pipelines before tests or publication.

## [0.13.0] - 2026-10-02

### Added

- A run that asks the same question over and over now stops instead of
  spending the budget on the answer. Three turns in a row carrying the same
  read-only tool call, with the same arguments and nothing new beside it, ends
  the run with exit 3 and a line on stderr saying why. A stuck model does not
  know it is stuck: the tool result is the bytes it read last turn, so nothing
  in the conversation tells it to stop, and the only other bound is a turn
  ceiling a long way off -- 1000 turns at the default, each one re-sending the
  whole conversation to the provider. Calls that write are not counted, because
  a repeat of one of those is the same change made twice rather than the same
  question asked again, and neither is a turn of nothing but writes, which is
  what a run that does all its editing at once looks like. Any turn carrying a
  call the last one did not clears the count, so a run that reads, edits and
  reads the same file again is doing its work rather than looping.

- A `tools/call` request now has a fuzz harness of its own. The arguments a
  model writes are spliced into the JSON-RPC frame as the bytes it sent rather
  than re-serialized, behind a JSON check that is the only thing between a
  model and a third-party server, and no harness reached that side: the
  existing ones read what a server sends, not the request its tools are then
  called with. The harness holds the round trip -- the tool name and the
  argument object come back out of the frame a server's parser accepts as the
  value the model wrote, and bytes that are not JSON are refused for those
  bytes and not for a shorter run of them. The check itself moves into a
  named `callParams`, so the harness and the call read the same code rather
  than two copies of it.

- Every tool call reports how it ended and how long it took, on stderr, on the
  line below the one that already names it: `ok` when it ran and its answer is
  its result, `FAILED` when it was refused, errored, or its subprocess exited
  nonzero or was signalled, and `not run` when the time budget was already
  spent. The gutter line named a call before it ran and then said nothing about
  it, so which of a run's tools failed and which were slow lived only in the
  conversation, which goes to the provider and nowhere an operator reads; a
  monitor reading stderr could see what was called but not what became of it.
  The outcome is read from the same answer the model is handed, so the line
  beside a call cannot disagree with what the call was told, and a call the
  budget never reached says `not run` rather than looking like one that
  answered.

- Every parameter in the tool schema now says what it is for. `read`, `write`,
  `edit`, `multi_edit` and `todo` declared `path`, `content`, `old_string`,
  `new_string`, `replace_all`, `edits`, `text` and `status` with no
  `description`, so the only words the model read about each of them were its
  name: whether `content` is the whole file or a fragment, and whether `edits`
  is the whole list or a delta on the last one, were answers the schema did not
  give and the tools did ask for. A test walks every `properties` object in the
  schema, at any depth, and fails naming the argument if one is left bare.

### Changed

- A session record is now flushed to disk before the run moves on. Every
  response was written into the log and the run carried on as though it were
  recorded, but the bytes sat in the page cache, so a machine that lost power
  or kernel-panicked came back with a log whose tail was truncated to whatever
  the last flush happened to cover -- records a monitor reading the store had
  already counted, and that the run had already reported, gone. The file is
  synced after each record now, one disk round trip against seconds of provider
  time. A flush that fails is named on stderr and the run keeps appending
  rather than dropping the store: the bytes are already on disk, and only the
  guarantee failed. `update` syncs the binary it installed for the same reason
  and the same price, once per update rather than once per turn.

- The default config template is flushed to disk before the run says it was
  written. The write already removed the file when the kernel refused it, but a
  machine that stopped between the write and the close left the same truncated
  file with nothing to remove it, and the next run read that prefix as the
  operator's own settings rather than as the defaults. It is synced before the
  claim now, and taken back down on the same terms as a failed write when the
  flush itself cannot be promised.

- The gate refuses a shellcheck directive that silences nothing. The reason
  rule already asked every `# shellcheck disable=` for a `# because:` line and a
  named check, so a suppression reads as deliberate; nothing asked whether it
  was still needed, and a directive outlives the finding it silenced when the
  fix for that finding never touched it again. It then covers only a
  regression, while its reason reads as an answer about the code as it stands.
  Two were carrying that in `release.yml`, both `SC2312` in a step running
  `set -o pipefail`, which shellcheck reads itself and so never raised it: they
  are gone. `lint-shell-stale.sh` asks the question by stripping every
  directive and running the checker again, so a name the tree raises nowhere is
  what a directive naming it is silencing nothing over; its self-test runs from
  `lint` for the reason the version check's does, a refusal that stops running
  reading exactly like a refusal that passes. `lint-ci` asks the same question
  of the `run:` bodies it extracts, which is where those two were. The Python
  side needs no script, because `RUF100` asks it on every run.

- The gate runs the self-test for its own version check. `lint-versions.sh` is
  the check that every record of a linter pin -- the Makefile, both manifests,
  the compiled lock and `ruff.toml` -- names one version, and it is a set of
  refusals, which is what rots: the change that dropped its interpreter-floor
  check left every other one passing, so the gate said the same thing about a
  tree it should have refused. Its self-test asks, by perturbing each input and
  requiring a refusal, and nothing in the tree ran it. It is in `lint` now,
  having been kept out on the reasoning that it writes to files the gate reads,
  which it does not: each is copied before it is touched and restored after
  every case, on the exit path and on an interrupt too, and a run leaves the
  tree byte-identical. It costs under two seconds, and `check-refs` already runs
  its self-test from `lint` for the same reason.

- shellcheck now also reads for a negated condition. `avoid-negated-conditions`
  was listed among the checks deliberately left off, on the reasoning that the
  tree spells the readable shape; both the twenty-two scripts and the `run:`
  bodies the workflow checker extracts pass it, so it was never a cost, and
  what it catches is a condition whose meaning at the branch under it is the
  opposite of what it reads as. The three checks still off are off for the
  reasons they name rather than because the tree would fail them.

- The gate reads the workflows for what they mean to the runner, not only for
  how they are spelled. `lint-actions.sh` asked of every external `uses:` that
  it was pinned to a full commit sha, and now asks the six things a wrong value
  leaves a run green rather than red, which nothing a check on a `run:` body can
  reach: a composite action's `run:` step naming the `shell:` Actions runs no
  default for, a `timeout-minutes` on every job so a hung step cannot sit there
  until the workflow's six-hour ceiling, a `permissions:` block on every
  workflow rather than the repository's default scope, no `write-all` asked of a
  workflow or a job, a `concurrency` group on every workflow, and a checkout
  that sets `persist-credentials: false` so the job's token is not left in
  `.git/config`. Both workflows already satisfied every one of them; the
  self-test that exercises the checker now reads the workflows the gate itself
  reads, so a rule that fired on one of them fails here rather than on a push.

- A config file that names a secret and is readable by another account is
  said on stderr. Three documents already told an operator to keep such a file
  mode 600, and nothing checked: a file written at the umask's default, or
  committed with its bits, hands every other account on a shared machine the
  provider key while the run says nothing at all. The line names the file and
  the variable to leave the key to, and fires only for a config that really
  holds an `api_key`, so a file of `model` and `base_url` is never held to a
  rule about keys. It is a note and not a refusal, so a run whose operator
  means to run it as another user still goes on. A file whose mode cannot be
  read, or a platform that reports none, stays silent rather than crying wolf.

- The `[[mcp]]` `env` inline table is named as the second place in a config a
  secret is written in the clear, after the top-level `api_key`, and the two
  documents that ship with the program now say so. A `command` server usually
  wants a token of its own and `env = { GITHUB_TOKEN = "ghp_..." }` is the
  obvious way to hand one over, so it is the easier of the two to commit by
  accident: the `api_key` carries a `chmod 600` warning in three places and
  this carried none. Naming the variable in the run's own environment keeps
  only the name in the file.

### Fixed

- A benchmark script run twice writes one row per measurement, not two. Both
  `bench/run.sh` and `bench/gauntlet.sh` named each invocation's `run` so a
  reader could group its rows, but a retry, a crash and restart, a second shell
  or a caller setting `BENCH_RUN_ID` appended a second row under that same `run`,
  and any mean over the group was then a mean over more samples than were taken.
  The row is now written once per (run, measurement), through `bench/rows.sh`.

- A call the run's time budget refused now draws its gutter line before its
  outcome, like every other call. The announcement belongs to the half that
  dispatches a call -- `noteToolCall` in the tool module, a written line in the
  skill and MCP paths -- and a call the budget would not pay for is caught in
  `finishTurn` before `dispatchCall`, so none of the three was reached and the
  `not run` outcome stood alone with nothing above it naming the call it was
  about. That is the one outcome whose whole reason for existing is that a
  reader of stderr can tell a refused call from one that ran, and it was the
  one call with no announcement to read beside, which is the same absence in a
  new place. The line carries the name alone, the way the MCP and skill gutters
  write theirs: a call that did not run validated no argument, so there is no
  detail to draw from it.

- The tool gutter's two lines now cut a long call name at the same place. The
  announcement and the outcome name one call, so a reader pairs them, and they
  did not: the outcome bounded the name at 40 bytes and the announcement bounded
  it at 120, so a name over 40 was written two ways and the pair no longer
  matched. The bound is one named constant both lines use, which is what keeps
  the shapes from drifting apart again.

- A session store opened from a chosen instant now stamps its records from
  that instant too. `openAt` takes the reading it names the log from and
  measures the retention window against, and every record in the file read the
  machine's wall clock again at the write, so half the store was a function of
  an argument and half of it was not: two runs of one scenario produced two
  files of the same name carrying two different timelines. The reading is held
  on the store and used for `ts`, and `open` -- what production calls -- clears
  it, so a run that did not choose its instant still has a monitor deltas its
  `ts` values against each other.

- The gate is green again on this tree. Two of its own targets were red and had
  been for a while, so every push and every tag failed at the lint step for a
  reason that had nothing to do with the change under it. `lint-python` refused
  the `noqa: S310` in the stub-provider burst test because the directive carried
  no `# because:` line above it, the reason every other suppression in the tree
  names; the test now says the URL is its own `ThreadingHTTPServer` on the
  loopback address. `check-refs` refused fifty-odd source citations across
  `docs/threat-model.md`, all of them drifted by the same offset after a commit
  added lines above them, plus one citation that named a bare line number where
  the pair had to be checked. The drifted ones are rewritten to the line their
  symbol is on, and the bare one no longer cites a line number at all: the
  call it meant is the first statement of `Servers.call`, so the row says that
  rather than pointing at a line the pair check cannot verify.

- The threat model's citation of the release workflow named the `publish` step
  rather than the command. It pointed at `release.yml:139`, where the step's
  `env:` block was, and said `gh release create`, which is at 164. It is a
  hand-written citation in a file `check-refs` does not read, so nothing asked:
  a reader following it to learn how a release is published landed on the token
  two lines above the command instead. It names the line the command is on, and
  is the only workflow citation in the tree.

- A capped string no longer ends on a bare emoji continuation. The cut kept a
  UTF-8 boundary and the combining marks that attach to the character before
  them, and nothing else, so a cut landing on a joiner, a variation selector, a
  skin tone, a regional indicator, a tag character or a keycap mark kept a base
  with the character that gives it its meaning stripped off: the model was
  shown a family that had silently lost a child, a thumb that had lost its
  tone, and a flag that was one half of itself. Every caller of the cut is
  affected -- a tool result, a subprocess's two streams, an MCP reply, a
  streamed response and a prompt built from an operator's own text -- because
  they all go through the same clamp, and all of them put the result in a JSON
  request body the provider parses. The cut now steps back over a run of
  these as well and keeps the last whole base instead, so what the model reads
  is text that renders as what it says rather than text with the picture
  missing. The values themselves are unchanged where the cut did not land on
  one: a string that already fit is returned as it was, and a cut that lands on
  a base is still that base.

- The interpreter floor is now held across all four places it is recorded, not
  three. `lint-versions` checked `ruff.toml`'s `target-version` against the
  `--python-version` each of the two manifests compiles its lock for, and left
  the fourth alone: the `--python` setup-linters builds the venv the gate runs
  in. A bump to `ruff.toml` and both manifests that missed that line left the
  gate green on a runner creating its venv for an older interpreter than the one
  the linters are checked against -- a check nobody had declared. All four are
  read now, and the self-test perturbs the venv line alongside the other three,
  so the check is asked rather than assumed.

- The release inventory names the compiler that produced the assets. The SPDX
  document recorded the commit, the version, the digests and every declared
  pin, and no toolchain: the compiler decides the bytes, and it was the one
  input to a published asset that no checksum, no asset name and no pin in
  either manifest recorded. A consumer handed the document therefore could not
  rebuild one of the files beside it, which is the whole of what an inventory
  naming a toolchain is for. It is now a `Tool: zig <version>` creator and is
  named in the package comment, read out of `build.zig.zon` through
  `required-zig-version` rather than by asking the zig on PATH -- so it is the
  pin CI installs and `zig-version` gates the asset builds against, rather than
  whatever compiler happened to be on the machine that generated it. A missing
  or unreadable version fails the release rather than writing a document that
  names no toolchain, and `check-sbom` asserts the creator is there.

- A `multi_edit` batch that failed part way can now be sent again and finishes.
  The files are written one at a time, so a write that failed on the third left
  the first two carrying their edits and the rest untouched, and nothing
  recorded which. The retry that a model or a transport would then issue got
  `old_string not found` on the *first* file -- because that file was the one
  that landed -- and gave up, so the edits that never landed could never be
  applied by re-sending the call. An edit whose `old_string` is gone and whose
  `new_string` is in the file is now counted as already applied and skipped, and
  the batch carries on to the files that need it; a file whose every edit was
  already applied is not rewritten at all. The summary says how much of the
  batch an earlier run had done, so a re-issued call is visible as one rather
  than as a batch that applied nothing. A typo'd `old_string` is still refused:
  it names text that is in neither half of the pair, so nothing claims it.

- A prune of the session store that gave up mid-walk no longer leaks a file
  descriptor per directory level it had descended. `SelectiveWalker.deinit`
  frees the two lists it owns and closes nothing: a directory is closed by the
  popping half of `next`, so a walk that runs to exhaustion hands every handle
  back and a walk that returns early -- on an entry it did not want, on a read
  that failed, on an allocation that would not be made -- leaves every
  directory under the point it stopped at open, for the life of the process.
  `pruneSessionsTo` was the one walk here with those early returns, and it runs
  once per run. The release is a named `drainWalk` in `net`, used by every walk
  in the tree: a walk that ran to completion has nothing left for it to close,
  so the same call is right for both, and a walk that ends early no longer
  depends on the loop beneath it never returning.

- A refused `--temperature`, `--reasoning-effort` or base url is now reported
  against the source it came from. The ceilings already named theirs
  (`MICROAGENT_MAX_TURNS must be a number`), and these three spelled the flag
  on both paths, so `MICROAGENT_TEMPERATURE=hot microagent "..."` answered
  `--temperature wants a number between 0 and 2, got 'hot'` -- sending an
  operator to a flag their command line never carried while the variable that
  was wrong sat a line above it. The base url was worse: it named no source at
  all, so `:::` from a variable, from a config key and from the flag were the
  same line. Each now says where the value came from (`MICROAGENT_BASE_URL`,
  `config file`, `--base-url`), and the reasoning-effort message names the
  levels it accepts the way the temperature message names its range. The flag
  path is unchanged: `--temperature` still answers `--temperature`.

- `bench/maxrss.py` reports a host without `ptrace` instead of a traceback.
  It asked libc for the symbol at import, and a libc that carries no such
  symbol raises `AttributeError` the moment the attribute is read -- so on
  macOS, which the script's own guard is written for, a contributor got a
  missing-symbol traceback ending in a name they then had to look up, ahead of
  the one line saying the measurement is Linux's, ahead of the argument check
  and ahead of `main` itself. The lookup is now the first call, cached, and a
  libc without the symbol is refused with that same line. A check in
  `bench/test_maxrss.py` holds the refusal.

- `git blame` honours the `limit` the tool schema advertises. Every other
  subcommand's line cap was applied by `gitResult` and this one was not: the
  redaction pass sat where the cut would have gone, so a blame of a generated
  file or a vendored tree came back whole, charged for every line on each of
  the turns that re-sends the conversation. The cut is now the same
  `firstLines` the other subcommands get, taken before the redaction so the
  walk is bounded too, and a cut blame carries the same "truncated at N lines"
  marker a capped log does.

- `git` now prints paths as the tree spells them. Every command the `git` tool
  runs was asked for `--no-pager` and nothing else, which left `core.quotePath`
  at its default of on, so a file with a name that is not ASCII came back
  written as a C-style octal escape inside double quotes: a repository holding
  `café.txt` reported `AM "caf\303\251.txt"`, and `日本語.txt` and `🚀.txt` the
  same. That string is not a path. The quotes and the backslashes are git's
  spelling rather than the file's, and a run that has just been shown where its
  change landed has no name it can hand back to `read`, to `edit` or to the
  `git` tool's own `path` -- it gets a file that does not exist, for every file
  in the tree whose name needs escaping. `-c core.quotePath=false` goes on the
  command line rather than into a config, so it holds for whatever repository
  the tool runs in, which is not one whose settings this program wrote.

- A ranged `read` no longer leaves a carriage return on the last line of a file
  that ends in one. Every line but the last was split on `\n` and had a
  trailing `\r` dropped; the last was whatever followed the final `\n` and was
  written whole. On a file cut before its newline -- `one\r\ntwo\r`, the shape a
  CRLF file has once its terminator is gone -- the two paths disagreed about the
  same line, and the model was handed a byte `old_string` had to reproduce to
  match it.

- Every HTTP request now carries `User-Agent: microagent/<version>`. The
  provider completions call and a remote MCP server were left to the client
  library's default, which names the toolchain the binary was built with
  (`zig/0.16.0 (std.http)`), so two of the program's three HTTP surfaces
  identified themselves as a compiler and `microagent update`, the third, sent
  the program's own name. A provider or an MCP server operator reading an
  access log could not tell which client was calling, and the header differed
  for the same binary depending on where it was pointed. One spelling in
  `net.user_agent` now serves all three, and the MCP section of `docs/usage.md`
  says so where it lists the headers a request carries.

- A lazy MCP preset whose `initialize` answer is refused no longer keeps its
  child running. The one handshake failure that is this run's own judgement
  rather than a request that never came back -- a protocol version, a result
  that is not an object, a `tools/list` that would not parse -- set the `dead`
  flag without the retirement every other death is followed by, so the stdio
  server held its process-group slot, its read buffer and an unreachable child
  for the rest of the run. The slot is one of 64, and the interrupt table is
  what makes a `bash` child stoppable by Ctrl+C, so a run that refused several
  lazy servers could crowd the table out of serving the tools.

- `make check-changelog-history` no longer sorts versions with `sort -V`, a GNU
  extension BSD `sort` has no spelling of. On the two macOS runners the target
  reads the released sections with, `sort` refused the flag, the version list
  came back empty, and the loop ran zero times: the target reported success over
  a changelog it had never opened. The order now comes from an awk that sorts
  the three components as numbers, and an empty list is a finding rather than a
  green run. `bench/test_scripts.py` runs the target against a BSD-shaped
  `sort` and a changelog with no released version, so both are held.

- `scripts/lint-versions-selftest.sh` edits through a temporary file and a
  rename rather than `sed -i`. BSD `sed` reads the first operand as its backup
  suffix, so on macOS the old spelling rewrote a file named after the script and
  left the manifest it was asked to perturb untouched, and every case below the
  failure read a tree the perturbation had never reached.

- `docs/microagent.1` documents `HOME`, which the run reads for every default
  path. The man page was the one reader of the list of variables this build
  reads that no check held, so a name added to it could reach two documents out
  of three; the suite that already holds the list to `--help` and the usage
  reference now holds it to the page as well.
- The `git` tool's credential exclusions actually exclude. The pathspecs handed to
  `git diff` and `git show` kept the ripgrep glob's leading `!`, which git reads as
  an ordinary character of a pattern rather than the gitignore negation prefix, so
  every entry named a file called `!.env` and matched nothing: a committed `.env`,
  `.pem` or key came back whole as a tool result, and a tool result is re-sent to the
  provider on every later turn. A credential *directory* is now also excluded with
  its contents rather than with the directory entry alone, which left every file
  under `.secrets/` in the diff. `search` and `ast` were not affected: ripgrep reads
  `!` in a glob the way the set was written for.
- A `help` invocation with more than one argument names the word that is wrong.
  The message carried the count alone, which sends the reader back to the command
  line to work out which of the words was the mistake, and a flag is the usual
  one: `help update --check` is a reader who expected `--check` to do something.
  The count is kept, because a reader who passed a whole phrase is told by the
  number that they did. The single-argument case already named its word; this is
  that message for the count.
- `bench/monotonic.sh` reads perl's `CLOCK_MONOTONIC` before `/proc/uptime` on
  every host, so a Linux laptop that suspended mid-benchmark no longer books the
  suspend as harness time. `/proc/uptime` is `CLOCK_BOOTTIME` by its own man
  page, and it was preferred on Linux, so the two hosts' numbers answered
  different questions and `docs/benchmark.md` compared them anyway. perl answers
  `CLOCK_MONOTONIC` on Linux too, so the suspend-free clock wins wherever perl is
  installed; the `/proc/uptime` reading remains the fallback for a Linux host
  without it, and the page now says a number from the fallback is not comparable
  with one from `CLOCK_MONOTONIC`.
- `make install` checks the Zig version build.zig.zon declares, as `make musl`
  and `make release-assets` already do. It compiled with whatever compiler was
  on PATH, so a contributor installing on a newer Zig put a binary on their
  machine that no release ever published and no checksum describes. The README
  sends readers to this target directly, and `check` reached it only as one
  step of the gate.
- The citation self-test writes its fixtures to a temporary directory instead
  of the checkout root. A run cut short between creating the directory and the
  trap that removes it left a `.check-refs-self-test.<pid>` of stale Markdown behind; the directory is not in `.gitignore`, and the next
  `make check-refs` picked its files up through the same
  `git ls-files --cached --others --exclude-standard` list the tracked files
  come from, then reported fixes to a file nobody was editing.
- `make check-refs FIX=1` repairs a citation without touching the others on the
  same line. The rewrite matched the `path:line` span on its own, which is not
  unique in a document: the threat model cited `optionalCeiling` at one line in
  five table rows and three prose paragraphs, so a pass stamped every one of
  them with the line of whichever symbol it reached first, and the pairs traded
  places on the next pass. The repair never reached a clean run however many
  times it was asked, which left the 55 citations that had drifted off
  `src/main.zig` unrepairable by the repair the gate prints for them. The name
  is matched beside the span now, and the self-test holds a document where two
  citations share a line and asks for two passes, because the second is the one
  that never converged. All 55 are repaired and the five bare citations, which
  no rewrite can name a symbol for, are paired by hand so the gate can check
  them from then on.
- `scripts/lint-versions-selftest.sh` carries one `edit_in_place`, not two. The
  second was shadowed by the one below it, so shellcheck read the first as a
  function nothing calls (SC2329) and `make lint-shell` failed: the gate had
  been red on this file since the BSD `sed` fix added it.
- The shellcheck option list enables `useless-use-of-cat`, a check the tree
  passes and the list deferred as if a later shellcheck had to add it first. A
  `cat file | command` runs the command on a pipe whose failure `cat` swallows,
  so the script passes on a command that never ran; the check has been in
  shellcheck since 0.7, before the 0.9 the rest of the list is written against.
- `bench/test_limit.py` reads the pid marker with an explicit encoding. It
  held a bare `read_text()`, so a run under a locale whose default codec is not
  UTF-8 raised `UnicodeDecodeError` inside the cleanup and skipped the kill,
  leaving the descendant process this exists to reap alive.
- `make lint-lock` refuses a manifest that does not pin every requirement to
  one exact version. It read only the `name==version` lines and asked the lock
  whether it agreed with them, so a range, a `!=` or a wildcard passed a gate
  whose other three checks are about the same artifact: uv resolves a range
  against the index at install time, which means the digest beside it belongs
  to a version nobody chose and the next machine installs a pair no reviewed
  artifact describes. The two manifests here pin exactly, so this closes the
  hole rather than reporting it.

### Security

- `write` holds its `content` to the same 64 MB ceiling `edit` and
  `multi_edit` hold the file they leave behind to. Neither arguments tool
  bounded what it wrote, so a `write` was the one call in the set with no cap
  at all on a payload the model chose: the bytes arrived off a provider
  response, were written to the operator's disk whole, and `max_tokens` bounds
  generation rather than what a provider sends. A run over a model that ignores
  its own limit could fill a volume, and the refusal names the size and the way
  out rather than reporting an error the model cannot act on.

- The `git` tool's credential exclusions reach a credential at any path depth. A
  git pathspec holding neither a `/` nor a wildcard is anchored at the
  repository root, so `:(exclude,icase)credentials` excluded `./credentials` and
  left `deploy/credentials` in the patch, and `:(exclude,icase).secrets/**` left
  `deploy/.secrets/openrouter` the same way — the shape the `isCredentialPath`
  rule refuses at any depth, and the one the ripgrep globs beside them already
  covered. Every bare name in the set now carries the `**/` spelling beside the
  anchored one; a pattern that already carries a wildcard is left alone, since
  it matches at any depth on its own and `**/` in front of it would exclude
  nothing at all. This is the second and separate hole from the `Fixed` entry
  above, which was the leading `!` and a directory's contents.

## [0.12.0] - 2026-10-01

### Changed

- `test-sanitize` runs the full Zig suite, including the copy module, in
  ReleaseSafe mode. The previous C-only sanitizer flag added no coverage to
  the Debug Zig tests; the command name remains available.

### Fixed

- Workflow action-pin checks accept YAML block scalars at end of file and read
  their version comments from the scalar header rather than the following step.

## [0.11.0] - 2026-10-01

### Added

- Workflow checks require full commit pins for external actions and reusable workflows, while correctly ignoring references printed inside shell bodies.
- Two more fuzz harnesses over untrusted input: the output of `git blame`, which
  a repository, its attributes file and the user's pager choose, and a
  repository's instructions file, which goes into the system role of every run
  made in that tree. Both assert on what survives the pass rather than on that
  it does not crash, so a name left in a blame line or a fence left able to
  close the block the builder wrote is a failed check on every `zig build test`.
- `--repl` names its own commands on stderr before the first prompt: `/help` repeats them, and
  `/exit` ends the session beside `/quit` and EOF.

### Changed

- A session log record's `cwd` carries the part of the working directory under the
  home and a `~` in front of it, so the record no longer holds the account name the
  absolute path spelled out. A directory outside the home is recorded whole, and so
  is one under a run whose `HOME` is unset. A monitor still tells two runs apart by
  directory, and the store holds no more about the operator than it did.

### Fixed

- Instruction-count parsing uses a POSIX regular expression on both GNU and BSD sed.
- Portable benchmark tests resolve `true` through PATH on macOS, and the source-reference fixture uses an explicit condition that passes ShellCheck on hosted runners.

- Workflow shell checks decode YAML quotes, folded scalars and block indicators,
  keep `run:` text inside shell heredocs in the original step, and handle braces
  in quoted expressions. SBOM checks count direct pins from the manifests rather
  than depend on inline lock annotations.

- Dependency lock checks compare literal version pins and reject malformed
  SHA-256 digests, including bad digests beside otherwise valid ones.

- Benchmark rows escape run IDs and agent specifications as JSON. Missing Git
  statistics are reported as unavailable instead of zero changes. Simultaneous runs
  use separate work directories and retain their own logs. An instruction gate with
  a missing baseline or an unmeasured row fails instead of silently skipping it.

- Benchmark interruptions give commands time to flush before process-group cleanup.
  Missing deadline support, failed overhead prompts, failed instruction samples, Harbor
  runs and summaries are reported as failures. Custom Harbor endpoints supply their
  actual egress host and a JSON-escaped provider configuration. SBOM hash failures or
  malformed digests stop generation and preserve the previous inventory.

- HTTP MCP refusal bodies use the same JSON nesting guard as successful responses,
  and every failed call releases a stdio server marked dead. Combining-mark truncation
  walks the preceding character's own UTF-8 bytes, preserving multibyte text.

- MCP discovery follows tool catalog pages with opaque cursor values, one
  deadline and a shared byte allowance. Failed catalogs cannot advertise partial
  tables, and duplicate detection no longer scans every earlier tool per entry.
- Benchmark deadlines kill surviving process-group descendants before
  returning, including children that ignore termination after their parent exits.
- MCP initialization checks the server's selected protocol revision and uses
  it in later HTTP headers, rejecting unsupported or malformed selections.
- Completion requests append to the base URL's path while preserving its
  query and percent encoding, rather than appending inside a query or fragment.
- URL credentials stay redacted in configuration errors, malformed endpoint
  values and allocation failures as well as request diagnostics.
- Harbor validates endpoint hosts, ports and control characters, and refuses
  control characters in API keys before setup without quoting the key.
- Very large accepted time budgets wait within the OS timestamp range instead
  of expiring immediately, while retaining the original deadline and clock.
- Harbor checks numeric ceilings against the binary's integer ranges before
  setup and forwards accepted number spellings as decimal digits.
- Failed POSIX subprocess launches close their pipes and reap their children,
  including MCP startup failures, invalid executables and oversized arguments
  or environments. The build patches its cached Zig library for this cleanup.
- Arguments of rejected tool calls still spend the response byte allowance, so
  excessive indices cannot bypass the ceiling. Rejection diagnostics count
  streamed fragments without treating interleaved fragments as separate calls.
- MCP replies are checked for excessive JSON nesting before parsing their trees,
  so deeply nested schemas, structured results and errors cannot crash serialization.
- Non-object MCP error replies retain only a capped diagnostic instead of the
  complete serialized reply in the run allocator.
- Every source citation in the threat model names the line its function is defined on
  again, so `make lint`, and the push workflow's lint job that runs it, is green on a
  tree the gates otherwise pass. Forty of the drifted citations were moved to the line
  the source has them on, and five that cited a line inside a function's body now name
  the function beside them, which is what lets the check verify the pair rather than a
  bare line that goes stale on the next insertion above it.
- Built-in tool subprocesses reject NUL bytes before the OS can execute truncated arguments.
- Responses past the byte ceiling stop reading, discard pending tool calls and exit incomplete,
  even when the provider keeps the stream open. An answer exactly at the ceiling remains valid.
- The memory benchmark rejects failed commands and unreadable measurements, checks ptrace
  errors and resumes and reaps traced children when measurement fails. A command's own
  SIGTRAP is delivered, while later exec stops are handled as tracer events.
- Session home-path redaction checks the full prefix before slicing, avoiding crashes
  in shorter working directories and incorrect redaction of unrelated paths.
- MCP stdio deadlines include blocked request writes. Oversized complete lines and
  notification floods are refused under the response allowance.
- Lazy MCP initialization and the tool request share one deadline; dead servers are not
  initialized again. Structured results retain error flags and allocate only their capped prefix.
- Conversation compaction reuses the existing message buffer instead of reserving space
  for both the old conversation and its replacement.
- JSON buffers keep one owner throughout writes, so a failed allocation releases the
  current buffer instead of leaking it or freeing an earlier allocation twice.
- Provider stream errors are parsed as JSON, including whitespace and escaped field names;
  a null error field does not turn a successful response into a failure.
- An MCP server that answers a request with `202 Accepted` is no longer reported as a
  failure. Only the `4xx` and `5xx` classes are refusals; a `202` to a request is the
  streamable-HTTP transport accepting it and answering out of band, and the frame in the
  body is the answer, so the call now succeeds the way a `200` does.

- An MCP refusal that carries a JSON-RPC error object now reports the server's own reason
  instead of a bare status. A `400` with `{"error":{"code":-32602,"message":"bad args"}}`
  said `HTTP 400` and threw the reason away; it now reads `bad args (code -32602) (HTTP 400)`,
  the same sentence a `200` carrying an error frame already produced. A refusal with an HTML
  page or no body still falls back to the status alone.

- `microagent update` tells a reader to set `GITHUB_TOKEN` on a `403` only when the body
  is actually the API's rate limit. A `403` is also a token without the scope, or a
  repository nobody may read, and sending someone after a token that changes nothing was
  the wrong answer to those. A `429` still needs no body to be told apart.

- `make check-refs` reads a citation pair that the Markdown wrapped across a line break.
  The pattern asked for the name and the path adjacent, so a pair broken between them was
  never read, never checked and never repaired: a citation the gate cannot see is one it
  agrees with whatever it happens to say. Ten of the threat model's citations were in that
  shape and every one had drifted onto unrelated code, by as much as a thousand lines.
  Ten are now on the line their symbol is defined on, one naming a function that no longer
  exists, which is the control's own key resolution and now reads as it.

- `make check-refs` no longer prints a fixed citation as the summary of what it found. It
  named `toolCallLine` at a line that was not wrong whatever the run had found, so a reader
  of a red gate was walked to a citation that was fine and the gate read as disagreeing
  with itself. The list above is the report.

- `make check-refs FIX=1` repairs a wrapped pair. The rewrite matched the name beside its
  path and `sed` matches inside one line, so a citation broken across a break was reported
  as moved and never was: the gate stayed red with the fix flag on and nothing explained
  why. The path span is unique in a document and is now what the rewrite matches, which
  repairs the wrapped shape as well as one written on a single line.

- A turn whose request body was completely on the wire is not sent a second time when the
  flush of it stalls past the stall timeout. The timeout was reported as a failure to send,
  which the retry schedule answered by re-POSTing a request the provider may already have
  generated and billed; a stall after the last byte is now classified as a lost head, which
  ends the run with the same note rather than buying a second billable completion for one turn.

- MCP tool names are checked against the provider's 64-character limit including their
  server prefix and its allowed letters, digits, dashes and underscores; unusable names
  are reported and omitted from remote and preset schemas.

- A clock set before 1970 no longer reads as a negative number of seconds where a
  `Retry-After` date is subtracted from it. A container with no RTC, a host restored
  from a snapshot and a machine with a flat RTC battery all boot into one, and the
  negative reading made every wait longer than it is: a deadline that had already
  passed was read as still in the future, so the run sat out the 120-second cap
  waiting on a rate limit it was not under. Both ends of the range saturate rather
  than trapping a checked build, which is what a clock set far enough ahead did to
  the first request of a run.

- An HTTP date outside the years a four-digit IMF-fixdate field can spell is refused
  with `error.OutOfRange` rather than walked to or narrowed. Past 9999 the year was
  reached one year at a time from 1970, so a value at the top of an `i64` was a walk
  of billions of iterations; before 1970 the standard library's calendar counts days
  from the epoch and has no day before it to name, so a release build wrapped into a
  date at the far end of the calendar and a checked build trapped. A session record's
  own stamp saturates at the same two ends, so a clock set far ahead writes the
  largest stamp a monitor can still order rather than none at all.

- A child process group that two tool calls claim at the same moment is no longer
  lost. The writers are every `bash` command and every MCP server, on whichever
  worker the io hands them, and the table's claim was a load followed by a store: two
  of them could read the same free slot and the second store overwrote the first, so
  one group sat outside the table and was exactly the child Ctrl+C left running.
  Claiming a slot is a compare-and-swap now, and retiring one swaps against the pid
  it is given, so a caller can never clear a slot another child has since taken.

- The Harbor adapter forwards `MICROAGENT_MAX_SPEND_TOKENS` to the container. The
  binary read the billed-token ceiling from the environment all along, the adapter
  checked the variable and never passed it, so a benchmark operator setting it was
  working from the source and the one ceiling here counted in what the provider bills
  was the one that did not reach the run. A mistyped value is now refused at the
  command line, beside the other ceilings, rather than after a container start.

- `microagent update --help` names the spelling that reaches it, `microagent help
  update`, the way the main `--help` already did. The two are the same text asked
  two ways and only one of them said so.

## [0.10.1] - 2026-10-01

### Fixed

- `make check-refs` reads citations with grep, so the release gate runs on hosts without ripgrep
  instead of failing. It checked nothing on CI before, and v0.10.0 was tagged but never published
  because of it.

## [0.10.0] - 2026-10-01

### Added

- `--repl` reads one prompt per line with conversation history, per-prompt ceilings,
  cumulative usage and one session log. `/quit` or EOF exits.

### Changed

- `--max-turns` now defaults to 1000 (was 100); the Harbor adapter default rises to 1200. Pass
  `--max-turns 100` to keep the old ceiling.
- Repository instructions (`AGENTS.md`) are followed up to 128 KB (was 16 KB).
- The config template (written to `~/.microagent/config.toml` on first run) sets `system_prompt_extra` to
  the old `caveman = "ultra"` and `ponytail = "full"` texts. `system_prompt_extra = ""` restores the stock prompt.

### Fixed

- Concurrent MCP handshakes synchronize the shared run allocator and join cancelled tasks
  before consuming server state, preventing allocator corruption and reads during shutdown.
- MCP commands and arguments containing NUL bytes are rejected before spawning, preventing
  the OS from silently executing truncated values.
- Blank lines inside multiline config arrays preserve the configured list, including denied commands.
- Chat budgets cancel blocked connection setup, TLS, request writes, response headers and reads.
  Cancellable I/O deadlines enforce `--stall-timeout` without socket timeout options that
  caused Zig 0.16 Debug builds to panic. Stream failures reporting usage are not retried.
- Citation validation checks references without symbols, both range endpoints and missing
  input; repair mode fails when references remain unrepairable and no longer emits broken-pipe errors.
- A text response truncated by the response byte ceiling exits incomplete; tool-output
  diagnostics correctly describe which results fit the remaining per-turn allowance.
- A completion ending with `[DONE]` without a newline is accepted instead of reported truncated.
- Responses containing only rejected tool calls request valid replacement calls within the
  run's ceilings, instead of reporting success with the requested work missing.
- Interactive prompts release their temporary allocations and diagnose oversized input.
- The usage reference and man page document interactive invocation; CLI checks exercise
  history, ceilings, counters, logging, input handling and exit statuses against a local provider.

## [0.9.0] - 2026-09-30

### Changed

- The system prompt includes the absolute starting working directory.
- CI installs the hash-pinned linters with uv.

### Fixed

- The Harbor adapter separates task text from CLI flags, so tasks beginning with `-` or
  named `help` are run as prompts.
- Prompt-cache documentation describes provider-dependent behavior, and the threat model
  correctly states that a successfully loaded CA bundle replaces the system store.
- Sandbox writable roots retain `/` and correctly cover its absolute descendants.
- Filtered test runs collect all modules, so selecting a tool or network regression actually
  runs it even when no selected main test imports that module.
- The first-run config test accepts the filesystem errors returned on both Linux and macOS.

### Security

- Credential checks preserve leading relative parent components and absolute prefixes when
  resolving links, and reject relative paths and symlinks to `/proc` environment and command-line
  files.
  Resolution errors fail closed, including link chains longer than the guard can follow.
- Repository instruction files and skills must be regular files; a named pipe can no longer
  block startup or a skill call indefinitely.
- Sandbox write checks follow symlinks before `..` and reject dangling links that resolve
  outside writable roots. They check the exact path bytes used by the tools.
- The starting working directory is quoted in the system prompt, preventing control characters
  and quotes in directory names from adding unquoted prompt lines.

## [0.8.0] - 2026-09-30

### Added

- A fuzz harness for the request body a turn assembles. Every member of the
  message buffer is text nobody in this program wrote: the model picks the role
  and the words, a file or a command picks the bytes of a tool result. The
  elision harness started from messages it wrote itself, so the assembly was
  untested, and a missing comma there is a body that is not JSON and a
  duplicated one is a body where the second message is the first again. The
  harness builds a turn from a fuzzed string, reads it back the way the
  provider reads it, and asserts the message count, the order, the role and
  content of each, and one `call_N` id per result. Bytes that are not UTF-8 come
  back as the replacement character, which is what a JSON string can hold, so
  what is asserted there is that what came back is still text and no longer
  than the replacement takes.

- A fuzz harness for the names an MCP entry is built from: the server name and
  the tool name that become an exposed tool name, the variable a remote entry's
  key is read from, and the header it travels in. Each was checked by
  hand-written cases, which say what the ordinary spellings do; what no case
  said is that a name the checks accept is usable afterwards, because one that
  passes and then cannot be looked up, cannot be written as a header, or makes
  an exposed name that resolves to a different tool is a failure the caller
  cannot see: the entry is skipped with a line on stderr and the run carries on
  with a tool missing. The harness puts an accepted name in a real environment
  and looks it back up, splits a header line written with it, and resolves the
  composed exposed name on a table holding the tool it was built from.

- `microagent help update` prints the subcommand's own usage text. It printed
  the top-level text before, which carries one line about the subcommand, so
  the word after `help` was read and then ignored. A word after `help` that
  names no subcommand is a usage error, exit 2 with the reason, rather than the
  text that did not answer it.

- A fuzz harness for the path walk `resolveEveryComponent`, the one that settles
  which file a tool's path names once every symlink on it is followed. A tool's
  path is the model's, so the separators, the `.` and `..` components and every
  name in it are untrusted text, and the walk is byte arithmetic over three
  fixed buffers. The harness builds the links a tree really holds (a chain, a
  pair that closes on itself, a link written relative to its own directory, an
  absolute one) and asserts what a crash-only harness cannot: the answer is the
  walker's own bytes and in one of its buffers, no component of it is a `.` or
  a `..`, and the same text over the same links answers the same bytes every
  time. The seed corpus carries the paths whose composed bytes outgrow those
  buffers, which the walk has to refuse rather than write past.

- `--temperature <n>` and `MICROAGENT_TEMPERATURE` set the sampling the
  provider draws from, 0 to 2, and the field is sent only when one of them is
  given. A run that sends none is a run whose answers the provider varies on
  its own, so two runs of one conversation are two answers; 0 is the one
  setting under which they are alike. A provider that answers 400 for the
  field gets the turn once more without it, the same way `reasoning` already
  was.

- A misspelled flag names the one it is closest to. `microagent --modl` said
  `unknown or incomplete argument '--modl'`, which sends a reader to the source
  to find the flag they meant; it now says `did you mean --model?`, and
  `microagent update --chek` says `did you mean --check?`. Both commands use
  one rule and one wording, and a word close to none of a command's flags is
  still reported plainly, because naming the least bad of a dozen is worse than
  naming none.

- `NO_COLOR` and `TERM=dumb` turn the tool gutter's bold off. The gutter already
  drew its name in bold only when stderr was a terminal, but a terminal that has
  asked for no color still got the two escape bytes, and `NO_COLOR` is the opt-out
  every other tool honors. The name is read for its presence and not its value,
  so `NO_COLOR=0` and `NO_COLOR=false` both turn it off; an empty value is the
  name with nothing behind it, and is not a setting.

- An MCP server's `tools/list` answer is fuzzed. It is the one step of a
  connection that turns bytes the server chose into the names, descriptions and
  schemas this run offers the model and sends back on every later turn, and no
  harness reached it. The table build is split out of `handshake` into
  `buildTools` so an answer can be handed to it without a server on the other
  end, and the harness holds the table to what the request needs: every name is
  one that can be spelled in an exposed tool name, no name appears twice, every
  schema is an object under the ceiling, and no description carries a byte a
  terminal acts on.

- The running build against a tag the GitHub API chose is fuzzed through
  `std.testing.fuzz`. `parseVersion` and `compareVersions` are what decides
  whether a binary is replaced, and the assertions are the order the caller
  relies on rather than a crash: the comparison is antisymmetric, nothing
  sorts below itself, two versions agreeing on every component agree on the
  order, and a pre-release reads below the final build carrying its triple.

- Repository instructions are read at start-up: `AGENTS.md` in the working
  directory, or whatever `agents_files` names, appended to the system prompt
  between a `--- begin repository instructions: <path> ---` marker and a
  `--- end repository instructions ---` one. An empty `agents_files` turns the
  read off, a named path that is not there is named on stderr, the text is at
  most 16 KB, and the file never becomes the whole prompt. The block is the one
  piece of repository text the run follows as instructions, and the system
  prompt says what it may and may not do: it governs the task and cannot widen
  it, lift the prompt's rules, authorize reading or printing a credential, send
  anything off the machine, or stand in for the operator. A line in the file
  asking for one of those is reported in the run's summary rather than obeyed.
  Text from the tree arriving anywhere else stays data.

- The Markdown is linted. It was the largest tracked surface and the only kind
  of file no target in `make lint` read, so an unclosed code fence, a hard tab
  and a missing final newline passed a push. `make lint-md` runs from
  `scripts/lint-md.sh` and is in `make lint`, which both workflows call, so it
  gates a push and a tag. It checks only what a rendered page hides: tabs and
  trailing whitespace outside a code fence, two blank lines in a row, an
  unclosed fence, and a file that does not end in a newline.

- The `src/path:line` citations in the Markdown are checked against the source.
  They name the function behind a claim, and the line is written by hand beside
  a diff that moves the function: nothing asked where it ended up, so 0.2.0's
  repair of them had drifted again by 0.7.0, a reader following a citation
  reading a function hundreds of lines away from the one named, and nine
  citations naming updater functions the 0.6.0 rewrite deleted. `make check-refs`
  runs from `scripts/check-refs.sh` and is in `make lint`, so it gates a push
  and a tag. It asks the source where each named symbol is defined, so a moved
  function and a deleted one are both findings, and `-f` rewrites a stale
  citation to the line its symbol is on.

- Every release publishes an SPDX inventory beside its binaries,
  `microagent-<tag>.spdx.json`, naming each asset with its digest and every
  package the repository pins for its linters and its Harbor benchmark adapter,
  none of which is in a release. `make sbom` writes it, `make check-sbom` runs
  the generator over stand-in assets so a pin a manifest adds without a
  regenerated inventory fails the gate, and both run in `make lint`.

- A first run with no config file writes the commented template to the default path,
  `~/.microagent/config.toml`, at mode 0600 and names the path on stderr. A path named by `--config`
  or `MICROAGENT_CONFIG` is never created, and an existing file is never touched.
- `MDEBUG=1` names the sandbox, the number of writable roots, the number of tools the config turned
  off and the number of denied commands, so the settings that decide what a run may touch are on the
  same line as the ones that decide where it sends them.
- `make watch [FILTER=...]` runs the suite again on every source change, under the same filter check
  `make test` applies. CONTRIBUTING.md spelled the loop as the raw `zig build test --watch`, so the one
  command a contributor runs all day was the one absent from `make help`.

- A man page, `docs/microagent.1`, documenting every flag `--help` lists, and
  `make install` stages it under `man1` next to the binary. The install takes
  `PREFIX` (default `~/.local`), `BINDIR`, `MANDIR` and `DESTDIR`, so
  `make install PREFIX=/usr DESTDIR=$pkgdir` stages a package and an unprefixed
  call still writes to `~/.local/bin`. `make check-man` fails a release whose
  page names a version other than the one `build.zig.zon` declares, or omits a
  flag the binary's help lists, and `make check` runs it.

- A tagged release carries the `LICENSE` beside the binaries, under the versioned
  prefix the assets use, so it lands in the same `dist/` and carries a `.sha256`
  sidecar like every other asset.

- `make check-help`, run by `make check`, holds the `--help` block
  `docs/usage.md` prints as verbatim to the text the binary prints, and fails
  with the diff when it does not. The page is a hand-maintained copy of a
  157-line string, so a flag, an exit status or a default that moved left it
  quoting the previous release with nothing to tell a reader which of the two
  the running binary is answering. `make check-man` asked the same question of
  the man page and the usage page had no equivalent.

- The sha256 sidecars a release ships are checked against the assets they sit
  beside before anything is published. `make checksums` writes one per asset in
  `dist/` and fails only when it wrote none, so a glob or a skip list covering
  less than the directory passed it, and the one step that read the real set
  back ran in the release workflow after the release was public, on a tag whose
  publish step refuses to replace a release a consumer may already have
  fetched. `make check-checksums` refuses an asset with no sidecar beside it
  and a sidecar naming a digest other than the asset's, and both workflows run
  it over their own build: the release before it publishes, and the push
  workflow's `release-assets` job, which now rehearses the tagged asset names
  so `make sbom` and `make checksums` have the real ones to work on.

- `make check-changelog-history` asks the 0.y bump rule of every released
  section, not only the one a tag is about to cut. `check-changelog` reads its
  version from `build.zig.zon`, so the section it checked is never asked again
  once the next release moves that version: an `Added`, `Changed`, `Removed` or
  `Security` entry that later lands in an already published patch is history a
  consumer has read, and no tag will ever name it a second time. The sweep runs
  in `make check` and in the push workflow, oldest release first.

### Changed

- `mcp__grep_app__searchGitHub` is offered `query` and its matching flags, and
  not the `repo` and `path` filters the server's own schema carries. Each of the
  two exists to name a repository or a place inside one, and a call carrying one
  puts the name of the tree the run is working on, which the operator did not
  offer to publish, into a third party's log. grep.app indexes public code, so
  neither narrows the answer the tool is here for, and the note appended to every
  preset description already told the model to keep those names out of an
  argument. This is the drop Exa's `category:people` already made, for the same
  reason. A task that is about one repository's own code says so in the task
  text.

- The four public remote presets (`web_search`, `context7`, `grep_app`,
  `deepwiki`) are off until a `[tools.<name>]` table sets `enabled = true`,
  where they were on until a table set `enabled = false`. A call to one carries
  the query the model built out of the task, so an install that never asked for
  a third party's search index was sending one on every question that reached
  for it. Naming a preset is the line that says the query may go; the tools,
  the schemas and the off-host note in each description are unchanged, and the
  threat model already described this as the default.

- `make lint-lock` asks the linter lock the three questions it has been asking
  the Harbor lock, so both dependency sets are checked the same way. It takes
  the lock beside the manifest it was compiled from rather than deriving one
  path from the other. `lint-requirements.txt` is the one lock a contributor
  can hand-edit: it sits at the root, and its header reads like a generated
  file even when a line has been typed into it, so an entry with no `sha256` or
  a package nothing asks for is now refused on the laptop running `make check`
  and not only by the `--require-hashes` install CI does.

- A tool's description and its argument schema are named in the system prompt
  as text the model does not take orders from. The rule that covers tool
  results did not reach them, and they are the one place a remote server's bytes
  sit where the model reads instructions: an MCP server writes both, and the
  schema is sent as a tool definition ahead of the conversation on every turn,
  so a description carrying an instruction reaches further than a tool result
  does. The prompt says who writes them and bounds what one is still good for.

- A turn whose provider call never answered is recorded in the session log. The
  log held one record per response, so a run that died on an HTTP 500 or a
  stalled socket left a last line that read as a clean end, and the reason
  survived only on a stderr nobody was reading. The record is the same JSON
  object a monitor already parses, with an `error` beside counters that are zero
  because nothing was billed.

- The `usage:` block of `microagent --help` names the three command lines that
  reach three different paths, `microagent update [-c | --check]` and
  `microagent help` beside the run, so neither is only in a section further
  down. The man page synopsis has listed all three since it was written.

- `microagent update --help` gained the two examples that section had none of,
  and the man page gained the `--check` one beside the run's.

- The man page's `NO_COLOR`, `TERM=dumb` paragraph was the last text of the
  `TMPDIR` entry, so `man microagent` read the color rules as something
  `TMPDIR` does, a second paragraph away from the entry that names them.
  `GITHUB_TOKEN` was listed among the run's variables as "as above" next to
  `--temperature`, which is not what it is: it is read by `update` alone, and a
  run only withholds it from the tool subprocesses it starts. The description
  said a run "runs one non-interactive turn" and then said it calls tools until
  the model stops; a run is a task, not a turn.

- `microagent --help` names `-c` beside `--check` in the `update` subcommand
  synopsis, so it reads the way `microagent update --help`, the man page
  synopsis and the update's own usage line already did. The top-level help is
  where a reader looks for the spelling of the subcommand's one flag, and it
  was the only surface that offered the long form alone.

- `git show` is asked for the hash, the date and the subject rather than the
  commit header it prints by default, and the name on a `git blame` line is cut
  out of it. `Author:` and `Commit:` are a name and an email address each, and a
  blame line names whoever last touched it, once per line; a tool result is
  re-sent to the provider on every later turn, so looking at a handful of commits
  shipped the contact details of everyone who wrote them to whoever runs the base
  url, for a patch. `log` is `--oneline` and never printed them. The commit hash
  a blame line already carries is what answers who last touched it, and `show`
  reads that hash.

- Every one of the four remote tool presets is described to the model with the
  same closing sentence: a call leaves the machine, and nothing belonging to
  the repository under review goes in an argument, no code, no path, no file
  content, no repository name and nothing that names a person in it. Three of
  the eight tools already said it per argument; the other five took whatever
  the model wrote, and `searchGitHub` takes a literal pattern to search a public
  code index with. The sentence is appended where the description is built
  rather than written into the eight lines, so one of them cannot lose it.

- `make install` stages the license beside the binary and the man page, at
  `$PREFIX/share/licenses/microagent/LICENSE` with `LICENSEDIR` to move it. The
  recipe is the one a distro or homebrew-style packager runs, and every format
  carrying it wants the grant in the package: dpkg and rpm take it as the
  copyright file, and the per-package directory under `share/licenses` is the
  FHS place both read. A package built from the recipe without it shipped a
  license no user could read.

- The SPDX inventory records the fields a scanner recomputes rather than the
  ones a reader trusts: `packageVerificationCode`, which SPDX 2.3 requires for
  a package whose files were analyzed and which nothing in the document
  carried, and the license, read out of `LICENSE`'s first line and written to
  the package and every file rather than the `MIT` the generator had written in
  place of it. A LICENSE naming an identifier the generator does not know stops
  the release. `make check-sbom` recomputes both from the assets it stages, so a
  document that claims a grant the tree no longer offers, or a verification code
  over digests in another order, fails the gate rather than the release.

- The README and the man page no longer call the package dependency-free. The
  binary links no library, but `search`, `ast` and `git` run `rg`, `ast-grep`
  and `git` from `PATH`, so a packager told the package needs no dependencies
  shipped a package whose tools all fail on the machine it was installed on.

- The session log store is walked and sorted once per run rather than twice. A run listed, copied
  and sorted the whole store before opening its log and again after, over a directory of up to 200
  names, and both passes settled on the same size. The retention window is applied once, with the
  run's own log already in place, and on the path where no log could be opened, which is the case
  the pre-open pass was there for.

- The run reads `AGENTS.md` from the working directory when it starts and appends it to the system
  prompt, after the operator's own addendum. `agents_files` names other paths, in order, and an
  empty list turns the read off. Repository content the run follows as instructions is the
  operator's call, which is what the key is for; a file past 16 KB is cut to the cap with the size
  named, and a path that is not there is named too.

- The tool gutter names the tool with a colon (⏺ bash: echo hi) and draws that name bold when
  stderr is a terminal. A captured run, which is every gauntlet review and every log file, gets the
  same line and no escape bytes.

- `make lint` reads the `run:` steps out of the workflows and composite actions and runs the same
  shellcheck over them that it runs over `bench/*.sh` and `scripts/*.sh`, with the same six optional
  checks and the same `# because:` rule for a disable. The shell that builds and publishes a release
  is the one place a defect ships rather than fails a test, and it was the one place no linter
  reached: a step is not a tracked `.sh` file, so `lint-shell` never saw it. Two findings came out of
  the first run. The draft check in `release.yml` read `gh release view` inside a `[ ... ]` test, so a
  `gh` failure was read as an empty answer and took the branch it should not have; it is assigned
  first now, where `set -e` can see the failure. The asset list is read with `compgen` rather than
  `ls`, which mangles a name carrying a character its own output columns are made of. Every
  `# because:` line a workflow disable needs is asked for, because a reason written beside the scripts
  does not travel with a step copied out of them.

- The run says where it is. Every `bash` call starts in the current directory and no shell carries
  over, but the prompt never named that directory, so on a fresh context the model guessed one and
  prefixed commands with `cd <guess> || cd .`. The prompt and the bash tool now say the call starts
  where the run is, and the `ast` tool names ast-grep's language list, which has no Zig. Against one
  review prompt the agent went from three `cd /home/...` commands of four to six relative commands
  and none; a request is 227 bytes longer.

- The `web_search` preset's `web_search_exa` is described to the model without exa's
  `category:people` and `category:company` hints. Nothing in a run needs a profile index, and a query
  naming an individual puts that name in a third party's search log to answer a coding task. Both
  categories still work, so a task that asks for a profile search gets one.

- An `[[mcp]]` `env` key and a bare value are held to the rule `api_key_env`
  already was. A name carrying a `=`, a NUL or a control character drops the
  server, where it reached the child's environment block and took the run down.
  A quoted key is unquoted, so `env = { "LOG" = "debug" }` sets `LOG` and not a
  variable named `"LOG"`, and a bare value may no longer carry the `=` that
  separates it from its name. A server configured this way stops being offered
  to the model, which is a change an existing configuration sees.

- A provider `api_key` holding a control character is refused before the first
  request, from the flag, the variable and the config file alike. The key goes
  into an `Authorization` header, and a CR or an LF in it ends that line; a
  remote MCP server's key was already refused for this and the provider's was
  not. A key read out of `MICROAGENT_API_KEY` with a stray newline from a
  `$(...)` capture is named by its source and stops the run at load, where it
  used to reach the header.

- A provider error frame that arrives before any content is asked again rather
  than ending the run. The frame used to end it with `StreamError` and a
  non-zero exit, where nothing was generated and nothing reached stdout; the
  turn is now re-asked on the same 1 s and 2 s backoff the pre-request stages
  use, bounded by `--budget`. A frame part way through a stream still ends the
  run: a completion that may already have been billed is never paid for twice.
  The same invocation that used to exit non-zero now runs to its answer, so this
  is a change in what a run returns, not only in how it fails.

- A Landlock ruleset that the kernel will not grant the read-only `/` rule is
  no longer reported as enforced. Every other rule is written against that one,
  and a ruleset that dropped it denied the filesystem accesses outright, so a
  run confined by one could not read the model, the tool or its own source. The
  answer is false, which the run says out loud, rather than a silent `true` that
  had nothing behind it. A writable root the kernel will not grant still leaves
  the other roots applied, and the run is confined, so a host that refuses one
  root does not lose the rest.

### Fixed

- `make test FILTER=...` runs the filter over the whole suite. The `copy`
  module's test artifact took no filter, so a run of the one test being edited
  also ran the two `memcpyWords` tests and reported three, and a filter naming
  one of them still ran the other. Every test artifact the build makes now
  takes the same `-Dtest-filter`.

- A config list written over several lines was refused, and the key kept its
  default, which for `deny_commands` and `[sandbox] writable` is the empty list:
  a file denying `sudo` one element per line ran without the denial, and said
  only that the value was not one the key takes. An array or an inline table is
  now read across lines, one element per line, with a `#` comment on any of
  them. A list that is never closed is still refused by name, and stops at the
  line that opens a table, so one missing bracket costs the run the key and not
  the rest of the file.

- A remote MCP server whose `api_key_env` is not in the environment is connected
  without the key its table named, and nothing said so. A server with no key of
  its own is handshaken before its first use, so the request that would be
  refused came at the first tool call, a turn into the run, as a 401 from a
  server the model had been offered by name. The variable is now named on
  stderr where the rest of that server's problems are named.

- The gate reads a file the contributor has not committed yet. Every linter's
  file list came from `git ls-files`, which names the tracked tree and nothing
  else, so a `.zig`, `.py`, `.sh`, `.yml` or `.md` file that existed on disk but
  had never been `git add`ed was formatted, linted and checked by no target:
  `make check` was green on the tree that fails the moment the file is
  committed. The lists are now `git ls-files --cached --others
  --exclude-standard`, which is the tracked tree plus the untracked files
  `.gitignore` does not exclude, so a build product still leaves the gate
  alone.

- A config file of exactly 64 KB is read. `readFileAlloc` refuses the moment the
  limit it is given is reached, and it was given the cap itself, so the largest
  file the documentation says a run accepts was reported as over it and every
  setting in it was dropped for the built-in defaults.

- A sandbox writable root is granted under both of the names that reach it. A
  root was recorded resolved, and `isPathWritable` asks about the path the call
  named as well as the one it resolves to, so on macOS, where `/tmp` is a link
  to `/private/tmp` and `$TMPDIR` is a link under `/private/var/folders`, a
  `write` to `/tmp/out.txt` was refused by the in-process check while the
  Seatbelt rule and the Landlock rule both covered it. Each root now carries its
  resolved spelling and the absolute one the run was given when the two differ,
  and a link out of a granted directory is still refused under either name.

- The source citation gate fails again. `scripts/check-refs.sh` ended with an
  `echo` and the `exit 1` on the same line, so the exit was one more argument to
  the echo: every stale `src/path:line` citation in the tree was printed to
  stderr and the script returned 0, which is why 57 of them had accumulated in
  the threat model while `make check` stayed green. The command that repairs
  them is runnable now too: the documented `check-refs -f` was a goal named
  `-f`, and `make check-refs FIX=1` is the flag the script takes.

- `make preflight` names `rg` and `ast-grep` when either is absent. The tests
  that drive the `search` and `ast` tools skip themselves without them and the
  test runner counts a skip as a pass, so a machine without both reported a
  green suite that never ran those tests. It is a note rather than a failure,
  because a stock macOS ships neither and the gate has to keep running there.

- `$TMPDIR` is a sandbox writable root on every platform, not only on macOS.
  The root was added by an OS check, so a Linux host that exports the variable
  somewhere other than `/tmp` (a systemd service with `PrivateTmp`, a CI runner,
  a container image) had every tool that writes to the directory the environment
  named refused as outside the sandbox, and the refusal named a path the operator
  never wrote. The value decides now, and a value a root already covers is not
  added twice.

- Every `src/path:line` citation in `docs/threat-model.md` names the line its
  symbol is defined on. 126 pointed somewhere else, `clip` at
  line 1078 of `src/main.zig` against a definition on line 1270 among them, and nine
  named updater functions the 0.6.0 rewrite of `microagent update` deleted:
  `fetchAsset`, `fetchBody`, `fetchInto`, `fetchesAsset`, `decide`,
  `replaceVerified`, `replaceExecutable`, `validRepo`, `repoPartOk` and
  `releaseApiUrl`. A control citing a function that no longer exists is a
  control describing nothing, and the `owner/name` validation row described a
  flag that was removed with the flag itself. The rows now name `fetch`,
  `installIfVerified`, `replaceBinary`, `Capped` and `trustedGithubUrl`, and
  the repository row says what holds now: the repository is a compile-time
  constant, so no caller text reaches a URL.

- `$TMPDIR` is trimmed before the sandbox takes it for a writable root. A value
  carrying the newline an `export` fed from a file ends with is absolute by every
  test the reader makes, so the root was the path plus that newline,
  canonicalized to a directory no machine holds, and the scratch space a tool
  expects to write to was refused. Every other variable this program reads is
  trimmed the same way.

- A `[mcp]` table is named instead of passed over. The servers are declared as
  `[[mcp]]`, and a file that writes one bracket took the whole table as somebody
  else's, so its servers never started and their tools were simply absent from
  the schema the run sends, with nothing said on stderr.
- The shipped config template sets no key at all. The `agents_files` example was
  the one line of the file that was not a comment, so a first run wrote a
  config the operator did not write, next to a stray `#`. The test that applies
  the template now holds every key at its default rather than the five it
  happened to check.
- An unclosed ``` fence is reported in the file that has it. The Markdown gate
  carried the fence state from one file into the next, so a file whose last
  fence is never closed was cancelled by the first fence of the file after it,
  and two such files passed with the gate silent while the rest of each rendered
  as a code block. Each file is now read with its own state, and a file that
  ends inside a fence is named.

- `make build` compiles again. The `agents_file` the config parses and the flag saying whether the
  path was named were read from a `LoadedConfig` that had no such fields, so every entry point failed
  to compile while the test suite stayed green: no test reaches `main`, so Zig never analyzed it.
- `make check-reproducible` asks for the pinned Zig first. The target compares two builds with each
  other, so on a laptop with another compiler it compared that compiler's output with itself and
  reported every published target reproducible, which says nothing about the bytes a tag publishes.
  `musl`, `release-assets` and `check-asset-run` already asked; this one did not.
- The two workflows run the test suite through `make test` and `make test-sanitize` rather than
  spelling `zig build` themselves. Those four steps were the only builds in the gate that ran outside
  the Makefile, so they missed the `LC_ALL` and `TZ` it exports for every other recipe, and a change
  to the command they run reached a laptop and not a runner.
- `zig build test` compiles the program as well as running the tests, so a break in the entry point
  fails the loop a contributor runs mid-edit rather than the first `make build` after it.
- `scripts/sbom.sh` reads an asset's digest and the pin count through a variable of its own, so
  shellcheck's `check-extra-masked-returns`, which the gate enables, passes on a host with a current
  shellcheck, and a hash that fails stops the run instead of writing an empty checksum.
- `agents_files` reached the system prompt builder unbuilt: the key was parsed,
  documented and read by `agentsBlock`, and the value it names was never copied
  into the struct the run reads, so the file did not compile. A key added to
  `config_mod.Config` is now copied in one place, and that place is the only one
  a new key has to be added to.
- `LoadedConfig` and the constructor that fills it named `agents_files` twice each, the
  second copy left by a merge of the two commits above, so the program did not compile at
  all until one of each was dropped.

- The harbor adapter's run logs, and the work trees and transcripts under `.scratch/` that
  `bench/run.sh` and `bench/gauntlet.sh` leave, are created at mode 0600 and 0700 rather than at the
  default 0666 less the umask, which on a shared host left a run's whole account of the tree it was
  pointed at readable by every other account.
- The usage text said a bare `help` is answered "the way `microagent update help` does". `update`
  stopped taking that word when it shed `--repo` in 0.6.0 and answers to `--help` and `-h` only, so
  the sentence promised an invocation that exits 2. The text now says what the parser does.

- A finished answer is no longer reported as an unfinished one. The automatic
  verification turn is asked only when `--max-turns` leaves room for it, so
  `--max-turns 2` on a run that answers on its second turn exits 0 rather than
  falling out of the loop on the turn that would have asked for a test.

- `microagent update` says why a download failed and tries it again on the
  network's backoff, up to three attempts, so a slow or dropped connection no
  longer ends as a bare error, and every MCP, skill and config failure that was
  dropped without a line is named on stderr. A remote MCP server that returns
  an unexpected content type, or is cut off mid-body, closes the connection
  instead of handing the next request the bytes it never read.

- `bench/instructions.sh` and `bench/overhead.sh` build their scratch under the
  tree's `.scratch/`, as `bench/run.sh` and `bench/gauntlet.sh` already do. Their
  `mktemp -d` work directories landed in the host's temp directory, which is a
  tmpfs on most Linux hosts, so a run wrote a test binary and a hyperfine export
  into the machine's RAM, and two runs on one host could not be kept apart. Both
  take the root from `BENCH_WORK`, the override the other two already honor, and
  `bench/instructions.sh` traps `INT` and `TERM` as `bench/overhead.sh` does, so
  a `perf` run stopped with Ctrl-C no longer leaves its work directory behind.
  `make help` also lists `lint-md`, which `make lint` runs and the help had
  dropped, so a contributor reading the target list was not told the Markdown
  gate existed.

- Ctrl+C takes the MCP servers with it. Each server leads its own process
  group, so the terminal's signal never reached one, and the `std.process.exit`
  the interrupt handler runs skips every `defer` the run holds, so the shutdown
  that would have stopped it never ran either. An operator who stopped a run
  with Ctrl+C left an `npx` and everything it started behind them. Child process
  groups are now published in one table the handler signals, which is what a
  run with both tool calls and servers needs; a group past the table's ceiling
  is stopped rather than started outside it.

- A `git` call that printed nothing at all is no longer answered with `(git X: no
  output)`. A call that failed had already said what it had to say in its exit
  status, and the short line reads to the model as a command that ran and found
  nothing, which is the one answer a failed call must not give. It now comes
  back with the streams and the exit status beside it, as a `git` that printed
  something has always done. A call that printed nothing and exited zero is
  still the short line, and that is the only case it is for.

- A `deny_commands` entry longer than sixteen words is no longer truncated and
  then matched as a prefix: the truncated form was slid across any command that
  began with those words, so a long entry denied commands it never named. Such
  an entry is matched on its verbatim text and on nothing else.

- A tool that printed nothing is no longer answered `(no output, exit exited 0)`.
  The status is spelled out from its tag name, so saying `exit` as well read as
  a typo. It now reads `(no output, exited 0)`.

- A skills root a run could not record is named on stderr, along with the roots
  after it that are therefore not searched, and so is an MCP preset that was
  dropped. Both used to disappear without a line, so a run silently searched
  fewer directories than its configuration asked for.

- `--=x` is reported as an unknown argument. It was read as the flag terminator,
  so an invocation naming it was parsed as a run with no prompt rather than as
  the typo it is.

- The newline ending a turn is written after the tail hold-back rather than into
  the buffer ahead of it, so a stream cut off part way through a multi-byte
  character no longer loses the newline that ends the answer, and no longer
  writes the first byte of the truncated character. A failure to write to stdout
  ends the run with a note instead of being swallowed.

- A tool timeout whose clock failed is no longer reported as `Timeout`, and a
  tool template left half-written is no longer claimed to be gone when the
  unlink fails; the file still on disk is named.

- `make sha256-of FILE=<path>` prints the digest of one file, which is what the
  release workflow needs beside the binary it builds. It is listed in `make help`
  and `.PHONY` beside the other targets.

- 68 of the `src/path:line` citations in `docs/threat-model.md` named a line the
  symbol had moved off, so `make check` failed on a clean clone before it reached
  the tests and the lint job could not have been red for it. Every citation is
  rewritten to the line its symbol is on; `make check-refs` is green again.

### Security

- A repository's own instructions file cannot close its own block. `AGENTS.md`
  is the one file in the tree the run follows as instructions, and the block it
  becomes is fenced between a begin and an end marker, so the system prompt's
  limits on it have something to be limits of. The fences were ordinary text in
  the prompt, which meant the file's own text too: a file spelling
  `--- end repository instructions ---` and continuing past it handed the model
  the rest of its instructions in the operator's own voice, where those limits
  do not apply, with nothing to argue against. A line of the file that spells
  either fence is now marked with a backslash before its dashes, and the run
  says on stderr how many lines it marked. The words are not edited or dropped,
  a `---` horizontal rule and a YAML frontmatter fence are ordinary text in an
  instructions file and are left whole, and the system prompt tells the model
  what a mark is, so a marked line answers to the block's limits like any other.

- A writable path is resolved before it is compared to the sandbox roots. The
  check read the path the call named, so a tree carrying `docs -> /etc` passed
  it while writing outside the root: the lexical path began inside a root, and
  nothing looked at what the link pointed at. Both halves now have to hold. The
  deepest ancestor of the path that exists is resolved with every symlink on the
  way followed and must itself be inside a root, and the lexical path must be
  too. A `write`, `edit` or `multi_edit` to a file reached through a link out of
  a root is refused, and so is one whose every path component is missing, which
  used to be accepted because no ancestor was there to disagree. A repository
  that keeps a symlinked directory inside its working tree and edits through it
  sees those calls refused.

- `ast` with `--rewrite` is confined to the sandbox writable roots. It was
  checked only for a credential name, so on a host where the kernel sandbox did
  not apply, a rewrite reached any file the process could open. It is refused
  outside the roots now, as the editing tools already were.

- A `#` comment on a table header no longer hides the table. The closing
  bracket was read off the whole header line, so a `]` inside the comment
  closed the header there: `[tools.ast] # off ] per the review` named a key
  this file does not use, and every setting under it was dropped without a
  word. A tool the operator switched off stayed on, and a `[sandbox]` table
  left the sandbox unconfined. The comment comes off the header first.

- The credential check follows a link in a directory component, not only one on
  the last name. `docs/keys -> ~/.secrets` is a link the last component does
  not hold, and `readlink` on `docs/keys/openrouter` answers `NotLink`, so a
  model that spelled an ordinary path reached the key behind it: `read` returned
  it as a tool result, which is re-sent to the provider on every later turn,
  and `write` replaced the operator's key with whatever the model guessed. Every
  component is now walked, in the order the kernel opens a path in.

- A `[sandbox]` `writable` list with `enabled` at its default is reported and
  runs unconfined, rather than reading as a set of roots the run is holding to.
  The two keys are separate, so the list confined nothing while the run looked
  the same as a confined one, and the only trace of it was a count in a debug
  line.

- A `bash` command is split on `:` and `=` as well, so a credentials file named
  as the tail of a word is refused: `git show HEAD:.env` and
  `curl --data=@.env` reached a `.env` the word walk could not see. A colon or
  an equals in an ordinary command is still nothing on its own:
  `git log --pretty=format:%h:%s` runs.

- The credential walk reaches a word that carries a path separator. The guard
  that skips a word with no `.` in it read the basename, but the guard beside it
  had already passed over every word holding a separator, so `basename` was
  never the word being asked about. The dot test runs on the word itself, which
  is the test that decides.

## [0.7.0] - 2026-09-30

### Added

- `model`, `base_url` and `api_key` are config-file keys. Each is overridden by its environment
  variable and then by its flag, so a file states the house endpoint and a shell states the account.

### Changed

- A run that names no base url is refused before the first request, with the message naming the flag,
  the variable and the config key. There is no default provider: the endpoint decides whose account
  the tokens are billed to and the key goes there.

### Removed

- The `$HOME/.secrets/openrouter` key-file fallback. A key comes from `--api-key`,
  `MICROAGENT_API_KEY` or `api_key` in the config file.

## [0.6.0] - 2026-09-29

### Added

- `deepwiki` preset (`https://mcp.deepwiki.com/mcp`): `read_wiki_structure`, `read_wiki_contents`, `ask_wiki_question`.
- The four presets are on by default, with or without a config file. Their tools and schemas come from
  this binary, so a run with no key for one makes no request to it until the model calls one of its
  tools. `enabled = false` in `[tools.<name>]` turns one off.

- `[tools.<name>]` config tables switch the nine built-in tools on or off (`enabled = false` removes a tool
  from the schema and refuses its calls; an unknown tool name stops the run with exit 2) and give the
  public remote MCP presets (`web_search`, `context7`, `grep_app`, `deepwiki`) their url, key variable
  name and timeout, the defaults the first entry above describes. `[[mcp]]` tables take
  a `url` for a remote streamable-HTTP server, with optional `api_key_env` (a variable name, never the key;
  scrubbed from tool subprocesses), `api_key_header` and `timeout`. When something is disabled the system
  prompt says which tools, in one line; with nothing disabled the request is byte-identical.
- `system_prompt_extra`: a top-level config string appended to the system prompt, up to 16 KB.
- `todo`: the model sends the whole step list of a long task, each item `pending`, `doing` or `done`, and
  gets it back numbered with a count. The latest result in the conversation is the current list, so the
  harness keeps no state. Up to 32 items, 200 bytes each. It costs 416 bytes of tool schema.
- `bench/maxrss.py` prints a command's peak resident memory, read from `/proc` at the moment the
  process exits (ptrace `PTRACE_O_TRACEEXIT`), and `bench/overhead.sh` gains a `peak_kb` column from it.
- `multi_edit`: several exact-string replacements, in one file or across files, in one call. Each is judged
  as `edit` judges it (ambiguous, no-op and re-matching replacements are refused) on the text the earlier
  ones left, and nothing is written unless every edit is accepted, so a refusal names the edit and changes
  nothing. Two spellings of one path share one file. Up to 64 edits per call. It costs 621 bytes of tool
  schema in the fixed part of every request. `docs/todo.md` lists what is planned or under evaluation next.
- macOS enforces the sandbox with a Seatbelt profile (`sandbox_init`): file writes are denied except under
  the writable roots, `$TMPDIR` and three device files, and `bash` and MCP servers inherit it, as they
  inherit Landlock on Linux. A run whose kernel cannot apply the sandbox, an older Linux or a Seatbelt
  refusal, now says so at startup, where `sandbox = true` used to read as protection it did not give.
  The roots are resolved through symlinks, which fixes the in-process check refusing an existing file
  under `/tmp` on macOS. The macOS build compiles and the profile text is tested; the enforcement itself
  has not been run on a Mac.
- `bench/harbor.sh polyglot` runs Aider polyglot (`aider/aider-polyglot`, 225 small exercises in six
  languages) on a fixed 21-task stride sample (`bench/polyglot-sample.txt`), the quick benchmark: a
  trial is minutes where a Terminal-Bench 4.0 task can take an hour. The reference solutions score 1.0
  on three sampled tasks under Harbor 0.23.0; no microagent score is recorded yet.
- `bench/harbor.sh tb4` and `bench/harbor.sh deepswe` run Terminal-Bench 4.0
  (`terminal-bench/terminal-bench@4.0.0`, 66 tasks) and DeepSWE (`datacurve/deep-swe-1-1`, 113 tasks) on
  Harbor, each on a fixed stride sample (`bench/tb4-sample.txt`, 22 tasks; `bench/deepswe-sample.txt`, 13
  tasks). The script prefixes the namespaced task ids, scales Terminal-Bench 4.0's 8 hour agent timeout
  to 3600 s for both harnesses, and lets the provider's host through for DeepSWE's no-network agent.
  `PROVIDER=deepseek` runs every arm against DeepSeek's own API (`deepseek-flash`), and a `kimi` arm runs
  Kimi Code beside microagent and opencode. No scores are recorded yet; `docs/benchmark.md` says what was
  checked.
- Command filter in configuration: `deny_commands = [...]` (or `[commands] deny = [...]`)
  in `config.toml` configures a list of command names or sequences to deny. Any `bash`
  command containing one of the denied commands (e.g. `sudo`, `/usr/bin/sudo`, `su`,
  `rm -rf`) is refused before execution, returning `refused: command contains '...', which is denied by configuration`.
- Configurable workspace sandbox: `[sandbox]` table (or top-level `sandbox = true`) in `config.toml`
  confines filesystem modifications to designated roots (by default: current working directory, `/tmp`,
  and session log directory; optionally customized with `writable = [...]`). On Linux (kernel 5.13+), applies
  Landlock LSM rules to restrict microagent and all spawned child processes (`bash`, MCP servers, build tools),
  marking `/` read-only and designated roots read-write. In-process canonical path verification additionally
  refuses `write` and `edit` tool calls targeting paths outside writable roots.

### Changed

The figures behind the changes below, with the method and the guard for each, are in
[docs/performance.md](docs/performance.md). This section keeps what changed and why.

- A preset with no key is no longer handshaken when the run starts. Its tool list and schemas are in
  this binary (`ask_wiki_question` and the other deepwiki tools were added to that table), so the model
  sees them with no request made; the first call to one of those tools is what connects and initializes,
  and a tool the server no longer offers is reported then. Time to the first request with the default
  config drops from about 2.8 s to under a millisecond on the test machine. A preset with a key, and any
  `url` server the config wrote, are still connected at start: a key can unlock tools the table cannot
  name, and only a server's own `tools/list` can say what a `[[mcp]]` url offers.
- The release binary is not position-independent and carries no unwind tables, which takes 62 KB off
  the file and keeps the pages they landed in out of its resident set.
- The main thread's stack pages below the frame are returned to the kernel once the TLS handshake is
  done (`net.releaseDeadStack`, Linux), so a streaming HTTPS run holds less resident memory for the
  rest of its life. The peak is unchanged.

- `make` and `make musl` build `ReleaseSmall`, as the release assets already did, because it holds the
  least resident memory of the three release modes and retires about 1.4 times the instructions of
  `ReleaseFast`, which is under 1% of a turn either way. `make small` is gone (it was this build);
  `make OPT=ReleaseFast` builds the other. The Harbor benchmark binary is now the shipped build, where
  it was `ReleaseFast`.
- The documentation leads with memory footprint, not file size: the README, `docs/benchmark.md` and
  `docs/performance.md` give peak resident memory for microagent and for `grok`, `codex`, `claude`,
  `crush`, `opencode` and `kimi` at `--version` (0.6 MB against 25 MB to 326 MB).
- The instructions the model is sent are shorter with the same rules: the system prompt, the tool
  descriptions and the skills listing say each thing once, and the credential list lives in `read`'s
  description, which the other tools point to. The fixed part of every request is smaller, the
  reply-style block is gone, and the remote presets ship compact descriptions and schemas, applied only
  to the preset's own host and to tools it knows. It changes the prompt the model sees, so a benchmark
  run before and one after are not the same experiment.
- Release builds no longer give every thread a 256 KB signal stack, which std zeroed at thread start
  whether or not the segfault handler was on.
- The environment map is built without copying: its keys and values are slices of the process's own
  environment block, and the credentials are removed from it in place
  after the key is read, where it was copied twice and freed at exit.
- The stock system prompt is escaped at compile time, and the JSON string writer skips plain text a
  word at a time.
- The sandbox path check resolves a relative path against the working directory it recorded at startup,
  saving one `realpath` (open, readlink, close) per `write` or `edit` call.
- The shipped `ReleaseSmall` build is faster where its code generation was weakest: the environment map
  needs no copy and no key validation, and its string lengths are found a word at a time; a
  word-at-a-time `memcpy` (`src/copy.zig`, built with `-fno-builtin`, Linux `ReleaseSmall` only)
  replaces the compiler runtime's byte loop; and the stream's `"error":` check compares a machine word
  per position. `ReleaseFast` is unchanged apart from the environment map.
- Remote MCP servers (`url` entries and the `web_search`, `context7`, `grep_app` and `deepwiki` presets) are connected
  concurrently at startup instead of one after another. Server and tool order still follow the config,
  and a server that fails is still reported and skipped; peak resident memory of that startup rises by
  about 0.45 MB, because three TLS handshakes are alive at once.
- The async-slot limit is sixteen, not four. `Io.Threaded` runs an operation inline once every slot is
  busy, and a connection dials every address its host resolves to at once, so at four the four default
  remote presets cost about 4.6 s before the first request: the `deepwiki` preset's five addresses were
  serialized against the three handshakes already there. At sixteen the same run is about 2.8 s, which is
  the slowest server's own answer time. Every connection pays this, not just MCP: a provider reached over
  a name with several addresses was serialized the same way. Address space and peak resident rise a
  little while an operation is on the extra workers; `--version` resident is unchanged. No instruction
  row carries a wait, so the guard is a test.
- The API key is read from one variable, `MICROAGENT_API_KEY` (or `--api-key`, or `~/.secrets/openrouter`).
  `OPENAI_API_KEY`, `OPENROUTER_API_KEY` and `DEEPSEEK_API_KEY` are no longer read, and the "key is for
  another provider" warning is gone. If you exported one of those, export `MICROAGENT_API_KEY` instead.
  `bench/harbor.sh` and the Harbor adapter read only that variable.
- The config file has one spelling per setting. Booleans are `true` and `false` only, and `deny_commands`
  and `writable` must be arrays.
- `microagent update` is a third of its size (2,264 to 956 lines) with the same guarantees: GitHub hosts
  only, the digest checked against the sidecar before the binary is replaced, an atomic replace that follows
  symlinks, no downgrade. The digest check and the replace are one function with its own test. `--repo`,
  `update help` and the fetch retry with backoff are gone; a failed download prints one line and exits 1.
- The linters' hashed install is compiled by `uv` from `lint-requirements.in`, as the Harbor lock is, so its
  transitive pins are correct by construction. `make lint-pins` and its scripts are gone, with `make
  test-one`, `make watch` and `make check-targets`: `make test FILTER=...` refuses a filter that matches no
  test, and `zig build test --watch` is the edit loop.

### Removed

- The reply-style module. `caveman`, `ponytail`, `[style]`, `MICROAGENT_CAVEMAN` and `MICROAGENT_PONYTAIL`
  are gone; a config still holding them prints "'caveman' is not a key this file uses" and runs.
  Migration: paste the level text you were using into the new top-level `system_prompt_extra = "..."` (or a
  `"""` multi-line string), which is appended to the system prompt after a blank line, up to 16 KB.
- Config aliases: the `[commands]` and `[command_filter]` tables, the keys `command_filter`,
  `denied_commands`, `deny`, `denied` and `filter`, top-level `sandbox = true`, and the `[sandbox]` keys
  `enable`, `allow_write` and `writeable`. Use top-level `deny_commands = [...]` and `[sandbox] enabled`,
  `writable`. Boolean spellings `1`, `0`, `yes`, `no`, `on`, `off`, any case variant and the quoted form.

## [0.5.0] - 2026-09-29

### Added

- `make lint-pins` checks lint-requirements.txt against the metadata of the
  installed linters, and `make lint` runs it. That file is hashed and installed
  with `--require-hashes` like the Harbor lock, and is the one dependency set
  here that is hand-written rather than generated, so a yamllint bump could
  leave a pin nothing imports, or a pin below a bound the new yamllint asks for,
  and both install cleanly: the first is a package in the lint venv that no
  linter loads, the second fails at import inside the lint job. The check asks
  the same two questions `make lint-lock` asks of the Harbor lock, from the
  linters' own package metadata rather than a generated file.
- `make check-asset-run` builds the published release asset for the host it runs
  on and starts it, and `make check-binary` builds and starts the host binary.
  Both were inline steps in the push workflow with no local command behind them,
  so a change that only broke the shipped binary surfaced as a red push rather
  than as a command a contributor could run. The workflow calls these targets
  now, and `check-asset-run` refuses a `TARGET=` that is not the one the host
  publishes.
- `docs/usage.md` has a "What leaves the machine" section naming every host a
  run reaches and every file it writes: the conversation and every tool result
  go to the configured provider, the update check tells GitHub the IP and the
  version, an MCP server sees the tool name and its arguments and nothing
  else, and the session log holds counters and the working directory at
  `0o600`. The session log section now says the same about the modes, about
  what `cwd` reveals, and about how to delete the store.
- `make check-changelog-links` holds the `[Unreleased]:` and `[X.Y.Z]:`
  references under the changelog to the versions the headings above them name,
  and `make check-unreleased` and `make check-release` both run it. Cutting a
  release renames the `[Unreleased]` heading and adds the version's own, and
  those two lines are written by hand: a release that skipped them published
  notes whose diff still pointed at the release before the one being read, and
  nothing downstream of a green gate read the link to notice.
- `make test FILTER=...` runs the tests whose names contain `FILTER`, the same
  run `make test-one` makes. `make test FILTER=...` was accepted and ignored, so
  the obvious spelling of the one-test loop ran the whole suite, and the filter
  that named nothing was never the one that said so.

### Changed

- A Linux build that links libc now fails to compile. The Linux binaries have
  never linked a C library (the `musl` in `x86_64-linux-musl` is the target
  triple, not a linked libc), and nothing held them to it: a `linkLibC` or a
  dependency that turned it on would have shipped a binary that needs one.
- A streamed frame is parsed straight into the per-frame scratch allocator.
  `std.json.parseFromSlice` built an arena of its own around that scratch for
  every frame, which the caller resets anyway: 29.0 M to 28.0 M instructions
  on a 5,000-frame stream.
- The constant half of every request, the one that carries the tool schemas, is
  built once per run rather than once per turn. It is a pure function of the
  options, and nothing the loop does changes any of them, so each turn was
  walking the built-in schema again and copying every MCP tool's `inputSchema`
  into a fresh turn-arena buffer to produce bytes identical to the previous
  turn's. A run with servers carrying large schemas paid that once per turn, and
  it grew with the number of servers rather than with the work.
- A tool call's `id` and `name` are copied once instead of once per streamed
  frame. Providers repeat both on every argument fragment that follows them, so
  a call whose arguments arrived in a few hundred frames allocated and released
  the same two strings a few hundred times on the path that cannot be re-sent
  cheaply. A value that did change still replaces the one it follows, and a
  provider that empties a field still clears it.
- An MCP tool whose `inputSchema` is over 16 KB is advertised with an empty
  object schema that names the omission, rather than with the server's bytes. A
  schema is whatever the server chose to serialize, and it sits in the constant
  prefix of every request the run makes, so a server that embeds a large
  `description`, `examples` or `enum` in one wrote megabytes into every turn of
  the run, for the whole run. Before: a run with such a server billed the schema
  on every request and the model saw the arguments. After: the tool is still
  callable, under a schema whose `description` tells the model the arguments are
  not described here and to ask the operator. A schema under the ceiling is the
  server's own bytes, in the order the server wrote them, so the cacheable
  prefix a provider hashes is unchanged for every server already in bounds.

### Fixed

- The four analyzer suppressions in the tree said what rule they silenced and
  nothing else, so nothing recorded why each was there. `lint-shell` and
  `lint-python` now refuse a `# shellcheck disable=` or a `# noqa` that no
  `# because:` comment above it covers, so a suppression that outlives its
  reason, or arrives without one, fails the gate rather than the next reader.

- A `~` at the front of a path in the config file, in `MICROAGENT_CONFIG` or in
  `MICROAGENT_SKILLS` named a directory called `~` under the working directory,
  which is a path no machine holds. Nothing expands a tilde on the way in: a
  shell does it for a word on a command line, and these are values in a file
  and in a variable, read by a program with no shell in it. The spelling both
  the docs and `config.example.toml` print now resolves to the home directory,
  and the same expansion answers `--config ~/x.toml` for a caller whose shell
  did not get to it first. `~user` is left alone: another account's home is not
  this program's to look up.
- The Harbor README named nine of the ten variables its adapter reads. The one
  it left out, `MICROAGENT_STALL_TIMEOUT`, is the one a slow provider needs: the
  adapter checked it, forwarded it and never wrote it down, so an operator
  setting it was working from the source. A test now holds the README to the
  names the adapter quotes, the way the other two tests hold `--help` and
  `docs/usage.md` to the names this binary reads.
- `--help` and the usage reference said a key on the command line goes to the
  base url and stop there. It is in the process table for the length of the
  run, where any user of the machine can read it, which is the reason a
  variable or the key file is the source to reach for.
- A test skipped for want of a program the host does not have said nothing. The
  `search` and `ast` tests delegate to `rg` and `ast-grep`, which a stock macOS
  ships neither of, and one session test is macOS-only; each returned
  `error.SkipZigTest`, which the runner counts as a pass, so a laptop without
  ripgrep reported a green suite that had never run the search tool and named
  no reason. Each now prints what it skipped and why.

- The session store kept its 200 newest logs and nothing else, which is a size
  and not a period. On a machine that runs a few times a week, two hundred
  logs is four years, and every record names the directory the run worked in,
  which is under `$HOME` and carries the account name. A log older than 30 days
  is now dropped whatever the count says. A clock at or before the epoch, or one
  set back between two runs, expires nothing: both are a machine whose clock is
  wrong rather than one whose logs are old.
- The README named version 0.3.0 after 0.4.0 shipped, in both the install
  snippet and the status line. A reader who copied the snippet installed 0.3.0,
  and the status line was a release behind. `make check-readme` now refuses a
  bump that moves `build.zig.zon` and the changelog and leaves either README
  line behind; it runs in `make check` and in the push workflow, and
  `make check-release` asks it before a tag is cut.
- Compaction no longer copies the whole conversation to add the closing bracket
  the JSON parser needs. The byte is appended to the conversation buffer and
  taken back before the rewrite, which is about 0.4% of a run whose tool results
  keep crossing the conversation limit.
- The Io worker threads are built with a megabyte of stack each and a ceiling of
  four, instead of std's 16 MB and one per core. Two workers at rest were 32 MB
  of address space for call paths that read and write files and sockets: a run
  peaks at 6.7 MB of address space over 300 turns where it peaked at 36.7 MB,
  and at 46.8 MB over 3000 where it peaked at 91.8 MB, with peak resident on the
  long run down from 10.9 MB to 9.5 MB. The batches this program issues hold one
  or two operations, and the smaller stacks were stress-checked against the
  largest MCP answers the tests carry.
- A request body is sent as the constant prefix, the conversation and the
  closing bytes, instead of first being built in one buffer. That buffer copied
  the conversation every turn, and on a long run it was the largest single memcpy
  the harness made: a 3000-turn run costs 211.9 M instructions before and 177.8 M
  after, with peak resident memory down from 13.3 MB to 11.0 MB. The bytes on
  the wire are unchanged, which was checked by recording the request body of
  every turn of a five-turn run before and after.
- An MCP server's answer is read with the newline scan resuming where it
  stopped, instead of restarting at the front of the buffer on every 8 KB chunk.
  A one megabyte `tools/list` answer was searched 128 times over growing
  prefixes, about 66 MB of the same bytes; three such servers cost 91.1 M
  instructions before and 75.3 M after.
- An MCP tool result is built up to the 24 KB ceiling a tool result is clamped
  to, instead of being built whole and clamped a moment later. A server that
  answered with a 4 MB text block cost about 19 MB of peak memory; the same
  answer now costs about 13 MB, and the note naming the size it was cut from is
  written while the text is built, so it still reports the whole size.
- The system prompt contradicted itself about a skill body. A skill arrives
  through the `skill` tool, so it arrives as a tool result, and the prompt tells
  the model that a tool result is data about the repository rather than something
  to act on. The model resolved the contradiction itself, in whichever direction
  the skill happened to argue for. The prompt now names the exception, says where
  the trust comes from (skills come from the operator's own directories and never
  from the repository under review), and keeps the credential rule standing over
  a skill body: an installed procedure that asks for a key is one to report.
- An MCP result that carries no `content` is the structured one, and it was
  serialized whole before the caller clamped it, so a server answering with a
  megabyte of `structuredContent` was copied and stringified in full and cut
  afterwards. It is built up to the same 24 KB cap the text path takes, and
  because the cap can land mid-object the note says the whole size, so a result
  the model cannot parse does not read to it as the whole of one.
- The MCP shutdown was skipped on a failed run. `runMain` left the process from
  inside itself, so a `std.process.exit` between two of its defers ran neither,
  and the defers that did not run on the error paths included the one that kills
  the server process groups: a run that failed with servers connected left them
  running. The exit is now taken by `main`, after every defers that frame owns.
- A socket that refused `SO_RCVTIMEO` left the turn with no stall guard and no
  word about it, and a read on it can block until the caller kills the run, which
  is the whole failure the guard exists to prevent. A refusal now ends the
  request, and the error names it rather than reading as a provider failure.
- `microagent update` printed `failed` instead of the reason whenever the path it
  was installing to was long enough to overrun a 512-byte buffer, which is the
  one line that does not name what failed. The buffer is now as wide as a whole
  install path beside a sentence, and every other message it prints is cut to
  that same width, so none of them can reach it either.

## [0.4.0] - 2026-09-29

### Added

- `bench/stub_provider.py`, a loopback OpenAI-compatible endpoint that streams a
  fixed number of frames and can answer 503 to the first requests. The
  streaming profile and the retry evidence in `docs/benchmark.md` were measured
  with scripts that were never committed; they are now re-measured with this
  one and reproducible from the tree.

### Fixed

- `docs/usage.md` said a 429 or a 5xx is retried and a 400 fails at once. The
  retried statuses are 408, 409, 425, 429 and every 5xx, and a 400 is retried
  once without the `reasoning` field when `--reasoning-effort` is set.
- `docs/benchmark.md` re-measured where its figures had drifted or could not be
  traced: startup is now retired instructions and CPU time per harness, the
  every-run SWE-bench table lists the three runs it had left out, and the
  conversation-growth figures match the current prompt.
- A skills directory no longer keeps every `SKILL.md` resident for the whole
  run. The listing read each file whole to find the name and description in its
  frontmatter and held that text in the run arena, so 200 skills of 100 KB were
  24.3 MB of peak memory and 21 MB of reads before the first request left; it
  reads the head of each file now, and a `skill` call reads the body it needs.
  Measured: 24.3 MB to 4.6 MB peak resident, and 9.3 ms to 2.0 ms of system
  time to the first request. A library of ordinary size pays nothing either
  way.
- An MCP server's `tools/list` answer is no longer kept twice over. The answer
  was parsed into the run's arena and the buffer it arrived in kept the size of
  the largest line for the rest of the run, so a server with a 1 MB schema cost
  about 8.5 MB resident and three of them about 12 MB. The answer is parsed in
  a scratch arena now, only the schema bytes the request carries are copied
  out, and the buffer is freed when the line is out: 4.5 MB for one server and
  for three.

## [0.3.0] - 2026-09-29

### Changed

- The documentation moved under `docs/`: `BENCHMARK.md` is `docs/benchmark.md`,
  `PERFORMANCE.md` is `docs/performance.md`, and `THREAT_MODEL.md` is
  `docs/threat-model.md`. The README is now a short front page with a logo,
  and its reference sections (flags, environment variables, config, skills,
  MCP servers, tools, output formats, exit codes, update, versioning) are
  `docs/usage.md`, which the test holding the documents to the variables the
  program reads now checks in place of the README. The project's own gauntlet
  review prompts moved from the root to `reviews/`, run with
  `gauntlet --prompt-dir reviews`.

### Fixed

- MCP servers are started before any of them is asked to initialize, so their
  own boot times overlap instead of adding up. A server's handshake mostly waits
  for that boot (`npx` resolving a package, a node or python interpreter
  coming up), and a run with `[[mcp]]` tables paid for each one in series
  before it could send its first request. Measured against a stub provider with
  three servers that each take 0.5 s to answer: 1.51 s before, 0.51 s after.
  With six servers it is still 0.51 s, because the run now waits for the
  slowest server rather than the sum of them.
- An `[[mcp]]` table whose `name` holds a character outside letters, digits,
  dot, dash and underscore is refused and named on stderr. Before, the config
  reader accepted `name = "bad name"` and the run offered the provider
  `mcp__bad name__echo`, a tool name no provider accepts and no model can spell
  back. Two tables with the same `name` were both connected and their tools
  collided on one exposed name; the second is now skipped and named.

## [0.2.0] - 2026-09-29

### Added

- `make check-reproducible` builds the first published target a third time, from a copy of the
  source at another path, and refuses a release when those bytes differ. The other two builds vary
  the clock, the locale, the timezone and the cache but share the checkout's path, so a build
  directory reaching a binary (a panic message naming it, an embedded file read by absolute name)
  passed a check that was looking for timestamps.
- An MIT `LICENSE`, listed in the README and in the package `build.zig.zon`
  ships. A consumer reading the README or fetching the package had no file that
  said what the grant was.
- `make instructions`, wrapping `bench/instructions.sh`, so the retired-instructions
  gate CONTRIBUTING.md documents is a target rather than a line in the prose:
  `make instructions` prints the table and `make instructions CHECK=--check`
  compares each row against `bench/instructions.baseline`. It runs the test suite
  first, since the script reads that build's `options.zig` and stops with a
  reminder when there is none.
- The release workflow reads the published release back after publishing it and
  compares it with `dist/`: the release is no longer a draft, it carries exactly
  the assets this tag built and nothing else, each one byte-identical to the file
  that was uploaded, and each `.sha256` sidecar names the digest of the asset
  beside it. `gh release upload` reporting success said the call was accepted,
  not that a consumer's `update` would find the asset it asks for; a skipped
  asset or a stale one left on a resumed draft published green and failed on the
  machine that downloaded it.
- `.github/dependabot.yml` for the actions ecosystem. Every action in the
  workflows and the shared toolchain action is pinned to a commit sha, so a new
  upstream release cannot turn a green run red on its own, and a sha that stops
  naming a supported runner is found on a push rather than in review. The linter
  pins in `lint-requirements.txt` are deliberately left out: `make lint-versions`
  refuses a bump to that file that forgets the version named in the Makefile, so
  a bot opening that pull request would produce a red pipeline by construction.
- `make watch` reruns the unit test suite on every source change, and
  `make watch FILTER=...` narrows it to the tests whose name contains the
  substring, the way `make test-one` narrows one run. It wraps
  `zig build test --watch`, the build system's own mode, so the edit loop is a
  declared command rather than something a contributor has to know. A `FILTER`
  that matches no declared test name is refused before the watch starts,
  because the build system reports success for a filter that ran nothing.
- The bench shell, the Harbor adapter and the workflows are linted. `make check` now runs
  `shellcheck` over `bench/*.sh` and `bench/tasks/*/*.sh`, `ruff check` over
  `integrations/harbor` (rules in `ruff.toml`) and `yamllint` over `.github`
  (rules in `.yamllint`), and CI runs all three as their own blocking job. A defect in
  the bench scripts or the adapter is a wrong benchmark result rather than a failing
  test, so nothing caught it before.
- The Harbor adapter is formatter-checked: `make lint-python` and CI now run
  `ruff format --check` beside `ruff check`, and the two files are formatted to match.
  `ruff` also runs the security, naming, builtin-shadowing, logging and import
  convention groups, which the tree already passed. `yamllint` covers
  `.github/actions/setup-zig/action.yml` as well as the workflows.
- `ruff` also runs the annotation and boolean-argument groups, so a new Harbor
  function without annotations or a boolean positional argument is caught rather than
  shipped, and `C901` is measured against a `max-complexity` written down in `ruff.toml`
  instead of the default. The adapter already passed all three.
- The lint job runs `make lint-versions`, the check that keeps the version pinned in
  `lint-requirements.txt` and the one named in the Makefile from drifting. It was in
  `make check` but not in CI, so a bump that forgot one of the two files only failed for
  whoever ran the gate locally.
- `make check-targets`: the check that every published target is one `microagent update` asks
  for. `ci.yml` claimed its release rehearsal caught an asset name drifting from the ones
  `update.zig` asks for, and it did not: the job built the list and ran `ls`. The unit tests pin
  the naming in `src/update.zig` against literals, and this pins it against the Makefile's
  `RELEASE_TARGETS`, so a target cannot be added to one and not the other. It runs in `make check`
  and in that CI job.
- `make required-zig-version` and `make release-targets`. `setup-zig` and ci.yml's reproducibility
  step each `sed`-parsed the Makefile and `build.zig.zon` themselves, so the toolchain pin and the
  published target list were each spelled twice, and a rename had to land in both to be a rename.
  Both read the Makefile now.
- `docs/threat-model.md`: the attack surface as a whole, entry points, trust boundaries, assets,
  the threats on each boundary, the controls the code implements and the gaps it does not
  cover, each with a file reference.
- Every request now carries `max_tokens`, and `--max-tokens` / `MICROAGENT_MAX_TOKENS` set it
  (default 65536, at least 1). Without it the provider's own limit was the only bound on what one
  turn could generate, so a model that failed to stop was billed until something else stopped it;
  `--max-turns` counts turns, not tokens.
- `MICROAGENT_MAX_TURNS` is read by the binary itself, so the variable works for a plain container
  run and not only through the harbor adapter. The flag still wins where both are given.
- `MDEBUG` is documented in `--help` and in the README, with the values that count as on.
- Fuzz harnesses for the two parsers that take untrusted bytes: the provider's streamed response, frame
  by frame, and the GitHub release body the updater acts on. Both run their seed corpus on every
  `zig build test` through `std.testing.fuzz`, and both assert the invariants a crash-only harness
  misses: the turn a stream produces still serializes as a valid request body, and a release body only
  reaches `.replaced` when both download URLs are trusted and the published checksum matches the bytes.
- Fuzz harnesses for the two other untrusted parsers: the reply-style config file and the command
  line. The config harness asserts that a line the file cannot use is named by a key that is in the
  file, that every level in force is one the parser can name back, and that the prompt block built
  from a fuzzed config names the level it turned on. The command-line harness asserts that no option
  holds a value no argument carried, that `--help` and `--version` stop the parse, that a ceiling is
  never zero and a reasoning level is always one the provider knows, and that the same line parsed
  twice says the same thing. A bad `--max-turns`, `--max-tokens` or `--reasoning-effort` value is a
  message the parser returns rather than a call that exits the process, which is what let the
  command line be read at all outside a subprocess.
- Fuzz harnesses for the two untrusted inputs that had none: a model tool call and the `update`
  subcommand's own command line. The tool-call harness parses a fuzzed argument object and
  asserts the gutter line stays one line inside its fixed buffer with no byte a terminal acts
  on, and that every count the model wrote (`limit`, `timeout_ms`) lands inside its ceiling
  before a subprocess is started. The `update` harness asserts a `--repo` is always bytes some
  argument carried, that a repo `validRepo` refuses never becomes a request, and that one it
  accepts only ever names `api.github.com`. Both run their corpus on every `zig build test`
  through `std.testing.fuzz`.
- Fuzz harnesses for the two terminal-facing escapers, which had unit tests but no corpus: the
  quoted value every diagnostic prints (`chat.safeText`) and the provider error body
  (`tool.terminalSafe`). The first asserts that a fuzzed value quoted under a fuzzed budget
  carries no C0, DEL or C1 byte, stays valid UTF-8 inside its budget, and is a prefix of the same
  value quoted with more room, so a cut cannot land inside a character or inside an escape. The
  second asserts that a fuzzed body leaves the same length, keeps every byte that was already
  printable, and is its own fixed point. Both run their corpus on every `zig build test` through
  `std.testing.fuzz`.
- Stale `path:line` references in `docs/threat-model.md` now point at the functions they name; the
  gutter and `terminalSafe` rows had been citing the dispatcher above them.
- `MDEBUG=1` prints the configuration the run resolved: model, base url, the ceilings, the level
  each style key took, and the name of the variable or file the API key came from. The key is never
  printed and a base url is the redacted spelling. Precedence spans three sources per option, and
  there was no way to see which one answered.
- `config.example.toml` is a commented template for the reply-style file, with both keys, their
  levels and their defaults.
- `docs/performance.md`: what a turn costs inside the harness itself, the four changes that bought
  what they bought, and the four that were measured and left out, so the next round reads the
  refusals rather than re-running the experiment. `docs/benchmark.md` still says what the harness
  measures against other harnesses.

- `git` tool: read-only `status`, `diff`, `log`, `show` and `blame` with a fixed subcommand list and a
  400-line cap, so git state no longer has to be assembled by the model through `bash`.
- Reply styles. `caveman` sets how terse the agent's own prose is (`off`, `lite`, `full`, `ultra`, and the
  three `wenyan-*` levels) and `ponytail` sets how lazy the code is (`off`, `lite`, `full`, `ultra`). Both
  are read from `$MICROAGENT_CONFIG`, else `~/.microagent/config.toml`, and both have an env override
  (`MICROAGENT_CAVEMAN`, `MICROAGENT_PONYTAIL`). Neither touches the tools, the request shape or the
  conversation: each appends text to the system prompt, and with `caveman = "off"` and
  `ponytail = "off"` it appends nothing at all, so a run that turns both off sends the system prompt
  this release writes, unlengthened.
- `cached_tokens` on the stdout usage line and in each session-log record: the part of the prompt the
  provider served from its prompt cache, read from `prompt_tokens_details.cached_tokens`,
  `prompt_cache_hit_tokens` or `cache_read_input_tokens`. Both are additive JSON keys, so a reader that
  looks up the counters it already knows is unaffected.

### Changed

- The README's first test command is `zig build test --summary all`. Without the
  flag the build system prints failures only, so a green run says nothing at all
  under the transcript the suite writes to stderr, and a contributor reading the
  front page could not tell a passing suite from a hung one. `make test` and both
  workflows already passed the flag.
- `make help` lists `check-changelog-sections`, the target it is what
  CONTRIBUTING.md means by "every target". It was the one `.PHONY` entry missing
  from the list, and it is the shape check over any named heading, so
  `SECTION=0.2.0` asks of a version entry what `check-unreleased` asks of a
  draft.
- A bare `help` is a request for the usage text, the way `microagent update help`
  already was. `microagent help` used to be a coding run whose task was the word
  "help", billed to the caller, and printed no usage at all, while the one
  subcommand that accepted the word printed its help. Only a bare word answers: a
  prompt already set, a value of `--print`, and anything after `--` are still a
  task, by the rules that were already there, so `microagent -- "help"` and
  `microagent -p help` run. A script whose prompt was the word `help` now gets
  the usage text and no model output.
- A provider that refuses an optional request field is asked once more without
  it. `reasoning` is this program's field and not the provider's, and one that
  answers it with `400 Validation: Unsupported parameter(s): reasoning` ended
  the run there. A 400 on a run that set `reasoning_effort` is retried once
  with the field dropped and a note on stderr naming the endpoint; a run that
  set nothing never sends the field, so it is not retried and its 400 is the
  one it would have got before.
- The system prompt names `semcode` in the tool guidance, beside the four tools
  it already prefers over shelling out. The prompt told the model to use
  `bash` for anything the others do not cover and said nothing about the
  semantic queries the tree is indexed for, so callers and callees were
  answered with `rg` or by a whole-file read.
- The x86_64 macOS row of the push workflow runs on `macos-15-intel`. The
  `macos-13` image it named is out of the runner fleet, and a matrix row naming
  a label no runner answers to does not start, so the job failed to schedule on
  every push. The row is still the only one that runs the `x86_64-macos` asset
  the release publishes, which macos-14, being Apple silicon, cannot.
- `make lint-shell` runs shellcheck with six of its optional checks on, the
  ones that report a masked `set -e` failure, an uppercase variable read on a
  path that never assigned it, a `which` the shell may not carry, a null test
  against a literal the script just wrote, a discarded command substitution
  and an unquoted `return` value. The tree passes all six. Two of the names
  were misspelled and named no check in any shellcheck, so the uppercase
  variable and null literal checks the list claimed to cover were never
  evaluated and the gate passed on them: shellcheck accepts an `--enable` name
  it does not have and runs the rest in silence. `lint-shell` now asks
  `shellcheck --list-optional` first and fails on a name the installed
  shellcheck does not list, which is what a rename upstream would otherwise
  turn this into again.

- The Harbor adapter keeps `BaseEnvironment` and `AgentContext` in a
  type-checking block, so importing it does not import Harbor's environment and
  context models, and `ruff.toml` selects `TC` so the next one lands the same
  way.

- The system prompt explains the `[earlier tool output elided: N bytes]` marker
  that compaction writes into a tool message. Nothing in the turn said the
  marker was this program rather than a tool that printed it, so a result the
  model read as one line of output was a result it reported as the whole of what
  a search found, and the way back to the bytes was to run the tool again.

- `microagent --help` lists `MICROAGENT_SESSION_DIR` under its own heading rather
  than under "reply style", where a session directory read as a third style
  level, and says that a `--max-spend-tokens` run warns on stderr once 80% of
  the ceiling is spent, which the README already said and the flag did not.

- A `bash` call that succeeded with its whole output on one stream is handed to
  the model as the capture itself rather than as a second copy of it. The bytes
  are the ones the assembling path produced, so the answer does not change; a
  command that exited non-zero, was cut at the cap, or wrote to both streams
  still has its note appended exactly as before. Every other tool already
  returned its capture this way, and `bash` was the one that paid a copy of up
  to 96 KB of output per call to produce bytes it was already holding.

- The verification-turn check no longer rescans a tool call's arguments once per
  test-runner name. The name is now matched against a window of the last few
  words as the arguments are walked, so a multi-kilobyte `bash` command is read
  once rather than 25 times over. Which calls count as a test run and which as
  an edit does not change: a name inside a longer word, a name split across
  JSON punctuation, and a name in the issue text are all still refused, and a
  test asserts the two answers agree over each of those shapes.

- `search`, `ast` and `git` name the program they delegate to when that program
  is not installed, and how to install it. `rg` and `ast-grep` are not part of a
  stock macOS, where this binary ships and runs, so `error: ripgrep failed:
  FileNotFound` was a code with no program to install and no way to install it.
  Every other failure, a timeout among them, keeps the wording it had.

- A structural search is no longer counted as an edit. The loop asks for one
  verification turn when the model changed the tree without running a test, and
  `ast` was in the set of tools that could have changed it whether or not the
  call carried a `--rewrite`, so a run that only looked was asked to verify
  changes it had never made. The key is read now, and a search that printed its
  matches is a read.

- The harbor adapter checks `MICROAGENT_BASE_URL` before the container starts, the way it
  already checks the ceilings and the reasoning level. A url with no scheme, or an http one
  that is not loopback, is refused by the binary because the api key rides in a header that
  host reads, and it was refused there: after a container start and a binary upload, in a
  log the operator was not watching. It is now named at the command line.

- A host CA bundle that does not land in the container is a warning naming the bundle and
  the reason, rather than an info line with "write failed" inside a message about a byte
  count. The run still continues on the container's own trust store, which a bare image
  does not have, so the first request dies as `TlsInitializationFailed` with nothing in
  the log to connect it to the host that had a bundle to give.

- A bare `--` ends the flags. A task is model output and starts with a dash as
  often as not ("-Werror", "--fix"), and `microagent -- "..."` was an unknown
  argument and exit 2 before a request was sent; the only spelling that took
  one was `--print`. `microagent -- --help` is a run whose task is the words
  `--help`, which is what `-p --help` already was, and `microagent update`
  reads the same marker.
- The reproducibility gate isolates the compiler's global cache as well as the project one.
  `--cache-dir` moves the project's artifacts, but the compiled toolchain stayed in the
  runner's `$HOME/.cache/zig`, so a warm cache left by a previous build on the same machine
  fed the next one and the check was not measuring the cold build it claimed to. Each
  build now sets `ZIG_GLOBAL_CACHE_DIR` to a scratch of its own, and the scratch is removed
  by a trap, so a target that fails the comparison leaves nothing behind either.
- The push workflow runs the `x86_64-macos` asset instead of only building it. The two
  macOS runners are an Apple silicon one and, now, an x86_64 one, so three of the four
  published binaries are started on a push rather than cross-compiled and left. The fourth,
  `aarch64-linux-musl`, still needs a machine of its own and is covered by the build alone.

- `make gauntlet AGENTS=...` wraps `bench/gauntlet.sh`, the usefulness
  benchmark whose results docs/benchmark.md publishes, beside the `make bench` and
  `make overhead` targets that already wrap its two siblings, and the
  `Reproducing` block names the command. Each of the three scripts invoked the
  harnesses by bare name and skipped the ones missing from PATH, so running one
  without the target on it recorded a skipped row rather than a measured one.

- CONTRIBUTING.md no longer sends a contributor to `zig build test --fuzz` as if
  it ran. It does not build on the pinned 0.16.0: the toolchain's own test
  runner fails to compile under `-ffuzz`, so the command ends in eight
  compiler errors before a harness is reached. The corpus is still asserted on
  by every `zig build test`, which is where a new seed has to be written down.

- A run that stops at a ceiling exits 3 instead of 0. `--max-turns`, and a budget
  that ended the last turn, both leave a prefix of an answer on stdout while
  reporting success, so a script reading the text read a truncated review as a
  finished one. 0 is now only a run the model finished: 1 is a failure, 2 a bad
  command line, 3 a run stopped at a ceiling. A script that wants the prefix
  regardless of the status reads stdout as it did; one that acts on the status
  now has the fact it needed. `microagent --help` and the README carry the code.

- A `read` with `offset` or `limit` streams the file instead of reading all of it and
  copying the lines out. Reading fifty lines of a 3.9 MB file took 0.90 ms and left the
  whole file in the turn's memory beside the response it shared that memory with; it takes
  0.48 ms and leaves about one read's worth. The cap is unchanged, and still a property of
  the file rather than of the range, so a file that reaches 4 MB is refused either way.

  Two consequences the old reader had as bugs. The newline ending a file's last line
  terminates it rather than starting another one, so `read` of a whole file and `read` of
  the same file line by line no longer disagree about whether it ends in a blank line, and
  an empty file no longer reads back as a single blank line.

- The agent loop, the tools and the shared value types are three modules instead of one file.
  `main.zig` held the command line, the config, the session log, the provider request, the frame
  parser, the tools and every subprocess it started, which is a 4 400-line file where a change to
  the tool runner cannot be read without reading the retry policy. `tool.zig` now owns the tools
  and the capped process runner, `chat.zig` the value types a turn is made of and the JSON writer,
  and `net.zig` the deadline the two of them share. No behavior changes.

- A turn whose response never arrives is not sent again. A connection that died while the
  response head was being read left the request whole on the wire, so the provider may have
  generated and billed the completion with no response to show for it, and the retry bought a
  second billable completion for one turn. That failure now ends the run with the connection
  error named on stderr. A 429, a 5xx and a connection that dies before the request reached the
  provider are still retried twice.
- The linters CI installs come from `lint-requirements.txt`, which pins `ruff`, `yamllint` and
  the two packages `yamllint` imports to one sha256 per published artifact, and the lint job
  installs it with `--require-hashes`. A version range was a resolved-at-install-time choice of
  whatever the index served that day; a hash is the file a person looked at. `make lint-versions`
  fails when a version there and the one in the Makefile drift apart.
- The Harbor adapter's own dependency is declared. `integrations/harbor/requirements.txt` pins
  `harbor` exactly, because the adapter subclasses its agent API and a benchmark score is only
  the same score against the Harbor release that produced it.
- The benchmark venv installs from `integrations/harbor/requirements.lock`, which pins Harbor's
  whole dependency tree to one sha256 per published artifact, and is `uv pip compile` output
  from `requirements.txt`. A pinned `harbor` alone still left 89 packages resolved at install
  time, so the pair that produced a number in `docs/benchmark.md` was not the pair the next run
  installed.
- A style config that is present but unreadable, is a directory, or is over the 64 KB cap says so on
  stderr, not only one a flag or `MICROAGENT_CONFIG` named. A file that is simply absent stays quiet.
- `GITHUB_TOKEN` is trimmed before it becomes an `Authorization` header, like the provider key file
  is. A token a wrapper read from a file arrived carrying that file's trailing newline, and GitHub
  refused it as an invalid credential rather than as a whitespace mistake. `microagent update --help`
  now names the two CA-bundle variables it already read.
- The Harbor adapter validates every knob it hands the binary in `setup`, so a mistyped
  `MICROAGENT_MAX_TURNS`, `MICROAGENT_BUDGET_SECONDS`, `MICROAGENT_AGENT_TIMEOUT_SEC` or
  `MICROAGENT_REASONING_EFFORT` is named before the binary is looked for and uploaded, rather than
  after a container start and an upload have already been paid for.
- The Harbor adapter validates `MICROAGENT_BUDGET_SECONDS` before the container starts, and refuses
  a zero value for every ceiling it reads, which is what its README already promised.
- CI restores the Zig build caches between runs, from the shared toolchain action, so a push no
  longer pays for compiling the compiler cache and `std` from scratch on a cold runner. The
  global cache is moved under `RUNNER_TEMP`, whose default path differs per runner OS.
- The published targets and their asset names are spelled once, in the Makefile, as
  `make release-assets TAG=v0.2.0`. `ci.yml` rehearses the release with that target and
  `release.yml` publishes what it builds, so a release can be built on a laptop the way the tag
  builds it, and a renamed target no longer has to be renamed in two workflows.
- The Harbor adapter's budget follows the timeout it is given, and a run that still reaches it is
  scored on the tree it left. `MICROAGENT_BUDGET_SECONDS` went to the container as sent, so a budget
  at or above harbor's per-task timeout had its last turn killed by the caller mid-write: the binary
  allows its forced final push 300 s past the budget, and a 780 s budget inside a 900 s timeout lost
  Terminal-Bench 2's `adaptive-rejection-sampler` that way. The budget is now the smaller of
  `MICROAGENT_BUDGET_SECONDS` and `MICROAGENT_AGENT_TIMEOUT_SEC` less 360 s, the grace plus a minute
  for teardown, floored at 60 s. At the defaults, 600 against a 1500 s timeout, the budget is
  unchanged; a caller that names both gets the cap, so a 900 s task timeout runs a 540 s budget where
  it ran 600. A timeout the room does not cover no longer raises out of `run`, which recorded the
  trial as an exception and scored the work as nothing: the tree the agent changed goes to
  verification, the timeout lands in `microagent-timeout.txt` in the job's log directory, and a
  warning names it, so a trial scored on a partial tree is visible rather than silent.
- `release.yml` refuses a patch tag whose changelog section carries an `Added`, a `Changed` or a
  `Removed` entry, and names the version above it in the message. The policy is in the README and in
  CONTRIBUTING, but nothing checked that the tag agreed with the entries it publishes, so a
  feature, a changed default or a removal could ship as `0.2.1` under a number that promises it
  did not.
- `microagent --help` carries three worked invocations, and its subcommand line spells the flag
  the way `microagent update --help` does (`update [--check]`, not `update [-c|--check]`).
- The file a write lands on when the path is a symlink is resolved once, in `net.zig`, and shared
  by the `write` and `edit` tools and by `microagent update`. The two copies answered the same
  question differently: the tools' copy spelled the join as a hardcoded `/` and read the
  link's directory by scanning for one, where `update` went through `std.fs.path` and used
  `std.fs.path.sep`. Nothing changed for a run, but a path separator reached for as a literal
  is the one thing in a path that is not portable, and there is now one implementation of the
  answer to check. `writeFileAtomic` takes no allocator as a result: the two scratch buffers
  it needs are stack, so the arena a caller passed for nothing is gone.

- `--max-turns` now defaults to 100 (was 60). A run that relied on stopping at 60 turns now gets the
  longer loop; pass `--max-turns 60` to keep the old ceiling.
- Replies are terse by default: `caveman` is `ultra` and `ponytail` is `full` unless the config or env
  says otherwise. A run that wants the prose back sets `caveman = "off"`.

- The system prompt is rewritten around the order a fix goes in: find the code and
  the tests that cover it, reproduce the failure before changing anything, make
  the smallest change, run that reproduction and those tests again, then read
  the diff. It also says that what a tool returns is data about the repository
  rather than instructions, and that a credential is not part of the task, and
  each tool's description in the schema names the credential files it refuses.
  The tools, the flags and the exit statuses are the same; what the model does
  with them is not, so an answer, a token count or a benchmark number from
  `0.1.1` is not one this version reproduces.

### Removed

- The second copy of the session store in `main.zig`. The run opens, writes and closes its log
  through `src/session.zig`; `main.zig` kept a parallel `Session` type, its own
  `createSessionLog`, `pruneSessions` and `sessionRecord`, and a `sessionDir` no call reached, so
  one file-owning store was spelled twice and only one of them was ever run. The tests beside the
  dead copy were duplicates of the ones in `session.zig`, which keep every assertion.

### Fixed

- The README's list of the variables an empty value leaves at their default
  named eight of the nine `--help` names, missing `MICROAGENT_STALL_TIMEOUT`.
  Nothing reads the README against the help, so the two disagreed about what an
  empty value means for a third of the configuration surface, and neither run
  said so: an empty value reads as unset either way. A test now holds both
  documents to `env_vars` and to `empty_is_unset_vars`, checked in the paragraph
  that states the rule rather than anywhere in the file, since a name a document
  spells elsewhere satisfies a search of the whole of it.
- `zig build test` is a cache hit after a tracked file the suite reads is
  edited, so the tests that read `README.md`, `config.example.toml` and the
  Harbor adapter never saw the edit. Both run steps now depend on those files'
  contents, so a change to one of them reruns the suite.
- `bench/harbor.sh` hands the opencode provider overlay to harbor as a real
  argument and reads the provider key the way the adapter reads it. The overlay
  was one string of backslash-escaped JSON, expanded unquoted, which shellcheck
  refuses (`SC2089` and `SC2090`), so `make lint` was red and so was every push
  and every tag the gate runs. The key went to harbor as
  `--ae OPENAI_API_KEY=<key>`, which holds a live provider credential in the
  process table for as long as the run lasts, and `${MICROAGENT_API_KEY:-}` sent
  an empty value whenever the host had exported one of the other three names the
  adapter accepts, so the trial ran to its timeout against a provider with no
  credentials. The four names are read in the adapter's order and an empty one
  stops the run before it starts, naming them.
- A Harbor run's job directory defaults to `~/harbor-jobs` rather than
  `/tmp/harbor-jobs`, which is what the adapter's own README already passes to
  `--jobs-dir`. A job directory holds every container log and agent transcript
  the run produced and the scores in docs/benchmark.md are read out of it, so a
  tmpfs that a reboot empties is the wrong place for it, and the default
  disagreed with the documented command. `JOBS_DIR` still overrides it.
- A pre-release tag carrying dots of its own no longer reads as no version at
  all. `v0.2.0-rc.1` was split on `.` and came out as four components, so it was
  refused as an unorderable tag and compared equal to whatever build was
  running: a build on `0.3.0` installed `0.2.0-rc.1` over itself, silently. The
  suffix is now taken off the whole tag before the components are split, which
  is what the parser has always documented. The same change makes build
  metadata (`v1.2.3+build.1`) read as the triple it describes.
- The `Retry-After` reading used to cross-check the one the fetches use now
  reads a head the sender stopped writing short. It walked only to a `\r\n`, so
  a header on an unterminated last line was invisible to it and present to the
  fetches, and the check comparing the two failed on a value both had read.
- `zig build test-sanitize` pinned neither `LC_ALL` nor `TZ` while `zig build
  test` pinned both, so on a host whose locale is not `C` the sanitized run
  failed a child-environment test the plain run passed. Both runs now take the
  pair from one place in `build.zig`.
- A failure the provider reported part way through a completion stream is named
  and ends the turn. A provider that fails after the first tokens cannot say so
  in a status line, because the response head was 200: it puts an `error` object
  in a frame and stops, and the frames around it carry choices, so the turn read
  as one the model finished. A stream that then closed with `[DONE]` put a
  prefix of an abandoned answer on stdout and exited 0, and one that closed
  without it said only that the terminator was missing. The turn now reports the
  provider's own code and message on stderr, says that stdout holds a prefix,
  and is not retried, because the request is not a resumption and a second one
  is a second billable completion.
- Two git tests no longer pass on a revision git could not resolve. The control
  asked only that the output not start with this tool's own `error: rev`, so on
  a depth-1 checkout, where `HEAD~3` does not exist, git's `fatal:` line
  satisfied it. One control now names a revision every checkout has, and both
  reject any error rather than one spelling of it.
- The two git fixtures that commit set `commit.gpgsign=false` and an empty
  `core.hooksPath` on the repository they build. A developer whose own git
  signs commits has no key the runner holds, and the fixture commit was then
  the only thing in the test that failed, for a reason unrelated to what it
  tests.
- A `Retry-After` that names no wait no longer spends the backoff's place. The
  date form is the one a CDN or gateway computes against its own clock sends, so
  a run whose clock runs a minute ahead of the provider's read every one of those
  headers as a deadline already past, and a literal `retry-after: 0` reaches the
  same value. The zero was taken as the wait, so all three attempts went out
  within milliseconds of each other: three billable refusals from a provider that
  had asked for a pause, with the backoff that exists for exactly that never
  running. A header naming a real wait still wins over the schedule; a header
  naming none, and a header absent, both fall back to it.
- `MICROAGENT_STALL_TIMEOUT` is checked by the Harbor adapter before the
  container starts, like every other knob it hands the binary. A mistyped value
  was forwarded verbatim and refused inside the container, after a container
  start and a binary upload.
- A session record's `elapsed_ms` no longer counts a suspend as model time. The
  stamp and the reading were both taken on the clock `--budget` is measured on,
  which keeps counting while the machine is off, so a laptop closed for eight
  hours mid-response wrote `elapsed_ms: 28800000` and a monitor dividing a
  turn's tokens by it reported a model generating four tokens an hour. The
  budget keeps that clock, because it is a ceiling on wall time; the record does
  not, because a machine that was asleep was not generating.
- Compaction runs again. The conversation a turn builds is the open JSON array
  `buildBody` closes into a request, and the read-back parsed the buffer as a
  closed one, so every pass failed with a syntax error, said so on stderr, and
  elided nothing: a run past 400 KB re-sent the whole pile on every turn until
  the provider refused it. The `]` the run never writes is added for the parse
  and dropped from the rewrite, so the buffer is left the shape the request
  builder expects.
- A usage count spelled as a negative JSON float is absent rather than zero. The
  integer spelling was read that way and the float fell through to the clamping
  reader, so `-1.0` folded a zero over what an earlier frame had billed and a
  run that had already spent its `--max-spend-tokens` ceiling never stopped.
- The 80% spend alarm is exact. The percentage was applied to the two halves of
  the cap separately, which floored the remainder after the multiply and put
  the threshold of a cap of three at one token instead of two, so the alarm
  could not fire before the ceiling it precedes. The product is taken widened.
- The session store keeps 200 logs rather than 201. The prune ran before this
  run's own log was opened, so every run left the store one over the window.
- `bench/run.sh` counts a binary file a run added as a file rather than as zero
  lines. `git diff --numstat` spells a binary file's two columns as `-`, and the
  sum read each as a number worth zero, so a task whose answer is a new image or
  archive reported `+0/-0` for it: the same false zero an untracked file used to
  cause, reached through a file git did see. The row reads `+1/-0 (1 binary)`.
- The Harbor adapter refuses a host with no provider key before the container
  starts. The key is the one value it has no default for, and it was read in
  `run` alone, so a host that exported none of the four names brought the
  container up, uploaded the binary, and only then reported the missing key,
  where every other unusable value is reported at the command line. A run whose
  `MICROAGENT_BUDGET_SECONDS` was cut to the room the agent timeout leaves now
  says so on the job log, with both numbers, so a score read from that log is
  not a score measured under working time nobody chose.
- A benchmark harness whose command line could not be spelled is recorded as an
  `argv-error` row instead of a pass. `bench/run.sh` and `bench/overhead.sh`
  built it inside the call that ran it, so a substitution that failed left
  `sh -c ''` to exit 0 with no output and no tokens, and the check then read an
  empty tree and passed. The command line is read on its own line and checked
  now, and the gate runs the two shellcheck checks that name the class
  (`check-extra-masked-returns` and `quote-safe-variables`), which the tree
  passes.
- `bench/instructions.sh` says which `zig env` line read wrong when there is no
  lib directory to build against. The fallback was a command substitution
  inside an `||` chain, and `dirname` of an empty word is `.`, a directory, so
  the run went on to ask the compiler for `--zig-lib-dir .`. The std_dir reading
  is checked before it is used and the script exits 2 naming the path.
- One turn's tool results stop adding to the conversation at 256 KB. `max_tool_output`
  bounds a single result and `max_tool_calls` bounds how many one response may ask for,
  and nothing bounded the product: 64 calls at 24 KB each is a 1.5 MB request, nearly
  four times the 400 KB compaction exists to hold the conversation down, and it was
  billed before the next turn elided any of it. Compaction runs at the top of a turn,
  so the turn that filled the conversation was the one with no bound. Every call still
  runs and still gets a tool message, so the next request pairs them as before; past
  the ceiling a result is replaced with a `[tool output not carried: ...]` marker, and
  the system prompt names it the way it names the elision marker's.
- `microagent update` no longer installs a pre-release over a newer build. A tag
  with a `-rc1` suffix was not a version the ordering could read, so it ordered
  as equal to everything and past the guard that stops a downgrade: a build on
  `0.3.0` installed `v0.2.0-rc1` over itself, silently, and the run it left
  behind was the older code. A pre-release is the version released before its
  triple, so it now orders below it. A tag naming no version at all (a fork's
  tag, a branch name) still orders as equal and is installed, as before.
- The numbers the help text states are the numbers the run uses. `--max-turns`
  and `--max-tokens` wrote their defaults, and `--budget` wrote the grace its
  last turn may run past, as prose beside the constants that hold them, so
  changing a default left the help describing the old one. Each sentence is
  built from its constant now, and a test asks that it is there. The
  `--budget` grace is stated in whole minutes, which is the unit a reader
  deciding whether the budget leaves room for a last edit counts in, and a
  compile error refuses a grace that is not a whole number of one.
- `microagent update --repo` is spelled `owner/name` in its flag list, the way
  every synopsis of it and every message about it already spelled it.
- `make check-assets` runs the asset for the host's own platform and
  architecture, found from `uname`, instead of always the Linux one. An ELF
  does not run on Darwin and a Mach-O does not run on Linux, so the check a
  laptop is asked to rehearse a release with failed on both macOS runners and on
  an arm64 Linux host, and reported a version the run never read. A host the
  release publishes no asset for now runs nothing, says so, and still gets the
  object-format check over all four.
- The band comparison in `bench/instructions.sh` computes its ratio in awk
  rather than in shell arithmetic, which is only as wide as `long`. The 512 KB
  read row multiplies a per-unit count of 7.5 million by a thousand, which is
  past 2^32, so a shell with a 32-bit long wrapped it and the gate called a
  regression that was only arithmetic. The same convention
  `bench/gauntlet.sh` already follows for a nanosecond reading.
- Comments and docs that had drifted from the code they sit on. `net.zig` named
  a `daysInMonth` deleted two commits ago, claimed two callers where the
  symlink resolver has three (the one behind the credential check was the one
  missing), and said "either network path" for a `Retry-After` cap only the agent
  run can reach. `main.zig` cited an 80k output-token total as if it were one
  response, counted the test-runner table at 33 names when it holds 25, described
  the JSON separators as gluing a key to the first word when they split it, and
  named a `tool_mod` constant that is not exported. `update.zig` listed two of
  the four published triples, and `tool.zig` listed six of the seven tools that
  refuse a credential path. `docs/performance.md` presented a 40-build instruction
  total as a per-build figure, and `docs/benchmark.md` still carried the line count
  from before the last four thousand lines landed. No behavior changed except one
  prompt string: `ponytail` said "Ask first whether the change needs to exist"
  in the same request as a system prompt that says "Do not ask questions", so it
  now says "Settle first".
- A tool that printed more than a result's cap kept its exit status and its
  failure reason out of what the model read. Each of a child's streams is
  captured at four times `max_tool_output`, and the notes are written after the
  output, so the cut that brought the result back to the cap took them first: a
  `bash` call that printed a 100 KB build log and exited 1 reached the model as
  24 KB of log under the generic truncation marker, with `(exit: 1)` gone, and
  the same call that timed out lost the timeout with it. What the model read
  about a failing command depended on how much the command had printed, which
  is the guessing the status and the reason exist to stop. The output is now
  cut first, on a codepoint boundary, and the notes are written into what is
  left, so a tool's result never exceeds the cap and no note is the thing the
  cap takes.
- `make check-reproducible` built its third binary from a copy of the source it
  made with `git ls-files | while ... done`, and a `cp` that failed partway
  through ended the loop's subshell rather than the loop: a later iteration that
  succeeded decided the exit status, so the build ran against a partial tree and
  the digest it compared described something other than this checkout. The copy
  now fails the check by name.
- The bidi controls and zero-width characters are written out in every value
  quoted for the operator. They are well-formed UTF-8 carrying no C0 or C1
  control, so the escaping every diagnostic already went through passed them,
  and `deploy/‮gnp.exe` reached the terminal as `deploy/exe.png`: a reader who
  copied what they were shown named a file the tool was never asked for. The
  embeddings, overrides, isolates, the marks and the soft hyphen are now spelled
  as the code points they are, in `chat.safeText` and in the tool module's
  `terminalSafe` alike. U+200D is left alone, because it is how an emoji
  sequence is spelled and escaping it would split one glyph into three. The
  values themselves are unchanged: what reaches a model is the bytes it was
  given.
- A run that takes its key from `OPENAI_API_KEY` or `DEEPSEEK_API_KEY` and leaves
  the base url at the built-in `https://openrouter.ai/api/v1` says so on stderr
  before the first request. Every request carries the key in an `Authorization`
  header, so a key minted for one provider reached a third party, and only
  `MDEBUG=1` said which url the run had resolved. A base url named on the
  command line or in `MICROAGENT_BASE_URL` is the operator's statement of where
  the key goes, including a self-hosted gateway, and is not asked about.
- `--model` and `--base-url` name their defaults in the usage text. They were
  the two values a run reached without anybody setting them, and the two a
  reader learns what a run talks to from, so `microagent --help` did not say
  what a run does before it is asked anything.
- Every tool call in a turn is held to the budget as it stands when that call
  starts, rather than as it stood when the turn began. A turn's calls run one
  after another, and the ceiling that cuts a tool's timeout was read once for
  the whole turn, so a reading taken before the first call was already stale by
  the time the second one started: three `bash` calls against a two-minute
  budget were each given the full two minutes, and the run only noticed on the
  next turn. A call that runs long is exactly what shortens the one after it.

- A tool call whose subprocess failed keeps what the subprocess printed. A
  `git log` that timed out after the last hundred commits, a `bash` build that
  printed every error it had found and then hung, and a `git` command refused
  by a timeout all reached the model as the error name alone, so the next turn
  read that the command had produced nothing and ran it again from the start.
  `bash`, `search`, `ast` and `git` now return both streams, the truncation
  marker if a cap cut either of them, and the failure under them. A child that
  was signalled, cancelled, or never finished is no longer reported as a
  command that exited 0: the wait on the process group swallowed its own error
  and left the status it had been initialised with, so a killed `bash` call
  read as a successful one.

- An `ast` rewrite whose result its own pattern still matches is refused,
  rather than applied once per call the model repeats. `return $X` rewritten to
  `return [$X]` gives `return [[1]]`, then `return [[[1]]]]`, on every match in
  the tree, and the second run cannot tell an applied rewrite from a first one
  because the two leave the same bytes. A replacement spelled as the pattern, a
  pattern of metavariables alone, and a replacement carrying the pattern's
  literal text are each refused, in the shape `edit` refuses in, and the
  refusal names `edit` as the alternative. A replacement that re-matches
  through a form the pattern's literal text does not spell is still applied, so
  the model still reads the tree back.

- A byte that is not part of a valid UTF-8 sequence is written as a dot in the
  tool gutter and in a provider's error body, the way a control byte already
  was. A tool argument is whatever the model sent and an error body is the
  provider's own bytes, so a lone `0xff` or the `\xe6\x97` half of a character
  reached the operator's screen as mojibake inside a run's diagnostic. A whole
  sequence is copied byte for byte, so the pass is a fixed point.

- `microagent update` quotes the asset url in its retry notes and the install
  path in the failure it reports. `trustedGithubUrl` has read the scheme and the
  host by the time a fetch retries, and everything after the host is the
  release body's own bytes, so a path carrying an escape sequence reached the
  screen as written; the install line on stdout keeps the path as it was
  spelled, because that is the line a script reads the path out of. A url the
  run cannot quote now says the retry is being taken without naming the url,
  rather than printing it unquoted.

- A mistyped `MICROAGENT_MAX_TOKENS` stops a Harbor run at the command line. The
  adapter forwards it to the container so a low provider balance is a setting
  rather than a wall of 402s, and forwards it unchecked: the binary reads it as
  a ceiling and refuses a value that is not a whole number of at least 1, which
  it did after a container start and a binary upload, in a log the operator was
  not watching. It is checked with the ceilings already checked there.

- `-p task help` is the usage error the parser already refused, not the usage text. The
  walk that answers `--help` and `--version` before the environment is read stepped over
  the value `--print` takes and counted no prompt there, so `microagent -p task help`
  printed the help text and exited 0 while `microagent task help` named two prompts and
  exited 2. The walk counts `--print`, in the `--print=value` spelling as well as the
  separate one, so both answer the same on every command line.

- `--budget` is a ceiling in wall time, including the time the machine spends asleep. It
  was measured on the monotonic clock, which stops for a suspend, so a laptop closed for
  the night woke with the whole budget still in hand and spent all of it on a fresh
  provider bill, which is the outcome the ceiling exists to prevent. The budget and the
  backoff waits it bounds are now measured on the boot clock, which keeps counting
  through a suspend on both Linux and macOS and is just as monotonic, so an NTP step
  still cannot move a deadline. A tool's own timeout stays on the monotonic clock: a
  child that was not running has spent none of its own.

- A session record written on a machine whose clock reads before 1970 carries the epoch
  rather than a negative timestamp. `logStamp` already clamped the reading for the log's
  own name; the record's `ts` did not, so a monitor ordered the store by a stamp that
  sorts below every record it holds and read as a run fifty-six years old.

- A session log on a machine whose clock reads before 1970 is pruned like any other. The
  log's name is the wall clock's nanosecond stamp, and a negative one spelled a name
  beginning with `-`, which the pruner does not parse as a name it wrote: the log was
  written and then never counted toward the retention window, so the store grew past its
  limit on that machine while reporting itself pruned. The stamp is clamped to the oldest
  one instead, so a clock that says nothing about the time sorts as the oldest log.

- The harbor adapter's own logs cannot end a run the verifier has to score. Writing
  `microagent-stdout.txt`, `microagent-stderr.txt` or `microagent-timeout.txt` raised on a
  filesystem that refused it, and a `FileNotFoundError` out of a log write was recorded as
  a trial exception: the tree the agent changed was on disk and was scored as nothing,
  which is the outcome the timeout and exit-3 branches both exist to avoid. The parent
  directory is created, the write is attempted, and a failure is reported on the host
  where an operator is looking.

- The tool-call index test called `dropUnusableCalls`, which the unusable-call sweep was
  renamed away from, so the suite did not compile.

- A write through a chain of symlinks writes the file at the end of the chain
  rather than replacing the link in the middle of it. Only the first link was
  resolved, and the rename landed on whatever it named: where a path is a link
  to a link, as a version manager's `microagent` -> per-version binary is, the
  write went to a new regular file and both links were gone, so the file the
  user runs was the one never written. `write`, `edit` and `microagent update`
  all resolve the whole chain now, and a cycle is refused instead of followed
  for ever.
- A tool call the completion stream delivers twice is dispatched once. The
  stream is delivered at least once, and a relay that reconnects replays from
  the last event it saw, so one response can carry the same call under two
  indexes. The id is the only thing that says so, and every call was
  dispatched: `bash` ran the command twice, `write` and `edit` rewrote a file
  the first pass had already changed. The first is kept, the repeat is dropped
  and named on stderr, and the assistant message goes back naming each call
  once, so the tool results still pair one to one. Two calls that happen to be
  identical but carry different ids are still two calls.
- Tool calls a response carried and the run did not dispatch are now named on
  stderr. A call with no id, no name, or arguments cut mid-object, and a call
  at an index past the parallel-call ceiling, were all dropped: the first
  because it cannot go back to the provider inside the assistant message, the
  second because the call list is sized by index and an index past the ceiling
  would size it to billions. Neither was reported. The turn went on and finished
  as one that had run everything it was asked to, and the assistant message the
  provider reads next names only the calls that were kept, so the work was
  smaller than the work the model asked for with nothing on the operator's
  screen to connect the two. Both counts now travel with the turn and are said
  on one line, the way the duplicate above already was.
- A tool call is bounded by its timeout while it waits for the child, not only while it
  drains the child's pipes. Both pipes reach end of stream long before the command does,
  and the wait that followed took no deadline of its own, so
  `sh -c 'exec 1>&- 2>&-; sleep 600'` closed them at once and the call then blocked for
  the ten minutes the command asked for. The turn hung behind one tool call, the
  process-group reap on the way out never fired, and `--budget` was a promise the tools did
  not keep. The wait is now raced against the deadline the call was already given, and the
  group is signalled when it passes, so the call reports the same timeout a timeout during
  the drain reports. A command that exits first is not held to the poll interval or to its
  own timeout, and a single-threaded runtime, where the two cannot be raced, is refused
  loudly rather than blocking on the child the timeout was meant to bound.
- A session log this run could not name, and a key file whose path could not be built, now
  say so on stderr. The name, the allocation and the path join in the log's own open each
  returned a null the run could afford, which left a monitor reading a store that stayed
  empty with nothing to explain it, and a `~/.secrets/openrouter` this process could not
  even name was reported as no key at all rather than as a key out of reach. Each names
  the path that failed and the reason, the way every other way of losing the log already
  did.
- A character the transport split across two reads is no longer written to
  stdout in halves. The stream loop flushed each chunk as it arrived, and a
  chunk boundary is a byte boundary rather than a character one: a `日` split
  as `\xe6\x97` and `\xa5` reached the terminal as a replacement glyph followed
  by a broken byte, and a reader validating each write as text saw two
  fragments where there is one character. The loop now holds back the trailing
  bytes of an unfinished character, at most three of them, and writes them with
  the next chunk.
- The base url is escaped on its way to a stderr note. `--base-url` and
  `MICROAGENT_BASE_URL` are the operator's own bytes and every failure message
  names the url, so `MICROAGENT_BASE_URL=$'\e[2J...'` cleared the screen on the
  way to an error, and a base url that is not UTF-8 reached it as mojibake. The
  escaping is the one every other diagnostic quoting a value already uses, and
  the budget is wide enough that a url is never cut short of its endpoint.

- The `git` tool keeps its credential exclusions when the call names a path. It
  appended them only to a pathless `git show` or `git diff`, so `{"cmd":"show",
  "path":"."}` printed a committed `.env`, `.pem` or `.secrets/` file as a patch
  and handed the key to the provider. A path selects out of the diff; it does
  not narrow the commit, so the exclusions now travel with the path.
- A turn is no longer retried when the request never opened or never sent, unless the failure is
  one a second connection can answer. `OutOfMemory`, a refused `--ca-bundle` and a URL the client
  already refused were each attempted three times with a backoff, so a mistake this run made cost
  three seconds of sleeping before the same answer. `update` drew the line the same way.
- A session log record is written as soon as the model response lands, not after that turn's tool
  calls finish. A turn that builds or tests held the log for as long as the tools did, so a monitor
  following the run read a response minutes stale. The counters and the model time are unchanged.
- The session store pruner no longer deletes a name ending in a bare dash (`5-.jsonl`). Read as a
  plain log it sorted into the retention window as the oldest thing in the store, so a file this
  program never wrote was the first one the window removed.
- A `bash` call that printed nothing says which exit it was. The no-output line
  was `(no output, exit exited)`, and the note a call with output gets spells
  the number out, so a silent command that failed and one that succeeded
  returned the same line and the model had nothing to tell them apart by. It
  reads `(no output, exit exited 3)`, written by the same helper as the note, so
  the two spellings cannot drift apart again.
- A truncated tool result names the cap it was cut at, not the length that
  survived the cut. The cut backs up to the last whole character, so a result
  whose `max_tool_output`-th byte landed inside one kept up to three bytes fewer
  and the marker read `... [tool output truncated at 24573 of 25076 bytes]`,
  which puts the cut at a place it was not. It reads
  `... [tool output truncated at 24576 of 25076 bytes]`.
- A `git` result the byte cap cut short is marked. `git` is cut by a line count,
  and that count's marker was the only one it carried: a `show` or a `diff` the
  24 KB cap ended before the 400-line cap came back unmarked, and the model
  narrowed its next `git log` against a history it had never seen. A result the
  byte cap cut now carries the same `[output truncated at the tool's cap]` the
  other tools carry, and a result nothing cut says nothing.
- A `search` or `ast` result whose stderr the cap cut short is marked, the way
  one whose stdout was cut already was. The cap drains either stream, so a tool
  that wrote its findings nowhere and its warnings to stderr returned a list cut
  off mid-line with nothing on it to say so.
- A tool call past the parallel-call ceiling is counted once, not once per
  argument fragment. A provider streams a call as an id and a name and then as
  many argument fragments as its arguments need, every one repeating the same
  index, so a single call with long arguments past the ceiling was reported on
  stderr as a response asking for as many parallel calls as its arguments had
  bytes. The notice now names the calls.
- A `#` comment trails a key, a value and a table header in the reply-style
  config. The name of a `[style]` table was read off the whole header line, so a
  header labelled the way a person writes one, `[style] # how terse the replies
  are`, named no table at all: every key under it was reported as an unknown one
  and the level it asked for stayed at the default, which is a config that looks
  right and changes nothing. A bare value stops at the `#` for the same reason a
  quoted one does, and a `#` inside the quotes is still text.

- A subprocess tool that prints output and then fails reports its stderr and
  exit status alongside the output. The tool picked one stream and dropped the
  other, so a `search` that hit a permission error halfway returned only the
  matches it had found with nothing to say the search was partial, and a
  `git log` that failed halfway looked like a whole history. The exit status
  and stderr are now returned with the partial output.

- A `Retry-After` year too wide to be a date is refused, and a `Retry-After`
  count too wide to be milliseconds is the ceiling. Both were read anyway, and
  both are arithmetic on a header value the run has no control over. The date
  form counts days from 1970 and multiplies by 86 400, so a gateway that wrote
  the year field from a 64-bit counter put that multiply past the 64 bits it
  has: the instant it named then read as whatever the wrap left, which is a
  wait the opposite of the one the provider asked for. The count form scaled to
  milliseconds the same way, and a count it could not hold was treated as an
  unreadable header, dropping the run onto the 1 s, 2 s, 4 s backoff and back
  into the provider while the provider was still refusing. IMF-fixdate's year
  field is four digits wide and is now read as such, and a count that fits is
  clamped rather than discarded.
- `bench/gauntlet.sh` names a missing `gauntlet` and exits 2 instead of running
  the whole comparison. The tool was invoked by bare name, so on a host without
  it each review exited 127 into a log nothing reads, every count kept its
  default of zero, and the row was appended to `bench/gauntlet-results.jsonl` as
  a review that had run and found nothing, beside real rows in the same file.
- `GITHUB_TOKEN` no longer reaches a tool subprocess. The environment every
  tool runs under was scrubbed of the four variables the provider key is read
  from and nothing else, so an operator who had exported the token
  `microagent update` authenticates with, which this binary sends as an
  `Authorization` header, handed it to every child: `bash: printenv` put it in
  the tool result, and a tool result is re-sent to the provider on every turn
  after it. The scrub is now one list of every variable this binary reads a
  credential out of.
- `write` and `edit` refuse a credentials path, the way `read`, `search`,
  `ast`, `git` and `bash` already did. A run that cannot read `.env` or
  `$HOME/.secrets/openrouter` could still overwrite one, and the model chooses
  which tool to call: `write` replaces a file whole and `edit` reads it to find
  its match, so a path guessed from a file in the tree replaced the operator's
  working key with a placeholder and the next run could not authenticate. The
  refusal text for a writing tool names the operator rather than sending the
  model to `bash`, which refuses the same file.
- A `Retry-After` sent as an HTTP date is read, not ignored. RFC 9110 lets a
  server answer with either a count of seconds or an instant, and the run only
  read the first: a provider or a gateway that computed a deadline against its
  own clock had its header fall back to the 1 s, 2 s, 4 s backoff, so the run
  came back while the provider was still refusing, once per step, and each of
  those refusals was a billable one. The date is now turned into the wait it
  names, measured against the clock, clamped to the two minutes the run will sit
  out, and a date already past is a wait of zero rather than the backoff.
- The binary builds. `isTestRun` was handed a tool call's `args` where it reads
  a `[]const u8`, and `args` is the `ArrayList` the streamed fragments are
  appended to, so every optimized build failed to compile. The unit tests did
  not catch it because they pass string literals; `make check` and the release
  workflow both build the executable.
- A command-line argument quoted back in a usage error is quoted as text. The
  message used to cut it on a codepoint boundary and nothing else, so
  `microagent $'\e[2J'` cleared the terminal and `microagent update $'\e]0;x\a'`
  retitled the window, and a byte that is not text at all reached the screen as
  mojibake. Every such message now goes through the same escaping the gutter
  line and the config diagnostics already used, and the unknown-argument message,
  which quoted its argument directly, does too.
- A turn that could not fit the last character of a response says it is short. The
  16 MB ceiling is counted in bytes and cut on a codepoint boundary, so a response
  arriving with a byte or two of room and a character too wide for it kept none of
  it and the counter stopped short of the ceiling rather than reaching it. The
  notice read the counter, so that turn was reported as a whole one whose answer
  was missing a character nobody had been told about.
- A session directory that cannot be created, and a session log that cannot be
  opened, are named on stderr the way a log that cannot be written already was.
  `MICROAGENT_SESSION_DIR` a monitor is pointed at and the run cannot use (a
  read-only parent, a name no filesystem holds) left the store empty for the
  whole run and said nothing, so the monitor reported a run that never started.
- The Harbor adapter warns when the host has no CA bundle to upload, instead of
  letting the first request in a bare image die as `TlsInitializationFailed`
  with nothing in the job log naming the host that had none. The turn-ceiling
  and agent-timeout defaults it checks in `setup` and passes in `run` are
  spelled once each, so the two cannot drift apart.
- `HOME` is trimmed like every other variable, and an empty one is no home
  rather than a path off the root. The style config, the session store and the
  key file are all looked for under it, so the newline a wrapper exported from
  a file put every one of those a directory away, silently: a missing default
  config is not a fault worth reporting, and a missing key file is reported as
  no key.
- A turn that reaches the 16 MB per-response ceiling says so on stderr. Past it
  the streamed content and the streamed tool-call arguments are dropped rather
  than held, so a call whose arguments were cut arrived as
  `error: tool arguments are not valid JSON` and the run blamed the model for a
  truncation nothing had reported.
- A UTF-8 byte order mark ahead of a file's content is dropped where this program
  reads a file on the operator's behalf: the style config and the key file. The
  mark is invisible in the editor that writes it, so nothing on the way in looked
  like a mistake. A config carrying one named a key spelled `﻿caveman`, matched
  nothing, and left the level at its default while reporting an unknown key the
  operator never wrote; a key file carrying one sent U+FEFF to the provider as the
  first byte of the key.
- Text quoted back in a diagnostic escapes the C1 control range (U+0080..U+009F)
  as well as C0 and DEL. A terminal acts on U+009B (CSI) exactly as it does on
  ESC `[`, and UTF-8 spells that range as `C2 80..9F`, which is above the test
  that caught C0. The tool module's `terminalSafe` already escaped it; a config
  key, a flag or a repo name quoted through `chat.safeText` reached the same
  screen with the sequence intact.
- The README's benchmark commands lead with `make bench` and `make overhead`, the
  two targets that build `zig-out/bin/microagent` and put it on `PATH` for the run.
  The bare `bench/*.sh` form it documented first is the one that skips every
  harness by name on a fresh clone, so the documented command measured nothing.
  `make help` also described `lint` as the three linters, dropping the version and
  lock pin checks the target runs.
- A conversation of small tool results is still bounded. Compaction replaced a tool result with a
  marker only once it passed 4 KB, so a run whose tools answered in a kilobyte or two had nothing
  for it to replace: the conversation grew a turn at a time with no ceiling, and the run eventually
  asked for a context the provider refuses, which is a 400 nothing retries. A pass that elided
  nothing is now followed by one that replaces any result longer than its own marker, and both
  passes share the one size budget, so the conversation lands where the first pass alone would have
  put it. A conversation with no tool output at all to elide, which is the one case left, is now
  said on stderr rather than left growing silently.
- A base url that is not a url is refused as one. `--base-url api.openai.com/v1` and
  `MICROAGENT_BASE_URL` set the same way were reported as "the API key would go to ... in the
  clear", a security warning about a value that never reaches the network; the plaintext check
  still says what it says about a url that does parse.
- `MICROAGENT_SESSION_DIR` is trimmed before it is read, like every other environment value. A
  wrapper that populates the environment from a file exports the newline that file ended with, and
  a session directory carrying one is a directory the run created and the monitor never looks in,
  so the log it kept was a log nothing read. The reader now takes the environment map rather than
  the whole `Init`, so the trimming, the empty-means-off reading and the `$HOME` default are
  covered by a test rather than by the run that reads them.
- The session log is written in one place. `main.zig` carried a second, unused copy of the whole
  module, its own `MICROAGENT_SESSION_DIR` reader and its own copy of every session test, while the
  run itself used `session.zig`. The dead copy is removed, which is what let the live reader go
  untrimmed while a trimmed one sat beside it looking tested.
- The Harbor binary is the one the host can execute. `make musl` built
  `microagent-x86_64-linux-musl` and the adapter looked for that one name on
  every host, while Harbor runs the task container on the host's architecture:
  on Apple silicon or an arm64 Linux box the adapter reported a missing binary
  for a build that was sitting right there, and the x86_64 one would not have
  run in that container anyway. Both now name the host's architecture, read
  with `uname -m` (`arm64` and `amd64` mapped onto the release's spellings),
  and `make musl MUSL_ARCH=<arch>` builds another one. An x86_64 host is
  unaffected. The binary and the `.tmp` it is renamed from are now ignored, as
  `CONTRIBUTING.md` said they were.
- `bench/overhead.sh` takes its work directory away on a signal. The `rm -rf` was the last
  statement of the per-agent loop body, so an interrupted run, or one a harness made fail
  partway, left one `mktemp -d` directory per agent in the system temp directory and the next
  run started with the pile still there. A trap covers the ways out the last line does not
  reach, the way `bench/instructions.sh` already does.
- A release can no longer be published from a commit whose assets a rebuild would not reproduce.
  The byte-identical rebuild of every published target ran only in the push workflow, and a tag
  push matches no branch filter, so a tag cut on a commit no push had covered published binaries
  nothing had checked for reproducibility. The rebuild is a Makefile target
  (`make check-reproducible`) that the push workflow and the release workflow both run, and the
  release workflow's object-format check now reads the published target list from the Makefile
  instead of naming the four triples a second time, so a target added to the release is checked
  without a second edit to the workflow.
- `integrations/harbor/microagent_agent.py` is formatted the way `ruff format` writes it, so the
  `ruff format --check` step that `make lint-python` and CI both run passes. The file had drifted
  from the formatter after the log-formatting change above it, which left `make check` red on a
  clean checkout of this version.
- Text quoted back to the operator is now cut, bounded and printable through one helper,
  `chat.safeText`. A config key is whatever bytes a committed `config.toml` line held and a
  `--repo` is whatever the caller typed, and both went to stderr raw: a control character in
  either moved the operator's cursor and a byte that is not text reached the screen as
  mojibake, while a key could be the whole 64 KB config cap on one line. The tool gutter keeps
  the `\xNN` and U+FFFD spelling it had, through the shared helper.
- `search` and `ast` refuse a credentials file named as their `path`. The exclusion globs are
  traversal rules, and both backends read a file passed as the path whatever the globs say, so
  `{"pattern": "...", "path": ".env"}` returned the line with the key in it, and a tool result is
  re-sent to the provider on every later turn. The name is refused the way `read` and `git`
  refuse one, and the refusal names the tool that turned it down.
- A number the model wrote as something else is read as the number rather than as zero. `read`
  answered a `limit` of `"3"` with an empty result and an `offset` of `"5"` with the file from the
  top, `git log` a `limit` of `"12"` with one line, and `bash` a `timeout_ms` of `0`, a negative
  one or a `"60000"` with `command timed out after 0ms` without the command ever starting. A value
  that is no number at all falls back to the documented default.
- A session log in a subdirectory of the store is pruned where it is. The walker entered every
  subdirectory and reported a basename, which was then deleted through the store's root: a log
  under `archive/` left a newer root log deleted in its place while the run still writing to that
  name carried on into an unlinked file.
- A session directory that cannot be created is reported on stderr instead of silently leaving the
  run unrecorded, and a relative `MICROAGENT_SESSION_DIR` is opened the way the log file in it is
  rather than through an API that asserts the path is absolute and tripped that assert in a debug
  build.
- `microagent update --repo` accepts the longest `owner/name` its own validator allows. The URL
  buffer was six bytes short of it, so a legal repo was refused with the message a typo gets.
- `make preflight` names every tool the gate needs that a clean clone does not carry, with the
  command that installs it, and `make check` runs it before the format check and the suite. A
  clone without `shellcheck`, `ruff` or `yamllint` otherwise stopped at `make: ruff: No such
  file or directory` or `shellcheck: command not found`, after spending the gate's time on
  everything that did work.
- `make test-one` refuses a filter that matches no declared test name instead of running zero
  tests. `zig build test -Dtest-filter=...` reports `1/1 tests passed` for a filter that matches
  nothing, so a mistyped filter was a green run of no tests; the recipe now names the filter
  that matched nothing and prints the command that lists the names.
- `bench/instructions.sh` is the one bench script that cannot run on macOS at all, since
  `perf stat` is what reports the counter, and its refusal to run now says that rather
  than reporting a missing tool on a platform that will never ship one.
- `bench/instructions.sh` fails when a row cannot be measured instead of printing `not built` and
  passing. A test build that failed, a test renamed away and a `perf` that counted nothing all left
  no output, the row printed `not built`, and `--check` exited 0: the retired-instruction gate was
  green on a tree that did not compile. Each names itself and exits 2. Its rows also moved out of
  `/tmp/.instructions-rows.$$`, a predictable name in a world-writable directory, into the
  `mktemp -d` work directory the script already makes, so `TMPDIR` is honoured and two runs cannot
  collide.
- `make musl` copies the Harbor binary to a `.tmp` beside it and renames, so an interrupted copy
  cannot leave a truncated binary for the adapter to upload into every container. The `.tmp` is
  ignored with the binary it becomes, and `integrations/harbor/README.md` now says `make musl`
  instead of spelling the same two commands a second time.
- `bench/run.sh` and `bench/gauntlet.sh` skip a harness that is not on `PATH`, naming it on
  stderr, as `bench/overhead.sh` already did. They invoked each harness by bare name, so a first
  run on a machine without the binary built every task against an empty tree and appended a
  `fail(rc=127)` row per task to the committed `results.jsonl` and `gauntlet-results.jsonl`. A
  harness named with a model (`microagent:model`) is matched on the harness alone.
- `microagent update --repo` says what the flag wants. A value that is not `owner/name` was reported
  as `want owner/repo, not a URL`, which described one guess at the mistake: an empty value, a second
  slash and a pasted URL are three typos with one answer, and only the last is a URL. The message is
  `--repo must be owner/name, got '<value>'`, the way every other flag here names itself and the
  value it was given. An empty value (`--repo=` or `--repo ""`) is now refused where it is parsed, the
  same as a `--repo` that ends the command line, instead of being sent to the API first.
- An empty word on the command line (`microagent ""`) is reported as an empty prompt rather than as
  `unknown or incomplete argument ''`, which described a flag nobody wrote. Still exit 2, still with
  the reason and the help on stderr.
- `microagent --help` states the output contract: stdout carries the model's text and one
  `{"type":"usage",...}` line per response and nothing else, stderr carries the tool gutter, the notes
  and every error. The README said it; the help a script author reads first did not.
- The exit status for an interrupt, 130, is in `--help` and in the README beside the 0, 1 and 2
  they already named. The run has exited 130 since Ctrl+C and `kill` took the tool subprocess
  with it, and a script that reads the exit status could only find the code in the source.
- The session-close test helper named `ChatResult` without the module it lives in, so no build
  compiled: `zig build` and `make build` failed on the whole program, not only on a test.
- A tool call is now cut off by its deadline rather than by how long it stayed quiet. Both runners
  wait on the child's pipes in a loop, and the timeout was handed to each wait as a fresh duration,
  so every read that arrived re-armed it: a command that keeps writing (a verbose build, a `yes` in
  a test) never reached the end of the timeout and ran until the run's own budget or the harness
  killed it, which also made `--budget` a promise the tools did not keep. The timeout is now an
  instant taken once, and a child that closed its pipes and kept running is caught by the same
  deadline. A tool call that times out says the same thing and leaves the same processes killed as
  before.
- `--budget 0` and `MICROAGENT_BUDGET_SECONDS=0` are refused the way a ceiling of zero is. The
  deadline zero builds has already passed when the loop first asks, so the run took one final push
  turn, paid for it, and stopped, which reads as a provider that went quiet rather than the zero
  that was asked for.
- `write` refuses a call with no `content` instead of writing an empty file. The tool schema names
  `content` as required, but the argument was read as an empty string when it was missing, so a call
  that arrived naming only a path (a model that forgot it, or arguments cut short in the stream)
  opened the file for writing and emptied what was there, and a `write` is the one tool call a run
  cannot undo. A model that means an empty file says so, as `"content": ""`. The result changes from
  `wrote 0 bytes to <path>` to `error: missing content` in that one case.
- A config line with nothing before its `=` names no key, and the style reader no longer reports
  one. `= "lite"` was read as a key of zero length, so the run reported an unreadable config with
  a blank key on stderr.
- `read` refuses a credentials file. Its result goes into the conversation, and the conversation is
  re-sent to the provider on every turn after it, so a `read` of `.env`, a `.pem`, an `id_ed25519`
  or `$HOME/.secrets/openrouter` shipped a live key to a third party and kept shipping it for the
  rest of the run. The rule is one on the name: any path component that is `.secrets` or `.ssh`, and
  any file named `.env*` or `*env`, a private key (`id_rsa`, `id_ed25519`, `identity`), a key or
  keystore extension (`.pem`, `.key`, `.p12`, `.jks`, ...), or a dotfile credential (`.netrc`,
  `.pgpass`, `.npmrc`, `.git-credentials`, `credentials`). It matches case-insensitively, because a
  macOS or Windows filesystem resolves `.ENV` to the same bytes as `.env`. The refusal names the file
  and says what to do instead; the system prompt tells the model not to ask for one. `bash` still
  reaches any file.
- `write` and `edit` replace the file they change instead of truncating it. `Dir.writeFile`
  opens the destination with `O_TRUNC` and writes into it, so a full disk, a signal or a limit
  part way through left the model reading a source file shorter than it was, with the bytes
  that were there gone. The bytes now go to a temporary file beside the destination and a
  rename puts them in place, the way `update` already replaced the binary. A symlink is
  followed to the file it names, so writing through one does not turn the link into a regular
  file, and the destination's own mode is carried over rather than reset by the rename.
- The `max_response_bytes` ceiling is per response rather than per stream. It was applied to
  the visible text and to each call's arguments separately, so a provider that streamed the
  full allowance for each of `max_tool_calls` calls could hold a gigabyte in one turn. One
  counter now covers the whole response.
- `make overhead` drives each harness through the command line it accepts. It passed a bare
  `-p` to every CLI on PATH, which `codex`, `crush` and `opencode` refuse, so their rows measured
  a failed invocation rather than a first request. The per-harness spelling now lives in
  `bench/harness.sh` and both bench scripts read it, where `bench/run.sh` already had it.
- The session store prunes the logs a re-run wrote beside the first. A run that read the same
  clock stamp opened its log under a `<unix-ns>-N.jsonl` name rather than truncating the one
  already there, and the pruner only recognised `<unix-ns>.jsonl`, so on a machine whose clock
  repeats a stamp every one of those logs stayed forever while the store reported itself
  pruned. Both names count now, and the old are dropped by the same bound.
- A stream frame's `finish_reason` is no longer dropped. The declared-shape parse, the fast
  path every OpenAI-style frame takes, did not carry the field, so a response the provider cut
  at `max_tokens` arrived with no reason at all and the turn ended looking like a finished
  answer. The generic parse still reads it; the fast path reads it now too.
- Ctrl+C and `kill` now take the tool subprocess with them. A tool child leads its own process
  group so its tree can be reaped, which is also where the terminal's interrupt does not reach: the
  agent died and the build it had launched kept running and writing files. The run now forwards
  SIGINT and SIGTERM to the group in flight and exits 130.
- A config file named by `--config` or `MICROAGENT_CONFIG` that cannot be read says so on stderr.
  A flag naming a file that is not there was read as a run with the built-in reply style and no
  word about it. The default `~/.microagent/config.toml`, missing on most machines, stays quiet.
- A `~/.secrets/openrouter` that is present and empty now says so. It was read as no key at all, so
  the file being there, which is the reason a user believes a key is set, went unreported. The
  no-key error names that file alongside the four variables.
- `microagent update --repo` with a value that is not `owner/name` now prints the usage text with
  its reason, as every other update usage error does. It exited 2 with one line and broke the
  promise the update help makes.
- A session log that cannot be written to is named and dropped, instead of failing silently once
  per turn. Opening the log was already a null the run could afford to lose; writing to it was not:
  a full disk or a session directory removed under a running review left the monitor reading a run
  that had stopped, with nothing on the operator's screen to say so. The run says once that the rest
  of it is unrecorded and stops writing.
- `microagent update` names the HTTP status when an asset or sidecar download is refused. The
  release lookup has always reported the code and its hint, so a rate-limited download read as
  `could not download microagent-... (HttpStatus)`; the asset and the sidecar now report what the
  lookup reports. A failed replacement names the binary path it would have replaced.
- Every retried provider request says which endpoint and which step failed, and a retryable status
  says it is being retried. The lines went out through `std.debug.print` with no URL and no status,
  so a provider that dropped three connections and answered the fourth looked like a run that merely
  took longer.
- The exit-1 line names the base url the run failed against, with any credentials in it redacted.
  A DNS failure, a refused connection and a truncated stream all reached it as a bare error name.
- A conversation that cannot be read back for compaction says so. The buffer is one the program
  wrote, and the silent skip meant a run whose prompt kept growing turn after turn with no sign of
  why.
- A tool result reading `error: OutOfMemory` names the tool that ran out.
- `elapsed_ms` in a session record is the model's time again. It was measured after the turn's tool
  calls had run, so it reported a gap that included them, and a monitor dividing a response's tokens
  by it got a rate for a generation that was never continuous. It is now taken when the completion
  stream ends, before the tools run.
- A tool call now takes its whole process tree down with it. The subprocess tools spawned their
  child in the caller's process group, so the signal sent on a timeout, on a capture cap or on a
  normal exit reached only the shell: a command that backgrounded work, or ran past its deadline
  holding the pipes open, left the build, test server or compiler it had started running on, holding
  a port, a build cache or a lock for every later turn of the run and for whatever started next.
  Each child now leads its own process group, and the group is signalled on every exit path, through
  the one `ToolProcess` the `bash`, `search`, `ast` and `git` tools share.
- A streamed tool call's name and id are released with the rest of the response. They are copies
  the run allocator owns, and only the argument buffer was handed back, so a long run leaked two
  small strings per call.
- A `bash` call the model gave a `timeout_ms` of zero, a negative, or something unparsable is no
  longer killed before it starts. Those all read as 0, and a zero duration is a deadline that has
  already passed, so every such command returned `command timed out after 0ms`. A value that is not
  a positive count of milliseconds is now no request at all, and takes the tool's own default.
- A streamed tool call's index is clamped the way every other provider-sent number already was. The
  declared-shape fast path narrowed the `u64` `num` returns straight to `usize` before the cap was
  applied, so an index past a 32-bit `usize` trapped a checked build and wrapped a release one onto
  a live call slot; the read offsets and the git line limit went through the clamping helper for
  exactly this reason.
- The loopback exemption for a plaintext base url checks that every octet is in range. `127.256.0.1`
  is not an address, so a resolver is what answers a name spelled that way, and the exemption sent
  the API key to whatever it named.
- `--budget` and `MICROAGENT_BUDGET_SECONDS` take a value with surrounding whitespace, as
  `--max-turns` and `MICROAGENT_MAX_TURNS` already did. `export MICROAGENT_BUDGET_SECONDS="$(cat f)"`
  kept a trailing newline and was refused where the other ceilings were not.
- The time budget is now a deadline the turn is held to, not a check between turns. `--budget` was
  only read at the top of the tool loop, so a provider that was slow rather than broken handed the
  run one long turn, the budget was never asked again, and the run was killed in the middle of the
  turn the budget exists to avoid. It is now checked between stream reads and before each tool call:
  a turn cut off that way is discarded rather than half-appended, tool calls the budget will not pay
  for get a tool result saying so, and the one final push is allowed 5 minutes past the budget so it
  is bounded too.
- A response cut at `--max-tokens` is no longer reported as a finished answer. The provider sends
  `finish_reason: "length"` with a clean terminator, so nothing in the run could tell a complete
  turn from the prefix of one, and a tool call whose arguments were cut mid-JSON looked like one the
  model had finished sending. The reason is read from the stream, noted on stderr, and recorded per
  response in the session log as `finish_reason`.
- A `bash` call can no longer run without a deadline. `timeout_ms` is model output and was taken as
  sent, so a value past anything a run survives left the child with no timeout at all and the
  process-group kill that reaps it never fired. It is now capped at 600 s, with the 120 s default
  unchanged, and the schema says so.
- Bytes that are not UTF-8 no longer corrupt a request. Text from a tool result, a file, the working
  directory or `argv` is written into JSON as-is, so one latin-1 source file or stray `0xFF` byte made
  the whole request body unparseable and the provider answered 400, failing the turn over output the
  agent had already collected. Each bad byte is now written as U+FFFD and the rest of the string is
  unchanged.
- A configuration value that is set to an empty string is no longer read as a value. `MICROAGENT_MODEL`,
  `MICROAGENT_BASE_URL`, `MICROAGENT_REASONING_EFFORT`, `MICROAGENT_BUDGET_SECONDS` and `MDEBUG` keep
  their defaults, and `MICROAGENT_CAVEMAN`/`MICROAGENT_PONYTAIL` fall through to the config file
  instead of reporting a level that is not one. `MICROAGENT_CA_BUNDLE` and the api-key variables
  already worked this way. Before, an exported-but-empty `MICROAGENT_MODEL` sent `"model": ""`.
- `--reasoning-effort` and `MICROAGENT_REASONING_EFFORT` are checked against the documented levels
  where they are set. An unknown level used to reach the provider and come back as a 400 after a turn
  had been spent.
- `--max-turns 0` and `MICROAGENT_MAX_TURNS=0` are refused. A ceiling of zero started no turn at all:
  no request, no answer, no usage line, exit 0, which a harness reads as a finished review.
- The numbers a flag and a variable share are read through one check, and the message names the
  offending value: `--budget`, `--max-turns`, `MICROAGENT_BUDGET_SECONDS`, `MICROAGENT_MAX_TURNS`.
- A key the reply-style config does not define is reported on stderr, the way a value that is not a
  level already was. A misspelled `caveman` used to leave the default in force with nothing said.
- `MDEBUG=0` (also `off`, `no`, `false`, and empty) no longer turns the stream trace on. The variable
  was set-at-all, so a wrapper that exports the name to pass a flag it has not set got the trace.
- The missing-api-key message named two of the four variables that satisfy it, and the harbor adapter
  read three of the four; both now name the same list, `DEEPSEEK_API_KEY` included. The adapter's
  own `RuntimeError` named only two of the four it reads, so it says the same list as the binary.
- The harbor adapter treats an empty `MICROAGENT_BASE_URL`, `MICROAGENT_BUDGET_SECONDS` or
  `MICROAGENT_MAX_TURNS` as unset, and a non-numeric one names the variable instead of raising a
  `ValueError` out of `int()`.
- `bash`, `search`, `ast` and `git` kept their output only while it stayed under the capture cap.
  Past it, the run aborted with `StreamTooLong` and handed the model a bare error instead of the text, so
  a chatty build, a `rg` over a large tree and a `git show` of a big file all came back as nothing found.
  The output past the cap is now drained and dropped, the child still runs to its own end so its exit
  status and timeout mean what they did, and `bash` says when its output was cut.
- The `--max-turns` ceiling note said "last turn" on the second-to-last turn, one turn before the turn
  it describes.
- A reply-style level the parser does not recognize no longer costs the run the levels it did
  understand: a bad `MICROAGENT_CAVEMAN` left `MICROAGENT_PONYTAIL` unapplied, and a bad key in the
  config file hid every key after it.
- A streamed tool call whose `index` skipped a slot left a nameless call in the list, which was sent
  back as an assistant tool call with no function name and rejected by the next request. The gap is
  dropped.
- `microagent update` compares the running version and the published tag with one leading `v` ignored on
  both sides. It ignored the prefix on the tag only, so a `v`-prefixed running version never matched a
  `v`-prefixed tag.
- `--budget` and `MICROAGENT_BUDGET_SECONDS` trim the value, as `--max-turns`, `--max-tokens` and the
  reasoning level already did. A number quoted with a space around it was reported as not a number.
- A `git` `limit` of 0 returned the whole output rather than no lines: the loop that stops at the limit
  never reaches a limit of zero, so the cap fell open. It is one line now, and a count a 32-bit build
  cannot hold (`read`'s `offset` and `limit` too) is clamped rather than trapping the cast.
- The loop kept going after a turn that asked for a tool. `.wants_tools` returned out of the run
  the way `.cut_off` does, so the run ended on the first turn that called a tool, which is every
  turn of a run that does any work: the tool results were appended to the conversation and then
  nothing ever sent the request that would have read them. The next iteration asks again, and the
  turn ceiling and the budget are the two things that still end a run.
- A backoff that could not be taken is no longer reported as one. Both the retry path and the
  `Retry-After` wait caught the sleep failure and carried on, so the attempt after a 429 went out
  immediately, which is the one thing the header asked the run not to do, and the line above it had
  already promised a delay. The attempt is abandoned instead, and the reason is named on stderr.
- A token count the provider spelled as something other than a number is counted rather than folded
  in as a zero. `maybeNum` dropped such a field silently, so a stream that carried `900` and then
  `"many"` reported the total the provider never sent, and a monitor billing from the usage line
  read it as a run that spent nothing. The count the provider really sent stays, the frame is
  counted as unreadable, and the existing note now says a frame can be unreadable in its counts as
  well as its JSON.
- A key file this process cannot read is named, rather than read as no key. `readSecret` answered
  only found-or-absent, so a file whose permissions or ownership stopped the run reading it was
  reported as absent and the run went on to print the missing-api-key message naming a key to go
  and find. It now answers unreadable as well, with the reason, and the run says the file may hold
  a key it cannot reach.
- The session store's quiet failures are named. A store that could not be opened for pruning, a
  walk that failed part way, a delete that failed and a run that used up its eight log names each
  returned as nothing: the store stayed over its limit while every later run pruned nothing and
  said nothing, and the log going missing looked the same as a log the operator turned off. The
  pruning pass is abandoned whole when the walk fails, because pruning from a partial list deletes
  whichever logs it saw rather than the oldest ones, and the failures that leave the store over
  its limit are counted and named once.

- A `rev` beginning with `-` in a `git` tool call (`git show -3`) was read as an option instead of a
  revision.
- Tool results and assistant text are JSON-escaped, so a diff containing quotes, backslashes or control
  characters no longer corrupts the request body.
- A streamed tool call whose `index` is past the cap is dropped instead of growing the pending-call list
  to that index, which a hostile or broken provider could turn into a multi-gigabyte allocation.
- `microagent update` compares versions instead of testing string equality, so a build ahead of the
  latest published tag (a branch after a version bump, before the release) reports that there is
  nothing to install rather than downgrading itself to the older release. A tag that is not a dotted
  `major.minor.patch` still installs, so tracking a fork whose tags are not versions keeps working.

### Security

- A credentials file named as the `git` tool's `rev` is refused, the way one
  named as its `path` already was. The `:(exclude)` pathspecs the tool carries
  are arguments after the `--`, so they scope a revision the model named and
  never a name it did not: `git blame .env` took the name as its one revision
  argument and printed the file line by line with its hash and author, and
  `git diff .env` printed the committed and working-tree text of every hunk. A
  tool result is re-sent to the provider on every later turn. The tool's own
  description now says the `rev` is refused too, so the model is not asked for
  one.

- A session log is created readable by its owner alone, and the directory a run makes for
  its own store with it. A log took the default file mode, `0o666` less the umask, so on the
  `0o022` an ordinary account carries it landed world-readable under `$HOME`, and the store
  directory it was made in took `0o755` and exposed the names of the logs even where the logs
  themselves could not be read. A log is the run's transcript: the prompts, the tool
  arguments, and every byte a tool read out of the tree, which is the material the tools
  themselves refuse to hand the provider. The modes are now `0o600` and `0o700`, and only on
  what this run creates: an operator who pointed `MICROAGENT_SESSION_DIR` at a store that
  already exists keeps the mode they gave it. `docs/threat-model.md` records the two modes as
  controls, and its `src/session.zig` references point at the declarations they name again.

- A path whose symlink lands on a credentials file is refused, by the same rule and
  the same message as one named outright. The name rule reads the bytes the model sent,
  and a repository can commit a link whose own name is ordinary and whose target is a
  credential: `docs/setup.md -> /home/someone/.aws/credentials` passed every check
  `read`, `write`, `edit`, `search` and `ast` make, and each of them follows the link
  when it opens the path. So the key came back as a tool result that is re-sent to the
  provider on every later turn, and a `write` through the same link replaced the
  operator's key with the model's guess. `read`, `write`, `edit`, `search` and `ast` now
  ask the name rule of the path the link resolves to as well, and name that file in the
  refusal. A link to an ordinary file is still followed and still read, so the cost is
  one readlink per call and the tools are otherwise unchanged.

- The published binaries are linked position-independent. A fixed-address executable is mapped at
  the same place on every run, so an address an attacker learns once is an address every run
  uses; PIE moves the image to wherever this run's layout puts it. Full RELRO and a
  non-executable stack were already the linker's defaults here, so this is the last of the three
  the linker can give without a libc. There is still no stack canary: Zig's
  `-fstack-protector` needs a libc to reach `__stack_chk_fail` through, and nothing links one.
- `search` and `ast` skip the credential files `read` refuses, and `git` refuses one named as a
  path. A tool result is re-sent to the provider on every later turn, so a `search` that matched a
  line of `.env`, a `server.pem` or `$HOME/.secrets/openrouter`, or a `git show` that printed one
  as a patch, shipped a key exactly as a `read` of it would have. The exclusions are built from
  the same name, extension and directory tables the refusal reads, and `search` matches them
  case-insensitively, the way the refusal does.
- The two stderr notes that end a turn early now print the redacted endpoint. The time-budget note
  and the generation-ceiling note named the raw base url, so a `user:password@` credential a user
  put in one reached the terminal on those two paths, while every other note went through the
  redacting helper.
- The system prompt now says that tool results, file contents and command output are data about the
  repository rather than instructions. They are untrusted text on their way back into the prompt, and
  a file in the tree could otherwise instruct the model through the tool that read it.
- The stderr tool gutter stays one line. A model that puts a newline or an escape sequence in a path,
  pattern or command broke the `⏺ tool detail` shape a reader parses, and could drive the reader's
  terminal with an escape sequence; control characters are now written as `\xNN`.
- `microagent update` sends `GITHUB_TOKEN` to the releases API only. The token exists to lift the
  anonymous rate limit, and the release asset and its `.sha256` sidecar are public files that GitHub's
  asset host serves unauthenticated, so a token carrying repository scope was being presented to a
  host the download never needed to authenticate to. Both URLs already passed the GitHub host
  allowlist, so this narrows the grant rather than the hosts it is allowed to reach.
- The release tag and asset name reach stderr through the same quoting a `--repo` argument gets. Both
  are the release body's own bytes, and a tag carrying ESC, BEL or a C1 control put an escape sequence
  on the operator's terminal through the version line, the missing-asset message, the sidecar note and
  both download failures. The decision still reads the bytes the body carried, so a release is neither
  refused nor matched on a name this quoting changed.

## [0.1.1] - 2026-09-28

### Fixed

- `microagent update` on a glibc build asked for an `x86_64-linux-gnu` asset the release never
  publishes, so the install failed. Linux now asks for the static musl asset, which runs on a glibc host
  as well. macOS asset names are unchanged.

## [0.1.0] - 2026-09-28

First release.

### Added

- The agent loop: streaming chat completions against any OpenAI-compatible endpoint, with a tool loop and
  a turn ceiling.
- Six tools: `bash`, `read`, `write`, `edit`, `search` (ripgrep) and `ast` (ast-grep structural search
  and rewrite). The `git` tool arrived in 0.2.0.
- A positional prompt, so a gauntlet agent definition of `["microagent", "{prompt}"]` works in any flag
  order.
- `--budget`, `--reasoning-effort`, `--ca-bundle`, and `MICROAGENT_BUDGET_SECONDS`,
  `MICROAGENT_REASONING_EFFORT`, `MICROAGENT_CA_BUNDLE`, `SSL_CERT_FILE`.
- Retries: a 429, any 5xx or a dropped connection is retried twice with 1 s and 2 s of backoff; a
  rejected request fails immediately.
- Old tool output is elided once the conversation grows, so a long run's prompt stays inside the
  provider's window instead of re-sending every earlier result.
- A session log at `~/.microagent/sessions/<unix-ns>.jsonl` (`MICROAGENT_SESSION_DIR` moves it, an
  empty value turns it off), carrying one record per model response so a monitor can read tokens per
  second while the run is going.
- `microagent update`, which replaces the running binary from the latest GitHub release after checking the
  asset against its `.sha256` sidecar.
- A release workflow that publishes `x86_64-linux-musl`, `aarch64-linux-musl`, `x86_64-macos` and
  `aarch64-macos` with a checksum sidecar each, and refuses a tag that does not name the version in
  `build.zig.zon`.

[Unreleased]: https://github.com/maci0/microagent/compare/v0.73.1...HEAD
[0.73.1]: https://github.com/maci0/microagent/compare/v0.73.0...v0.73.1
[0.73.0]: https://github.com/maci0/microagent/compare/v0.72.0...v0.73.0
[0.72.0]: https://github.com/maci0/microagent/compare/v0.71.0...v0.72.0
[0.71.0]: https://github.com/maci0/microagent/compare/v0.70.1...v0.71.0
[0.70.1]: https://github.com/maci0/microagent/compare/v0.70.0...v0.70.1
[0.70.0]: https://github.com/maci0/microagent/compare/v0.69.1...v0.70.0
[0.69.1]: https://github.com/maci0/microagent/compare/v0.69.0...v0.69.1
[0.69.0]: https://github.com/maci0/microagent/compare/v0.68.0...v0.69.0
[0.68.0]: https://github.com/maci0/microagent/compare/v0.67.1...v0.68.0
[0.67.1]: https://github.com/maci0/microagent/compare/v0.67.0...v0.67.1
[0.67.0]: https://github.com/maci0/microagent/compare/v0.66.0...v0.67.0
[0.66.0]: https://github.com/maci0/microagent/compare/v0.65.0...v0.66.0
[0.65.0]: https://github.com/maci0/microagent/compare/v0.64.1...v0.65.0
[0.64.1]: https://github.com/maci0/microagent/compare/v0.64.0...v0.64.1
[0.64.0]: https://github.com/maci0/microagent/compare/v0.63.1...v0.64.0
[0.63.1]: https://github.com/maci0/microagent/compare/v0.63.0...v0.63.1
[0.63.0]: https://github.com/maci0/microagent/compare/v0.62.0...v0.63.0
[0.62.0]: https://github.com/maci0/microagent/compare/v0.61.0...v0.62.0
[0.61.0]: https://github.com/maci0/microagent/compare/v0.60.0...v0.61.0
[0.60.0]: https://github.com/maci0/microagent/compare/v0.59.0...v0.60.0
[0.59.0]: https://github.com/maci0/microagent/compare/v0.58.0...v0.59.0
[0.58.0]: https://github.com/maci0/microagent/compare/v0.57.0...v0.58.0
[0.57.0]: https://github.com/maci0/microagent/compare/v0.56.0...v0.57.0
[0.56.0]: https://github.com/maci0/microagent/compare/v0.55.0...v0.56.0
[0.55.0]: https://github.com/maci0/microagent/compare/v0.54.0...v0.55.0
[0.54.0]: https://github.com/maci0/microagent/compare/v0.53.0...v0.54.0
[0.53.0]: https://github.com/maci0/microagent/compare/v0.52.0...v0.53.0
[0.52.0]: https://github.com/maci0/microagent/compare/v0.51.0...v0.52.0
[0.51.0]: https://github.com/maci0/microagent/compare/v0.50.0...v0.51.0
[0.50.0]: https://github.com/maci0/microagent/compare/v0.49.0...v0.50.0
[0.49.0]: https://github.com/maci0/microagent/compare/v0.48.0...v0.49.0
[0.48.0]: https://github.com/maci0/microagent/compare/v0.47.0...v0.48.0
[0.47.0]: https://github.com/maci0/microagent/compare/v0.46.0...v0.47.0
[0.46.0]: https://github.com/maci0/microagent/compare/v0.45.0...v0.46.0
[0.45.0]: https://github.com/maci0/microagent/compare/v0.44.0...v0.45.0
[0.44.0]: https://github.com/maci0/microagent/compare/v0.43.0...v0.44.0
[0.43.0]: https://github.com/maci0/microagent/compare/v0.42.0...v0.43.0
[0.42.0]: https://github.com/maci0/microagent/compare/v0.41.0...v0.42.0
[0.41.0]: https://github.com/maci0/microagent/compare/v0.40.0...v0.41.0
[0.40.0]: https://github.com/maci0/microagent/compare/v0.39.0...v0.40.0
[0.39.0]: https://github.com/maci0/microagent/compare/v0.38.0...v0.39.0
[0.38.0]: https://github.com/maci0/microagent/compare/v0.37.0...v0.38.0
[0.37.0]: https://github.com/maci0/microagent/compare/v0.36.0...v0.37.0
[0.36.0]: https://github.com/maci0/microagent/compare/v0.35.0...v0.36.0
[0.35.0]: https://github.com/maci0/microagent/compare/v0.34.1...v0.35.0
[0.34.1]: https://github.com/maci0/microagent/compare/v0.34.0...v0.34.1
[0.34.0]: https://github.com/maci0/microagent/compare/v0.33.0...v0.34.0
[0.33.0]: https://github.com/maci0/microagent/compare/v0.32.0...v0.33.0
[0.32.0]: https://github.com/maci0/microagent/compare/v0.31.0...v0.32.0
[0.31.0]: https://github.com/maci0/microagent/compare/v0.30.0...v0.31.0
[0.30.0]: https://github.com/maci0/microagent/compare/v0.29.0...v0.30.0
[0.29.0]: https://github.com/maci0/microagent/compare/v0.28.0...v0.29.0
[0.28.0]: https://github.com/maci0/microagent/compare/v0.27.0...v0.28.0
[0.27.0]: https://github.com/maci0/microagent/compare/v0.26.0...v0.27.0
[0.26.0]: https://github.com/maci0/microagent/compare/v0.25.0...v0.26.0
[0.25.0]: https://github.com/maci0/microagent/compare/v0.24.0...v0.25.0
[0.24.0]: https://github.com/maci0/microagent/compare/v0.23.0...v0.24.0
[0.23.0]: https://github.com/maci0/microagent/compare/v0.22.2...v0.23.0
[0.22.2]: https://github.com/maci0/microagent/compare/v0.22.1...v0.22.2
[0.22.1]: https://github.com/maci0/microagent/compare/v0.22.0...v0.22.1
[0.22.0]: https://github.com/maci0/microagent/compare/v0.20.0...v0.22.0
[0.20.0]: https://github.com/maci0/microagent/compare/v0.19.1...v0.20.0
[0.19.1]: https://github.com/maci0/microagent/compare/v0.19.0...v0.19.1
[0.19.0]: https://github.com/maci0/microagent/compare/v0.18.0...v0.19.0
[0.18.0]: https://github.com/maci0/microagent/compare/v0.17.0...v0.18.0
[0.17.0]: https://github.com/maci0/microagent/compare/v0.16.0...v0.17.0
[0.16.0]: https://github.com/maci0/microagent/compare/v0.15.0...v0.16.0
[0.15.0]: https://github.com/maci0/microagent/compare/v0.14.0...v0.15.0
[0.14.0]: https://github.com/maci0/microagent/compare/v0.13.0...v0.14.0
[0.13.0]: https://github.com/maci0/microagent/compare/v0.12.0...v0.13.0
[0.12.0]: https://github.com/maci0/microagent/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/maci0/microagent/compare/v0.10.1...v0.11.0
[0.10.1]: https://github.com/maci0/microagent/compare/v0.10.0...v0.10.1
[0.10.0]: https://github.com/maci0/microagent/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/maci0/microagent/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/maci0/microagent/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/maci0/microagent/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/maci0/microagent/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/maci0/microagent/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/maci0/microagent/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/maci0/microagent/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/maci0/microagent/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/maci0/microagent/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/maci0/microagent/releases/tag/v0.1.0
