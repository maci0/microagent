# Harness benchmark

This file measures the harness, not the model: memory footprint, startup cost, prompt overhead,
streaming/compaction throughput, and whether the loop finishes real tasks. Model latency dominates
wall time in any agent loop, so harness-only numbers are the ones worth comparing directly.

Environment: `x86_64` Linux, Zig 0.17.1 (`v0.54.0` headline measurements on 2026-12-12; earlier
cross-harness baselines noted with their dates). Each section names the script or tool behind its
numbers: `bench/maxrss.py` for peak RSS, `perf stat` / Valgrind Callgrind for CPU instructions,
`zig build bench-tools-sweep` for `1 -> 100B` sweeps, and `bench/overhead.sh`, `bench/run.sh`,
`bench/gauntlet.sh`, and `bench/harbor.sh` for end-to-end runs.

## Contents

- [Harness costs](#harness-costs)
  - [Memory footprint](#memory-footprint)
  - [Binary size and source](#binary-size-and-source)
  - [Startup](#startup)
  - [Un-cacheable request bytes](#un-cacheable-request-bytes)
  - [Harness prompt overhead](#harness-prompt-overhead)
  - [Prompt cache](#prompt-cache)
  - [Streaming profile](#streaming-profile)
  - [Billion-scale benchmarks](#billion-scale-benchmarks)
  - [Fault injection](#fault-injection)
- [Task results](#task-results)
  - [One trivial request](#one-trivial-request)
  - [Task benchmark](#task-benchmark)
  - [gauntlet loop](#gauntlet-loop)
  - [Usefulness](#usefulness)
  - [Harbor suites (TB4, Aider polyglot, DeepSWE)](#harbor-suites-tb4-aider-polyglot-deepswe)
  - [Terminal-Bench 2](#terminal-bench-2)
  - [SWE-bench Verified](#swe-bench-verified)
  - [Head to head with opencode](#head-to-head-with-opencode)
- [Harness faults the benchmarks found](#harness-faults-the-benchmarks-found)
- [Method notes](#method-notes)
- [Not measured / open](#not-measured--open)
- [Reproducing](#reproducing)

## Harness costs

### Memory footprint

For an unattended coding agent, peak resident memory (`VmHWM`) is what every concurrent copy costs.
Measured with [bench/maxrss.py](../bench/maxrss.py) (`ptrace` + `PTRACE_O_TRACEEXIT` reading
`/proc/<pid>/status` `VmHWM` right before exit so sub-millisecond runs are not missed; median of
five runs on `x86_64` Linux):

| harness | peak resident |
| --- | ---: |
| **microagent `v0.54.0` (1-frame loopback, `ReleaseSmall`)** | **0.40 MB** (408 kB) |
| **microagent `v0.54.0` (`--version`, `ReleaseSmall`)** | **0.68 MB** (700 kB) |
| **microagent `v0.54.0` (all features on, `ReleaseSmall`)** | **1.40 MB** (1,436 kB) |
| grok 1.0.41 (`--version`) | 24.7 MB |
| codex-cli 0.158.0 (`--version`) | 27.7 MB |
| claude 2.1.284 (`--version`) | 36.7 MB |
| crush v0.96.1 (`--version`) | 57.6 MB |
| opencode 1.18.31 (`--version`) | 198 MB |
| kimi 2.1.1 (`--version`) | 326 MB |

At `--version`, microagent (**700 kB** / 0.68 MB) is 36x smaller than grok, 291x smaller than
opencode, and 479x smaller than kimi; its 1-frame loopback footprint (**408 kB** / 0.40 MB) is 92x
smaller than claude, 495x smaller than opencode, and 815x smaller than kimi. With every opt-in
feature enabled simultaneously via [`bench/memory_all_features.py`](../bench/memory_all_features.py)
(Landlock sandbox, `AGENTS.md`, `SKILL.md`, live HTTP MCP server, OTLP OpenTelemetry export,
`--output-schema`, `--output-file`, `deny_commands`, and session log), microagent holds **1,436 kB**
(1.40 MB) — 17.6x smaller than grok, 26x smaller than claude, 141x smaller than opencode, and 232x
smaller than kimi.

`ReleaseSmall` loopback progression across releases (`bench/stub_provider.py`, medians in kB):

| build | 1 frame | 5,000 frames | 50,000 frames |
| --- | ---: | ---: | ---: |
| `v0.42.0` baseline | 1,176 | 1,224 | 1,612 |
| Indexed history + profiled code layout | 900 | 1,016 | 1,012 |
| `v0.48.0` (`.rodata.hot` + `-fdata-sections` + `.rodata.cold`) | 528 | 656 | 1,040 |
| **`v0.54.0`** (`.rodata.hot` + `.hot` layout + `O(1)` streaming) | **408** (-65%) | **536** (-56%) | **920** (-43%) |

Build-mode ratio comparison (measured on the same 2026-09-29 baseline in kB; `ReleaseSmall` is
28%-41% below `ReleaseFast` and under half of `ReleaseSafe`, which is why release assets, `make`,
and `make musl` ship `ReleaseSmall`):

| build | `--version` | refused | 1 frame | 5,000 frames | 50,000 frames |
| --- | ---: | ---: | ---: | ---: | ---: |
| **ReleaseSmall** | **540** | **764** | **768** | **868** | **1,300** |
| ReleaseFast | 788 | 1,244 | 1,300 | 1,320 | 1,812 |
| ReleaseSafe | 1,120 | 2,156 | 1,884 | 1,884 | 3,164 |

![Peak resident memory vs other coding agents and across microagent releases](charts/memory-footprint.svg)

Run `make memory` on `x86_64` Linux (with ptrace permission) to verify the `ReleaseSmall` loopback
medians against [bench/memory.py](../bench/memory.py). Longer text, TLS, tools, and REPL history add
working-set memory; see [Linux code layout](performance.md#linux-code-layout).

### Binary size and source

Stripped release binaries (`.strip = optimize != .Debug` in `build.zig`, measured on `x86_64` Linux):

| build | binary |
| --- | ---: |
| `zig build -Doptimize=ReleaseSmall` (stripped) | 931,368 B (0.89 MiB) |
| `zig build -Doptimize=ReleaseFast` (stripped) | 1,897,944 B (1.81 MiB) |
| `zig build -Doptimize=ReleaseSafe` (stripped) | 1,718,976 B (1.64 MiB) |
| `zig build` (Debug, unstripped) | 45,730,040 B (43.61 MiB) |

No runtime, package manager, `node_modules`, or Python is bundled. See
[CONTRIBUTING.md](../CONTRIBUTING.md#repository-layout) for the source layout.

### Startup

`--version`, `perf stat -r 10 -e instructions:u,task-clock` (2026-09-29 competitor session;
microagent re-checked with the same `perf` command):

| harness | instructions | CPU time |
| --- | ---: | ---: |
| microagent, `ReleaseFast` | 33,030 | 0.23 ms (+-2%) |
| **microagent, `ReleaseSmall` (release asset)** | **43,156** | **0.13 ms** (+-2%) |
| codex 0.157.1 | 8.3 M | 13.1 ms (+-7%) |
| claude 2.1.284 | 12.2 M | 7.6 ms (+-4%) |
| grok 1.0.41 | 138 M | 27.4 ms (+-1%) |
| opencode 1.18.31 | 3.59 G | 738 ms (+-2%) |
| kimi 2.1.1 | 4.14 G | 772 ms (+-4%) |

Startup matters for tight loops (`--retries`, short timeouts, hundreds of reviews). Turns after the
first reuse the TLS connection via `std.http.Client` keep-alive pooling rather than paying a fresh
handshake per turn.

### Un-cacheable request bytes

A provider's prompt cache only reuses an unchanged byte prefix, so constant fields must sit ahead of
the growing `messages` array (see [usage.md](usage.md#prompt-cache)). Moving `tools_json` before
`messages` cut un-cacheable tail bytes from 4,306 bytes/turn (~1,077 tokens, 0.43 MB over a 100-turn
review) to **2 bytes/turn** (`]}`). Two unit tests pin this ordering.

### Harness prompt overhead

Static request components in bytes (derived from `src/main.zig`, default model
`deepseek/deepseek-v4-flash`, `max_tokens = 65536`):

| component | bytes |
| --- | ---: |
| system prompt (`{"role":"system","content":"..."}`) | 3,784 |
| nine built-in tool schemas (`tools_json` in `src/main.zig`) | 5,506 |
| scaffolding (`model`, stream flags, `max_tokens`, `]}`) | 134 |
| **static subtotal** | **9,424** |

This excludes optional additions (`AGENTS.md`, skills, MCP tools, prompt addendum, working-directory
sentence, `--reasoning-effort`, `--temperature`), all of which precede `messages` inside the
cacheable prefix. Remote preset hosts use the compact schemas in `terse_tools` (`src/mcp.zig`); see
[Tool set](usage.md#tool-set).

### Prompt cache

Every turn re-sends the byte-identical prefix plus new messages, with no volatile fields ahead of
`messages`. `applyFrame` reads cached-token counters in OpenAI, DeepSeek, and Anthropic spellings
(pinned by `cached prompt tokens read every provider spelling`).

Measured reuse on `deepseek/deepseek-v4-flash` (OpenRouter, 7 turns, 1 `bash` call/turn, cumulative
totals):

| turn | prompt tokens | cached | cached share |
| ---: | ---: | ---: | ---: |
| 1 | 1,290 | 1,024 | 79% |
| 2 | 2,638 | 2,048 | 78% |
| 3 | 4,043 | 3,072 | 76% |
| 4 | 5,506 | 4,352 | 79% |
| 5 | 7,027 | 5,632 | 80% |
| 6 | 8,606 | 6,656 | 77% |
| 7 | 10,243 | 7,936 | 78% |

**Compaction & growth.** `ToolIndex.compact` fires only above `conversation_soft_limit` (400 KB),
eliding the oldest large tool results while keeping everything ahead of the first elided span
byte-identical (pinned by `compaction leaves the cached prefix byte-identical`). Over a simulated
120-turn review (two 8 KB reads/turn; `zig build test -Dtest-filter="a long run keeps the
conversation bounded"`), average conversation sent is 278,587 B/turn with **250,694 B/turn (90%)**
reusable; compaction fires 8 times (first at turn 25, then every 13 turns). Because compaction fires
every half-limit and discards ~one limit, total uncached prefill is independent of
`conversation_soft_limit` — the knob trades cached prompt size per turn against how much evidence
the model retains.

### Streaming profile

The SSE reader is the harness's only hot loop, profiled against
[`bench/stub_provider.py`](../bench/stub_provider.py) on loopback (`ReleaseFast`):

| metric (5,000-frame loopback unless noted) | pre-`4d17882` | `v0.3.0` | **`v0.54.0`** |
| --- | ---: | ---: | ---: |
| `write`/`writev` syscalls | 5,002 | 26 | **chunk-buffered** |
| retired instructions (`ReleaseFast`) | 43.0 M | 29.2 M | **4.50 M Ir** (-83.3% / 6.0x vs 27.0 M baseline) |
| 20,000-frame content parse | — | 14.24 ms | **1.51 ms** (**9.43x** faster) |
| peak RSS, long stream (`ReleaseSmall` at `v0.54.0`) | 155.4 MB (40k) | 5.0 MB (40k) | **0.92 MB** (50k frames) |

Key changes: chunk-buffered stdout writes, per-frame scratch arena reset (`O(1)` memory, pinned by
`a long stream costs the largest frame, not the sum of frames`), declared frame shapes with
zero-copy plain content borrowing, and SIMD scanners. See
[flamegraph-loopback.svg](charts/flamegraph-loopback.svg),
[optimization-speedups.svg](charts/optimization-speedups.svg), and
[What was changed](performance.md#what-was-changed-and-what-it-bought).

```sh
uv run --no-project bench/stub_provider.py 18901 --frames 5000 &
export MICROAGENT_API_KEY=stub MICROAGENT_BASE_URL=http://127.0.0.1:18901/v1 \
  MICROAGENT_CONFIG= MICROAGENT_SKILLS= MICROAGENT_SESSION_DIR=
perf stat -e instructions:u microagent -p "say words" >/dev/null
```

### Billion-scale benchmarks

Measured on `v0.54.0` (`ReleaseFast`, `x86_64` Linux, Zig 0.17.1, 2026-12-12) to verify strict
$O(N)$ scaling and $O(1)$ scratch memory up to 1B frames / 1 GB and across full 12-order-of-magnitude
(`1 -> 100B` bytes) sweeps:

![Billion-scale SSE streaming, conversation compaction, and SIMD throughput](charts/billion-scale.svg)

**Core billion-scale highlights (1B frames / 1 GB):**

| workload | scale | elapsed | throughput | peak `VmHWM` |
| --- | ---: | ---: | ---: | ---: |
| `stream.applyFrame` (49 B content frame) | 1,000,000,000 frames (49 GB) | 36.09 s | **27.71 M frames/s (1.36 GB/s)** | **1,636 kB** |
| `stream.applyFrame` (120 B tool-arg frame) | 100,000,000 frames (12 GB) | 28.45 s | **3.52 M frames/s (0.42 GB/s)** | **1,612 kB** |
| `ToolIndex.compact` (8 KB -> 400 KB limit) | 128,000 msgs (1.06 GB -> 12.44 MB) | 16.45 ms | **64.19 GB/s** | — |
| `chat.terminalSafe` (SIMD) | 1,000,000,000 B (1 GB) | 39 ms | **25.41 GB/s** | — |
| `chat.terminalSafeAnswer` (SIMD) | 1,000,000,000 B (1 GB) | 44 ms | **22.58 GB/s** (+56.6%) | — |
| `chat.writeJsonContent` (SIMD) | 1,000,000,000 B (1 GB) | 46 ms | **21.61 GB/s** | — |

**Full `1 -> 100B` per-tool & core engine sweeps:**

Every built-in tool and core kernel has a dedicated 12-order-of-magnitude (`1` -> `100B` bytes, 10x
steps) report and chart in [docs/benchmarks/README.md](benchmarks/README.md):

- **Built-in tools (9):** [`read`](benchmarks/read.md) (5.57 GB/s),
  [`write`](benchmarks/write.md) (244.3 GB/s), [`edit`](benchmarks/edit.md) (6.41 GB/s),
  [`multi_edit`](benchmarks/multi_edit.md) (1.18 GB/s), [`todo`](benchmarks/todo.md) (0.24 GB/s),
  [`search`](benchmarks/search.md) (172.0 GB/s), [`ast`](benchmarks/ast.md) (192.5 GB/s),
  [`git`](benchmarks/git.md) (39.93 GB/s), [`bash`](benchmarks/bash.md) (0.18 GB/s) — all holding
  flat `3.0-4.1 MB` `VmHWM` at 100B.
- **Core engine kernels (6):** [`docs/benchmarks/core.md`](benchmarks/core.md) (`compact` 38.40 GB/s,
  `terminal_safe` 9.75 GB/s, `write_json_content` 8.56 GB/s, `terminal_safe_answer` 7.22 GB/s,
  `sse_content` 0.57 GB/s, `sse_tool_args` 0.28 GB/s at 100B).

### Fault injection

`bench/stub_provider.py --fail-first 2` returns HTTP 503 twice before streaming 200 SSE: microagent
backs off 1 s then 2 s, completes in 3.02 s total, and exits 0. Plain HTTP works on loopback for
local vLLM/LiteLLM endpoints; HTTP 400 fails immediately unless `--reasoning-effort` triggers a
single retry without `reasoning` ([failure handling](usage.md#failure-handling)).

## Task results

### One trivial request

`Reply with exactly: pong`, one-shot, no repository (harness overhead + one provider round trip):

| harness | model | wall | run tokens |
| --- | --- | ---: | ---: |
| microagent | deepseek/deepseek-v4-flash | 3.9 s | 972 |
| opencode | build · big-pickle | 4.2 s | n/a |
| kimi | kimi CLI default | 8.2 s | n/a |

### Task benchmark

Three small tasks (`bench/tasks/*`: `cli-flag`, `empty-mean`, `parse-bug`), scored by a hidden
`check.sh` via `sh bench/run.sh microagent kimi opencode`:

| harness | model | cli-flag | empty-mean | parse-bug | result |
| --- | --- | ---: | ---: | ---: | --- |
| microagent | deepseek/deepseek-v4-flash | 17.7 s (7,284 tok) | 10.6 s (5,228 tok) | 18.0 s (5,853 tok) | **3/3 pass** |
| kimi 2.1.1 | CLI default | 31.3 s | 23.7 s | 20.5 s | 3/3 pass |
| opencode 1.18.31 | build · big-pickle | 34.3 s | 22.3 s | 42.4 s | 3/3 pass |

All three landed minimal correct diffs. Because models differ, wall time compares stacks rather than
harnesses alone; only microagent emits machine-readable token counters in one-shot mode.

### gauntlet loop

Four `code-review` runs on scratch repos (`gauntlet -a microagent -r code-review --max-reviews 1
--once -t 8m -y`):

| run | result | wall | tokens | diff |
| --- | --- | ---: | ---: | --- |
| `calc.py` (empty-iterable crash) | passed | 2m41s | 1,833 | +5/-1 |
| `duration.py` (wrong unit math) | passed | 1m00s | 3,173 | +2/-2 |
| `calc.py` (empty-iterable crash) | passed | 1m04s | 3,012 | +2/-0 |
| `wc.py` (missing CLI flag) | passed | 47s | 2,151 | +7/-1 |

gauntlet parsed every token count directly from microagent's stdout usage lines.

### Usefulness

`bench/gauntlet.sh` runs real gauntlet reviews (12-minute cap, gauntlet 1.25.0) against a clone of
this repo and checks verdict, `git diff --numstat`, and `zig build test`:

| agent | model | budget | review | gauntlet | files | verify | wall |
| --- | --- | --- | --- | --- | ---: | --- | ---: |
| microagent (pre-hardening) | deepseek/deepseek-v4-flash | n/a | error-review | fail (timeout) | 0 | n/a | 720 s |
| microagent (pre-hardening) | deepseek/deepseek-v4-flash (`--reasoning-effort low`) | n/a | error-review | fail (timeout) | 0 | n/a | 720 s |
| microagent (pre-hardening) | stealth/space-bunny-alpha | n/a | error-review | fail (timeout) | 0 | n/a | 721 s |
| **microagent** | stealth/space-bunny-alpha | n/a | error-review | **pass** | 1 | ok | 284 s |
| **microagent** | stealth/space-bunny-alpha | n/a | error-review | **pass** | 1 | ok | 334 s / 335 s |
| **microagent** | stealth/space-bunny-alpha | n/a | cli-review | **pass** | 1 | ok | 372 s |
| microagent | deepseek/deepseek-v4-flash | 480 s | error-review | pass | 0 | n/a | 594 s |
| microagent | deepseek/deepseek-v4-flash | n/a | n/a | pass | 1 | ok | 330 s |
| kimi 2.1.1 | CLI default | n/a | error-review | pass | 1 | not run | 185 s |
| kimi 2.1.1 | CLI default | n/a | cli-review | pass | 2 | ok | 144 s |

Key findings from these runs:

1. **Bare positional prompt fixed custom-agent specs** (`["microagent", "{prompt}"]`) where gauntlet
   inserts `--model` flags between the binary and prompt.
2. **System prompt hardening stopped stdlib wandering** — the pre-hardening agent spent 12 minutes
   grepping Zig's `lib/std`; after hardening, runs made ~50 tool calls and landed verified diffs.
3. **`--budget` forces clean convergence** instead of hanging until the caller's timeout (though a
   budgeted pass with 0 changed files is why `bench/gauntlet.sh` checks both diff and tests).
4. **Model choice dominates**, and `--reasoning-effort low` did not rescue deepseek timeouts.

### Harbor suites (TB4, Aider polyglot, DeepSWE)

Three newer Harbor 0.23.0 suites are wired into `bench/harbor.sh` with fixed stride samples and
verified oracle/container plumbing, but **have no microagent model scores yet** (see
[adapter README](../integrations/harbor/README.md#run)):

| suite | registry dataset | stride sample | command | status |
| --- | --- | --- | --- | --- |
| Terminal-Bench 4.0 | `terminal-bench/terminal-bench@4.0.0` (66 tasks) | [bench/tb4-sample.txt](../bench/tb4-sample.txt) (22 tasks; 2 need GPU) | `bench/harbor.sh tb4` | oracle 1.0 on `html-js-filter`; microagent container upload + provider reachability verified |
| Aider polyglot | `aider/aider-polyglot` (225 tasks, 6 languages) | [bench/polyglot-sample.txt](../bench/polyglot-sample.txt) (21 tasks) | `bench/harbor.sh polyglot` | oracle 1.0 on Go/Python/Rust smoke tasks |
| DeepSWE | `datacurve/deep-swe-1-1` (113 tasks, no-network + allowlist) | [bench/deepswe-sample.txt](../bench/deepswe-sample.txt) (13 tasks) | `bench/harbor.sh deepswe` | oracle 1.0 on `expr-try-catch-errors`; allowlisted provider reachability verified |

### Terminal-Bench 2

Superseded by Terminal-Bench 4.0; kept as the record of what was run (`make musl` static binary
inside task containers, `deepseek/deepseek-v4-flash` via OpenRouter).

On the initial 5-task smoke set (600 s budget, `-n 2`), microagent completed **5/5 trials with 0
exceptions** and solved **3/5 (0.600)** (`log-summary-date-ranges`, `fix-git`, `cobol-modernization`;
`overfull-hbox` and `adaptive-rejection-sampler` scored 0.0). That run uncovered missing CA bundles
in bare `ubuntu:24.04` containers, motivating `--ca-bundle`. For the 23-task stride sample, see
[Head to head with opencode](#head-to-head-with-opencode).

### SWE-bench Verified

Harbor `swebench-verified@1.0`, deterministic stride sample of 13 instances (every 40th of 500,
sorted by name), `deepseek/deepseek-v4-flash`. Every run of the 13 is listed so repeated runs are
pooled rather than cherry-picked:

| run | config | solved | exceptions |
| --- | --- | ---: | ---: |
| `2026-09-28__22-33-12` | baseline harness (1200 s, 60-turn cap) | 5/13 | 0 |
| `compacted` | conversation compaction (5.44 M vs 6.10 M input tok) | 7/13 | 0 |
| `microagent-reasoning` | compaction, reasoning on, 1200 s | 7/13 | 0 |
| `microagent-full` | git tool, workflow prompt, 150 turns, 2700 s | 8/13 | 0 |
| `microagent-full-2` | same | 7/13 | 0 |
| `microagent-r3` | same | 6/13 | 0 |
| `microagent-r5` | same | 5/13 | 0 |
| `microagent-r6`, `microagent-r7` | loop regression ([faults](#harness-faults-the-benchmarks-found)) | 0/13 each | 13 each |
| `microagent-r8` | verification gate, reasoning off | 6/13 | 0 |
| `microagent-r9` | stronger completion rule, reasoning on | 7/13 | 2 |
| **pooled** (excl. r6/r7 fault) | 9 valid runs | **58/117 = 0.496** | 2 |

Notes:

- Thirteen instances carry ~`+/-13%` standard error; single-run swings (5/13 to 8/13) are sampling
  noise, not proven deltas.
- Compaction, the higher turn ceiling (`max_turns_default = 1000`, Harbor default 1200), and the
  post-edit verification gate are kept as unit-tested safeguards against real failure modes rather
  than claimed as score lifts on this sample.

### Head to head with opencode

Same machine, same model (`openrouter/deepseek/deepseek-v4-flash`), same containers, Harbor 0.23.0,
opencode 1.18.31 vs microagent ([adapter](../integrations/harbor/microagent_agent.py)).

**SWE-bench Verified (13 instances, benchmark's 3000 s timeout, two paired runs each):**

| metric | microagent | opencode 1.18.31 |
| --- | ---: | ---: |
| run 1 / run 2 | 8/13 (0.615) / 7/13 (0.538) | 6/13 (0.462) / 7/13 (0.538) |
| **pooled (26 paired trials)** | **15/26 = 0.577** | **13/26 = 0.500** |
| wall (per 13-instance run) | 16m25s / 18m29s | 24m34s / 30m09s |
| input tokens (per run) | ~4.5 M | ~8.2 M |
| exceptions | 0 | 0 |

An earlier 1200 s single-run pair scored 7/13 (microagent, 18m07s) vs 9/13 (opencode, 30m25s);
overall, both harnesses sit within each other's sampling noise on 13 instances, while microagent
uses ~half the input tokens and 1.5-1.7x less wall time.

**Terminal-Bench 2 (23-task stride sample, sequential, one harness at a time):**

| metric | microagent | opencode 1.18.31 |
| --- | ---: | ---: |
| solved | **11/23 = 0.478** | 7/23 = 0.304 |
| exceptions | **0** | 12 (9 setup timeouts, 2 agent timeouts, 1 exit) |
| wall | **55m31s** | 1h17m46s |
| input / output tokens | 16.5 M / 377 k | 8.7 M / 87 k |

The categorical difference is reliability: opencode lost 9 tasks to `AgentSetupTimeoutError`
installing Node inside task containers and 2 to `AgentTimeoutError`, while microagent's static
binary + `--budget` finished all 23 trials with 0 exceptions. (A second pass run in parallel on the
same 4-core host with a pre-fix adapter was invalid: 5/23 vs 4/23 with 9 vs 19 exceptions.)

## Harness faults the benchmarks found

| fault | symptom | fix |
| --- | --- | --- |
| API key sent as a *privileged header* | every provider returned `401`; key was never on the wire | send via `Headers.authorization = .override` + regression test |
| tool timeout ignored `--budget` | 2-min `bash` started at 779/780 s; caller killed task | clamp every tool timeout to remaining budget (floor 5 s) |
| budget did not leave grace margin | final push overran container timeout | Harbor adapter derives budget with grace + margin |
| `.wants_tools` ended loop | two SWE runs failed 13/13 with exit 3 in 87 s | continue loop on `.wants_tools` |

## Method notes

- **Harness vs stack.** Only [Harness costs](#harness-costs) isolate the harness; task tables
  compare stacks unless the model is identical.
- **Counters over clocks.** Startup and streaming gates measure retired instructions or bytes so
  host load cannot move them.
- **Pre-committed stride samples.** SWE-bench (every 40th of 500), TB2 (every 4th of 89), TB4
  (every 3rd of 66), Aider polyglot (every 11th of 225), and DeepSWE (every 9th of 113), sorted by
  name before running.
- **No cherry-picking; exceptions alongside scores.** Repeated runs are pooled and failed setups
  are reported as exceptions, not hidden in a mean.
- **One job at a time.** Parallel benchmark jobs contend for CPU and rate limits.

## Not measured / open

- **Model runs on Terminal-Bench 4.0, Aider polyglot, and DeepSWE.** Plumbing is verified, but full
  model runs need a funded provider key and hours of wall time (plus a GPU host for the 2 GPU tasks
  in TB4).
- **Full 500-instance SWE-bench Verified.** The 13-instance stride sample (~+/-13% SE) is not a
  leaderboard substitute.
- **Other installed CLIs on the task benchmark.** `claude` (rate-limited), `grok` (HTTP 402),
  `codex` (trusted-dir flag required), `crush` (model unavailable), and `kimi` on Harbor (expired
  key / deprecated `kimi-cli` adapter) could not run, so they are omitted rather than scored 0.

## Reproducing

```sh
make memory                                        # ReleaseSmall RSS gate (408 / 536 / 920 kB)
python3 bench/memory_all_features.py               # all opt-in features enabled (1,436 kB)
make instructions CHECK=--check                    # ReleaseFast instruction gate
zig build bench-tools-sweep -Doptimize=ReleaseFast # 1 -> 100B tool & core sweeps
make bench                                         # task benchmark (appends bench/results.jsonl)
make overhead                                      # startup & trivial-request table
make gauntlet                                      # gauntlet usefulness run (appends bench/gauntlet-results.jsonl)
sh bench/harbor.sh tb4                             # Harbor suites (tb4 / polyglot / deepswe)
```

`make bench`, `make overhead`, and `make gauntlet` build `ReleaseSmall` and prepend `zig-out/bin` to
`PATH`. For Harbor runs, see [integrations/harbor/README.md](../integrations/harbor/README.md).
