# Performance

What this harness costs, what dominates it, and which levers were pulled and which were not.

Every CPU number here is a counter, not a clock, unless noted otherwise. Retired instructions repeat
to within 0.001% for a fixed binary and input, whereas wall clock moves with frequency scaling and
host load. `bench/instructions.sh --check` enforces this gate; see
[CONTRIBUTING.md](../CONTRIBUTING.md#the-instruction-gate).

## The short version

The harness is not the bottleneck. A run takes 47 s to 720 s, and the harness accounts for under 1%
per turn: ~83,000 instructions before the first byte reaches the provider, and ~2,100 instructions per
streamed content frame. The model and tool subprocesses dominate wall time.

Resident memory is the headline on the shipped `v0.54.0` `ReleaseSmall` build (Zig 0.17.1):

- **408 kB** (0.40 MB, -65% vs 1,176 kB at `v0.42.0`) for a 1-frame loopback run
- **536 kB** (-56% vs 1,224 kB) for 5,000 frames
- **920 kB** (-43% vs 1,612 kB) for 50,000 streamed frames
- **700 kB** (0.68 MB) at `--version`
- **1,436 kB** (1.40 MB) with every opt-in feature enabled simultaneously
  (`bench/memory_all_features.py`: Landlock sandbox, `AGENTS.md`, `SKILL.md`, live MCP server, OTLP
  OpenTelemetry, `--output-schema`, `--output-file`, `deny_commands`, and session log)

Other agent CLIs hold 25 MB to 326 MB at `--version` (36x to 479x larger than microagent's
`--version`, up to 815x larger than its 1-frame footprint, and 17.6x to 232x larger than microagent
with every feature enabled); see [docs/benchmark.md](benchmark.md#memory-footprint).

On CPU (`ReleaseFast`, where instruction counters are stable; `ReleaseSmall` retires ~1.3x as many),
`v0.54.0` retires **4.50 M Ir** for a 5,000-frame loopback run under Valgrind Callgrind (down
**83.3% / 6.0x** from the 27.0 M baseline). Stream content frame parsing is **9.43x** faster
(`14.24 ms -> 1.51 ms` for 20,000 frames), and 1 GB SIMD `terminalSafeAnswer` runs at **22.58 GB/s**
(+56.6% vs 14.42 GB/s). Borrowing plain content directly from validated frames cut per-frame cost
from 3,507 to 2,094 instructions, and indexing tool results as they enter the conversation cut 1 MB
compaction from 23.3 M to 4.5 M instructions.

![Hot-path CPU speedups from v0.42.0 to v0.54.0](charts/optimization-speedups.svg)

![CPU instruction flamegraph for 5,000-frame loopback run](charts/flamegraph-loopback.svg)

## Where the work goes

Measured with `perf stat -e instructions`, median of three runs (cold sample discarded), net of a
baseline binary. The gated rows are the committed `bench/instructions.baseline` snapshot
(Zig 0.17.1, `ReleaseFast`, 2026-12-12), enforced within a 10% tolerance band by
`bench/instructions.sh --check`:

| path | instructions | per unit |
| --- | ---: | --- |
| process start, arg parse (`--version`) | 33,030 | n/a |
| everything before the first request is sent | 82,786 | n/a |
| a streamed content frame (47 B) | n/a | 2,094 |
| a streamed tool-argument frame | n/a | 6,916 |
| compaction of a 1 MB conversation | 4,488,951 | one call |
| building the request body (40 bodies) | 3,026,640 | 75,666 |
| a ranged read of a 512 KB line | 3,746,776 | one call |
| session log share of a run (`ReleaseFast` CLI) | 332,061 | once per run |
| one more turn of the loop (`ReleaseFast` CLI) | 47,552 | no-op tool call |

Against a 284 s review (~20,000 frames), the streaming path is ~10 ms of CPU total. Syscalls: 17 for
`--version`, 109 pre-request, and per turn only one session-log write and one stdout write per chunk.

At 1,000 turns against a loopback stub, total client CPU is 53.1 M instructions with flat peak RSS
(12.6 MB). Marginal turn cost barely moves with conversation size (47,552 instructions at turns
1-100 vs 51,479 at turns 100-1000), and `std.http.Client` reuses one keep-alive TCP/TLS connection
across turns.

## The toolchain

Debug and test builds accept Zig 0.17.1 or newer (`minimum_zig_version` in `build.zig.zon`).
Optimized builds and release targets (`make install`, `make musl`) require exact Zig 0.17.1
(`zig-release-version` in `Makefile` and `build.zig`). `-mcpu=native` moves hot paths by less than
run-to-run noise.

## What was changed, and what it bought

| change | before | after | why |
| --- | --- | --- | --- |
| un-cacheable request bytes | whole tool schema per turn ([details](benchmark.md#un-cacheable-request-bytes)) | **2 B/turn** | tool schemas sat after `messages`, breaking the cacheable prefix every turn |
| constant request prefix | rebuilt per turn | **once per run** | `bodyPrefix` is invariant across turns; avoids re-walking built-in and MCP schemas |
| repeated call `id`/`name` in SSE stream | `dupe` + `free` per frame | **once per call** | providers repeat both on every argument fragment |
| streamed frame parse & borrowing | 7,204 instr -> 3,507 instr | **2,094 instr** | declared shapes + leaky per-frame scratch arena + zero-copy plain content borrowing |
| 5,000-frame loopback CPU (`ReleaseFast`) | 27.0 M Ir | **4.50 M Ir** | SIMD scanners, zero-copy streaming, and hot-path tightening (-83.3% / 6.0x) |
| resident memory (`ReleaseSmall`, 1 / 5k / 50k frames) | 1,176 / 1,224 / 1,612 kB | **408 / 536 / 920 kB** | `.rodata.hot` + `.hot` linker layout, indexed history, `O(1)` streaming |
| compaction of a 1 MB conversation | 23.3 M instr | **4.5 M instr** | index tool results on append; append closing `]` in place instead of copying 400 KB |
| ranged read of a 512 KB line | quadratic (48.0 M instr) | **linear (3.7 M instr)** | eliminated per-8 KB self-copy of accumulated buffer and resumed newline search cursor |
| retry wait past `--budget` | up to 6 min asleep | **refused** | `Retry-After` previously bypassed `--budget` |
| turn arena after ceiling-sized response | 48 MB resident | **4 MB** | bounded arena reset retention |
| MCP startup, 3 servers | 1.513 s | **0.506 s** | spawn all servers before initializing any, overlapping boot latency |
| 4 built-in remote MCP presets at start | 4,607 ms (4 slots) -> 2,820 ms (16 slots) | **0.6 ms** | preset schemas are built-in; connect lazily on first `tools/call` ([tool set](usage.md#tool-set)) |
| 200 x 100 KB skill library | 24.3 MB RSS, 9.3 ms sys | **4.6 MB RSS, 2.0 ms sys** | listing reads only file headers; `skill` tool loads the full body on demand |
| MCP `tools/list` (3 x 1 MB) & `tools/call` (3 x 4 MB) | 12.2 MB / 19.1 MB RSS | **4.5 MB / 12.8 MB RSS** | scratch-arena parse for `tools/list`, streaming clamp at 24 KB cap for `tools/call`, resumed newline scan |
| 3,000-turn run (worker stacks + direct send) | 211.9 M instr, 91.8 MB VmPeak | **177.8 M instr, 46.8 MB VmPeak** | 16 x 1 MB worker stacks instead of 16 MB default; stream prefix + conversation without full-body copy |
| startup & `--version` (`ReleaseSmall`) | 477k instr, 67 syscalls, 86 mmaps | **43k instr, 17 syscalls, 19 mmaps** | dropped unused 256 KB `.tbss` signal stack, zero-copy env map, word-at-a-time `strlen`/`memcpy` (`src/copy.zig`), bucket allocator |
| session store pruning & sandbox path check | 2 walks/sorts; `realpath(".")` per edit | **1 walk/sort; none** | prune once with run's log in place; reuse startup `writable_roots[0]` |
| `stat` newline count (`1B`, `ReleaseFast`, `v0.70.0`) | 170.22 ms (5.88 GB/s) | **38.19 ms (26.18 GB/s)** | `4x16` batched bytewise SSE2 accumulator; eliminates per-16B software `@popCount` (`4.46x`) |
| `chat.zig` SIMD scanners (`1B`, `ReleaseFast`, `v0.70.0`) | 50.37 / 41.14 / 47.88 ms | **25.72 / 24.50 / 38.62 ms** | `4 * simd_len` unroll with combined mask in `firstNonAnswerSafe` (`1.96x`), `firstNonPrintable` (`1.68x`), `firstNonJsonLiteral` (`1.24x`) |
| `glob.CompiledGlob.matches` (`1B`, `ReleaseFast`, `v0.70.0`) | 438.66 ms (2.28 GB/s) | **286.94 ms (3.49 GB/s)** | inline short-slice word comparisons replace out-of-line `std.mem.eql` (`1.53x`) |
| `json_edit` pointer & key match (`1B`, `ReleaseFast`, `v0.70.0`) | 389.04 ms; 326.19 ms | **359.78 ms; 281.77 ms** | inline `decodePointerTokenFast`, single-digit array index fast path (`-7.5%`), inline unescaped `jsonKeyEquals` (`1.16x`) |
| `memory` secret scan (`1B`, `ReleaseFast`, `v0.70.0`) | 194.13 ms | **182.18 ms** | `4x16` unrolled SSE2 `looksLikeSecret` with combined mask (`1.07x`) |
| `fetch` closing-tag scan (`1B`, `ReleaseFast`, `v0.70.0`) | 1,145.22 ms | **1,102.82 ms** | `4x16` unrolled `findClosingTagInline` SIMD scan (`-3.7%`) |
| `todo` JSON scan & status dispatch (`1B`, `ReleaseFast`, `v0.70.0`) | 234.61 ms | **231.82 ms** | native 16B SSE2 `scanPlainAsciiJsonStringBody` and byte switch in `tryFastToolTodo` (`-1.2%`) |
| OTLP idle `--repl` wakeups (2 s, `ReleaseSmall`, `v0.70.1`) | 46 `futex`, 22 errors (10 Hz) | **24 `futex`, 3 errors, 1 `poll`** | Linux `pipe2` self-pipe blocks for full export interval; `hasPending()` skips empty flush worker spawns |
| `bg_process.stop` & spinlocks (`v0.70.1`) | `10 x 5 ms` sleep poll; unbounded spin | **`waitTimeout(50 ms)`; 64-spin + yield** | event-driven exit notification from `drainSlot`; bounded `SpinLock.lock` / `lockTools` avoid 100% `C0` burn |
| `stream.zig` compact tool-call & frame dispatch (`1B`, `v0.72.0`) | 753.42 ms; 116.63 ms | **671.29 ms (-10.9%); 114.27 ms (-2.0%)** | `noinline applyCompactToolCallOrSlow`, inline `<= 16 B` prefix copy, fast-path `\"`/`\\`/`\n` escapes (`1.12x`) |
| `image.encode16Sse2` (`1B`, `-mcpu=baseline`, `v0.72.0`) | 544.34 ms (1.84 GB/s) | **487.73 ms (2.05 GB/s)** | `u64` pair packing emits `bswap64` instead of 10 port-5 shuffle/unpack/pack ops (`-10.4%` / `1.12x`) |
| `fetch.stripHtmlToText` (`1B`, `-mcpu=baseline`, `v0.72.0`) | 1,137.97 ms (0.88 GB/s) | **1,063.85 ms (0.94 GB/s)** | `noinline findClosingTagSlow`, 576 B SoA tag table, direct `html[pos + 1] == '>'`, decoupled `&` fast branch (`-6.5%` / `1.07x`) |
| `glob.matchGlob` (`1B`, `-mcpu=baseline`, `v0.72.0`) | 278.16 ms (3.60 GB/s) | **232.05 ms (4.31 GB/s)** | inline `compile` / `CompiledGlob.matches` avoids 40 B sret copy; `endsWithFast` before `startsWithFast` (`-16.6%` / `1.20x`) |
| `json_edit` whitespace, string, pointer (`1B`, `-mcpu=baseline`, `v0.72.0`) | 249.43 ms (4.01 GB/s) | **225.65 ms (4.43 GB/s)** | `noinline` cold `skipWsLong`, string fast path in `validateJsonValue`, scalar `'/'` scan in `findPointerStart` (`-9.5%` / `1.11x`) |
| `outline` language dispatch & Zig match (`1B`, `-mcpu=baseline`, `v0.72.0`) | 344.68 ms (2.90 GB/s) | **328.31 ms (3.05 GB/s)** | `noinline extractOutlineLang` cuts cross-language spills; `readInt` for `"pub "`, `"const "`, `"test \""` (`-4.7%` / `1.05x`) |

The single highest-value win is not CPU at all: moving tool schemas before `messages` eliminated
repeated un-cacheable prefill every turn, which no local instruction counter or `cached_tokens`
report catches.

## What was tried and not kept

Kept out on the numbers:

- **A hand-rolled SSE JSON scanner.** 8.8x fewer instructions (~0.56 us/frame, 0.005% of a 284 s
  run) in exchange for 120 lines of hand-rolled JSON scanning on untrusted model output.
- **A word-at-a-time escape scan.** Only 0.4% faster on a 1 MB write because copying into the
  writer dominates. (The multi-byte offset fuzz tests written for it were kept.)
- **Parallel mutating tool calls.** Read-only batches (`read`, `search`, `git`, `ast`, `skill`)
  run in parallel as of `v0.54.0`, while mutating tools (`bash`, `write`, `edit`, `multi_edit`)
  stay sequential so overlapping edits and shell commands cannot race.
- **Stack fallback buffer in front of the per-frame arena.** Saved 1.8% instructions on a 20,000-frame
  stream (`107.9 M` vs `109.9 M`) with CPU time in the noise; not worth an extra allocator layer.
- **Quote-hopping vectorized `reportsError`.** Cost 4.5% *more* instructions on 20,000 frames
  (`114.7 M` vs `109.8 M`) because a 47-byte frame holds ~10 quotes.
- **`ReleaseFast` release assets.** `ReleaseSmall` holds 28%-41% less resident memory
  ([build modes](benchmark.md#memory-footprint)) and pages in half the binary at startup for ~1.3x
  more instructions, which is under 1% of a turn.
- **Skipping the system CA store rescan.** Parsing 121 system certificates takes 5.9 M instructions
  (0.7 ms CPU) once per HTTPS run with no peak-memory cost; there is no cheaper trust source.
- **256-byte `compact_unescape_lut` in `stream.applyCompactToolCall` (`v0.70.0`).** Replaced the
  8-way escape switch and regressed alternating `1B` `sse_tool_args` across all 3 pairs
  (`718.22 / 759.31 / 723.53 ms` -> `737.87 / 780.47 / 758.31 ms`, **+3.4% slower**); reverted.
- **Little-endian bit-extract in `image.encode16Sse2` (`v0.70.0`).** Avoided the SSE2 byte-swap
  but added shifts, masks, and XMM register pressure, regressing alternating `1B` `image`
  (`494.67 / 496.15 ms` -> `524.71 / 527.84 ms`, **+6.2% slower**); reverted.
- **Pointer-indirected `CallDeltaArgs` in `stream.applyCallDeltaIdx` (`v0.72.0`).** Shrunk the
  call signature to 4 GPRs, but broke inlining/tail-call layout and regressed alternating `1B`
  `sse_tool_args` (`671.29 ms` -> `685.34 ms`, **+2.1%**) and `sse_content` (`114.27 ms` ->
  `147.44 ms`, **+29.0%**); reverted.
- **Labeled-switch `.lt` jump in `fetch.stripHtmlToText` (`v0.72.0`).** Avoided outer-loop
  re-dispatch in source, but regressed alternating `1B` `fetch` (`1,017.86 ms` -> `1,064.08 ms`,
  **+4.5%**); reverted.
- **1x16B loop replacing 2x-unrolled SSE2 in `find_symbol.Needle.indexOfPosCountLines` (`v0.72.0`).**
  Removed XMM stack reloads, but lost ILP and regressed alternating `1B` `find_symbol`
  (`283.80 ms` -> `359.05 ms`, **+26.5%**); reverted.

## Power and wakeup efficiency

Idle and background wakeups were audited on Linux `6.18.65` x86_64 (`ReleaseSmall`, Zig `0.17.1`,
2-vCPU KVM guest):

- **Sensor inventory:** `strace`, `valgrind`, and `pidstat` are available. Hardware power rails
  and residency counters (`intel-rapl*`, `BAT*`, `cpuidle`, `cpufreq`, `hwmon`, `turbostat`,
  `cpupower`, `powertop`, `perf`, `bpftrace`, `trace-cmd`) are **N/A** inside the KVM guest, so
  acceptance used direct syscall and timer-wakeup counts (`strace -f -c`) rather than estimated
  watts. Direct RAPL, `C6+` / `PC6–PC10`, S0ix, and battery-drain measurements require bare-metal
  hardware.
- **Eliminated idle wakeup storm (`v0.70.1`):** `otel.Telemetry.tick` previously polled
  `net.interrupt_signal` every `100 ms` (10 Hz / 600 wakeups per minute). On Linux it now blocks in
  one `poll()` on a non-blocking `CLOEXEC` `pipe2` self-pipe woken by `tool.onInterrupt` (via
  async-signal-safe `write(2)`) and `Telemetry.finish`. Measured idle scaling with
  `OTEL_EXPORTER_OTLP_ENDPOINT` set (`--repl`):

| Workload (`ReleaseSmall`, `strace -f -c`) | `futex` calls | `futex` errors | `poll` calls | `pipe2` calls | Total syscalls |
| --- | ---: | ---: | ---: | ---: | ---: |
| `--version` (OTLP off, before & after) | 0 | 0 | 0 | 0 | **15** |
| Before: 2 s idle `--repl` + OTLP | 46 | **22** (10 Hz) | 0 | 0 | 165 |
| After: 2 s idle `--repl` + OTLP | **24** (-47.8%) | **3** (-86.4%) | **1** | **1** | **150** (-9.1%) |
| After: 5 s idle `--repl` + OTLP (2.5x longer) | **27** (flat) | **4** (flat) | **1** (flat) | **1** (flat) | **153** (flat) |

- **Empty export and stop waits (`v0.70.1`):** `Telemetry.flush` checks `hasPending()` under
  mutex before spawning `net.withDeadline`, avoiding empty-interval worker threads and buffer
  allocations. `bg_process.stop` uses a single `Io.Event.waitTimeout(50 ms)` signaled by
  `drainSlot` instead of `10 x 5 ms` sleep polls. `bg_process.SpinLock.lock` and `mcp.lockTools`
  yield after 64 `spinLoopHint()` iterations so a preempted lock holder cannot cause unbounded
  `C0` spin burn.
- **Storage & already event-driven paths:** `syncDir` in `src/session.zig` and `src/main.zig` is
  gated behind `net.syncWritesEnabled()` (`fsync = false` default). `hooks.zig` and `subagent.zig`
  use `Io.Event.waitTimeout`, and plain-HTTP streaming in `main.zig` uses `net.pollReadable`.

## Four classes a profiler cannot see

| class | why a profiler misses it | example |
| --- | --- | --- |
| wire bytes | no local instruction is spent on them | whole tool schema re-read every turn |
| waiting | the cost is sleep, not CPU | 6-minute 429 sleep inside `--budget`; serial MCP server boots |
| resident memory | instruction counts do not carry it | 48 MB retained after one large response |
| fallback paths | the primary path works | `date +%s` standing in for a monotonic clock |

## Open, and deliberately

`conversation_soft_limit` (400 KB) is the one knob whose trade-off requires a live provider to
measure: uncached prefill does not depend on it, only the cached prompt size paid per turn (see
[Prompt cache](benchmark.md#prompt-cache)).

## Conversation storage

Each tool result is escaped directly into the message array while `ToolIndex` records its escaped
span and decoded byte length (offsets survive buffer growth). Compaction replaces the oldest large
results first, then smaller results if still over budget, shifting retained bytes forward and
updating surviving spans. The marker reports decoded bytes while the budget counts bytes removed
from the request.

The parsed-message implementation remains as the fuzz-test reference. REPL and ACP sessions retain
assistant answers; one-shot runs omit them unless a follow-up (such as a post-edit verification
turn) is possible.

## Linux code layout

For Linux `x86_64` `ReleaseSmall`, `build.zig` enables function/data sections and links with
`src/linux-x86_64.ld` to pack startup and streaming hot paths into `.hot` / `.rodata.hot`. LLD
leaves unmatched sections in their usual places, and the checked-in profile needs neither a live
provider nor a local profiler at build time.

To refresh after a compiler or large source change: build without the linker script, relink the
object with LLD `-Map`, trace 1-frame, 1,200-frame and 5,000-frame loopback runs under Valgrind
Lackey (`--trace-superblocks=yes --trace-mem=yes`), map each `SB` address to its input text
section and each load to its `.rodata` section in first-use order (shortest trace first; generic
section names contain spaces, so match the whole name; replace `[` / `]` with `?` for LLD
globbing), and re-verify `make memory` and the CLI test suite.

## Are these fixes still guarded?

Each performance fix is pinned by a unit test, fuzz test, or instruction-gate row (verified by
temporarily defeating the fix and confirming the test/gate fails, not merely fails to compile):

| fix | guard |
| --- | --- |
| constant request fields ahead of `messages` | `one request body is the previous one`, `the tool schema sits inside the cacheable prefix` |
| request prefix built once per run | structural (`runTurn` takes prebuilt prefix) |
| unchanged call `id`/`name` copied once | `a repeated call id and name are copied once, not once a fragment` |
| declared frame shapes & streaming cost | `bench/instructions.sh --check` (`stream content frame` row) |
| linear ranged-read (no self-copy, resumed cursor) | `bench/instructions.sh --check` (`ranged read` row; defeating self-copy jumps 6.4x and exits 1) |
| retry waits inside `--budget` | `a wait the budget cannot cover` |
| bounded turn-arena retention | `a turn that outgrows the retained size` |
| session pruning & retention window | `a log in a subdirectory is pruned`, `a run's own log is counted by the retention window, not left past it` |
| escaper correctness | `a fuzzed byte string leaves a JSON string that reads back as itself` |
| parallel MCP startup & lazy preset connect | `every server is started before any of them is asked to initialize` |
| skill header-only listing | `a large skill is listed from its head, and loads whole` |
| MCP scratch-arena parse & capped result build | `a tools/list answer is parsed in a scratch arena and its buffer is handed back`, `a tools/call answer is built up to the result cap, not whole` |

## Reproducing any of this

```sh
make instructions CHECK=--check                    # gated ReleaseFast instruction table
make memory                                        # ReleaseSmall loopback RSS gate (v0.70.1: 516 / 644 / 1028 kB)
python3 bench/memory_all_features.py               # all opt-in features enabled simultaneously (v0.70.0: 1,472 kB)
zig build bench-tools-sweep -Doptimize=ReleaseFast # 1 -> 100B per-tool & core sweeps
make overhead                                      # startup and first-request cost per harness
zig build test -Dtest-filter="a long run keeps the conversation bounded"
```

Methodology notes: use `perf stat --no-inherit -e instructions` whenever a benchmark spawns
subprocesses (such as fake MCP servers) so child CPU is excluded. For small processes, measure peak
RSS with `bench/maxrss.py` (ptrace `PTRACE_O_TRACEEXIT` reading `/proc/<pid>/status` `VmHWM`) rather
than `getrusage`'s `ru_maxrss`, which can over-report small binaries on Linux.
