# Per-Tool & Core Engine 1 → 100B Benchmarks

Complete 12-order-of-magnitude (`1` → `100B` bytes, 10x steps) sweep results and charts for every built-in tool and core engine hotpath (`Zig 0.17.1`, `ReleaseFast`, `x86_64` Linux).

## Built-In Tools (28 Tools)

| Tool | 100B Elapsed | 100B Steady-State | Peak Throughput | Flat / Peak `VmHWM` | Chart |
| --- | ---: | ---: | ---: | ---: | --- |
| [`read`](read.md) | 17.97 s | 5.57 GB/s | 6.10 GB/s (100K) | 3.03 MB (3,028 kB) | [`read.svg`](../charts/tools/read.svg) |
| [`write`](write.md) | 409.3 ms | 244.3 GB/s | 443.5 GB/s (100M) | 3.03 MB (3,028 kB) | [`write.svg`](../charts/tools/write.svg) |
| [`edit`](edit.md) | 7.92 s | 12.63 GB/s | 12.63 GB/s (100B) | 3.52 MB → 4.54 MB | [`edit.svg`](../charts/tools/edit.svg) |
| [`multi_edit`](multi_edit.md) | 21.28 s | 4.70 GB/s | 4.76 GB/s (10B) | 3.52 MB → 4.61 MB | [`multi_edit.svg`](../charts/tools/multi_edit.svg) |
| [`todo`](todo.md) | 25.75 s | 3.88 GB/s | 4.01 GB/s (1M) | 3.58 MB (3,576 kB) | [`todo.svg`](../charts/tools/todo.svg) |
| [`search`](search.md) | 581.4 ms | 172.0 GB/s | 360.9 GB/s (100M) | 3.03 MB → 3.04 MB | [`search.svg`](../charts/tools/search.svg) |
| [`ast`](ast.md) | 519.4 ms | 192.5 GB/s | 408.6 GB/s (100M) | 3.03 MB → 3.12 MB | [`ast.svg`](../charts/tools/ast.svg) |
| [`git`](git.md) | 2.50 s | 39.93 GB/s | 93.54 GB/s (1M) | 3.09 MB → 3.12 MB | [`git.svg`](../charts/tools/git.svg) |
| [`bash`](bash.md) | 31.67 s | 3.16 GB/s | 3.25 GB/s (100K) | 3.58 MB (3,584 kB) | [`bash.svg`](../charts/tools/bash.svg) |
| [`outline`](outline.md) | 29.12 s | 3.43 GB/s | 3.56 GB/s (1M) | 3.61 MB → 3.62 MB | [`outline.svg`](../charts/tools/outline.svg) |
| [`fetch`](fetch.md) | 10.77 s (10B) | 0.93 GB/s | 0.94 GB/s (100M) | 3.68 MB → 3.71 MB | [`fetch.svg`](../charts/tools/fetch.svg) |
| [`image`](image.md) | 49.14 s | 2.03 GB/s | 2.05 GB/s (10M) | 3.72 MB → 3.82 MB | [`image.svg`](../charts/tools/image.svg) |
| [`subagent`](subagent.md) | 5.68 s | 17.60 GB/s | 18.42 GB/s (1M) | 3.25 MB → 3.36 MB | [`subagent.svg`](../charts/tools/subagent.svg) |
| [`lsp`](lsp.md) | 23.80 s | 4.20 GB/s | 4.31 GB/s (100K) | 3.72 MB (3,724 kB) | [`lsp.svg`](../charts/tools/lsp.svg) |
| [`glob`](glob.md) | 41.63 s | 2.40 GB/s | 2.48 GB/s (1M) | 3.61 MB (3,612 kB) | [`glob.svg`](../charts/tools/glob.svg) |
| [`tree`](tree.md) | 16.59 s | 6.03 GB/s | 6.03 GB/s (100B) | 3.61 MB → 3.69 MB | [`tree.svg`](../charts/tools/tree.svg) |
| [`read_many`](read_many.md) | 6.33 s | 15.81 GB/s | 15.81 GB/s (100B) | 3.68 MB (3,676 kB) | [`read_many.svg`](../charts/tools/read_many.svg) |
| [`diff`](diff.md) | 13.96 s | 7.16 GB/s | 7.26 GB/s (100M) | 3.62 MB (3,620 kB) | [`diff.svg`](../charts/tools/diff.svg) |
| [`apply_patch`](apply_patch.md) | 8.89 s | 11.24 GB/s | 11.24 GB/s (100B) | 3.71 MB → 3.73 MB | [`apply_patch.svg`](../charts/tools/apply_patch.svg) |
| [`json_edit`](json_edit.md) | 26.74 s | 3.74 GB/s | 3.74 GB/s (100B) | 3.71 MB → 3.71 MB | [`json_edit.svg`](../charts/tools/json_edit.svg) |
| [`memory`](memory.md) | 20.90 s | 4.78 GB/s | 4.84 GB/s (100K) | 3.58 MB (3,580 kB) | [`memory.svg`](../charts/tools/memory.svg) |
| [`bg_process`](bg_process.md) | 7.85 s | 12.73 GB/s | 13.46 GB/s (1M) | 3.52 MB → 3.53 MB | [`bg_process.svg`](../charts/tools/bg_process.svg) |
| [`file_ops`](file_ops.md) | 23.13 s | 4.32 GB/s | 4.55 GB/s (1M) | 3.61 MB (3,612 kB) | [`file_ops.svg`](../charts/tools/file_ops.svg) |
| [`stat`](stat.md) | 16.94 s | 5.90 GB/s | 5.90 GB/s (100B) | 3.66 MB → 3.66 MB | [`stat.svg`](../charts/tools/stat.svg) |
| [`find_symbol`](find_symbol.md) | 28.41 s | 3.52 GB/s | 3.68 GB/s (1M) | 3.72 MB → 3.80 MB | [`find_symbol.svg`](../charts/tools/find_symbol.svg) |
| [`think`](think.md) | 5.22 s | 19.15 GB/s | 20.14 GB/s (1M) | 3.64 MB (3,636 kB) | [`think.svg`](../charts/tools/think.svg) |
| [`http`](http.md) | 6.12 s | 16.35 GB/s | 16.52 GB/s (100M) | 3.64 MB → 3.68 MB | [`http.svg`](../charts/tools/http.svg) |
| [`ask_user`](ask_user.md) | 8.81 s | 11.35 GB/s | 11.95 GB/s (1M) | 3.64 MB (3,636 kB) | [`ask_user.svg`](../charts/tools/ask_user.svg) |
| [**All 28 concurrent** (280B agg)](concurrent-all.md) | 29.46 s | 9.50 GB/s (agg) | 9.50 GB/s (10B / 280B agg) | 11.93 MB → 14.30 MB (28t) | [`concurrent-all.svg`](../charts/tools/concurrent-all.svg) |

## Core Engine Hotpaths (6 Kernels)

See [Core Engine 1 → 100B Benchmarks](core.md) and [`core-100b.svg`](../charts/tools/core-100b.svg).

| Kernel | 100B Elapsed | 100B Steady-State | Peak Throughput | Peak `VmHWM` |
| --- | ---: | ---: | ---: | ---: |
| [`compact`](core.md) | 2.60 s | 38.40 GB/s | 1923.1 GB/s (100K) | 10.26 MB (10,260 kB) |
| [`terminal_safe`](core.md) | 10.25 s | 9.75 GB/s | 25.28 GB/s (10M) | 1.96 MB (1,960 kB) |
| [`write_json_content`](core.md) | 11.68 s | 8.56 GB/s | 18.95 GB/s (10M) | 1.98 MB (1,976 kB) |
| [`terminal_safe_answer`](core.md) | 13.85 s | 7.22 GB/s | 20.68 GB/s (10M) | 1.96 MB (1,956 kB) |
| [`sse_content`](core.md) | 14.75 s | 6.78 GB/s | 6.98 GB/s (1B) | 1.64 MB (1,644 kB) |
| [`sse_tool_args`](core.md) | 74.58 s | 1.34 GB/s | 1.43 GB/s (100K) | 0.96 MB (960 kB) |

## Peak Resident Memory (`ReleaseSmall`, v0.70.0)

Measured via `make memory`, `bench/maxrss.py`, and `bench/memory_all_features.py` (`x86_64` Linux, `Zig 0.17.1`, `ReleaseSmall`):

| Workload | v0.61.0 Peak RSS | v0.62.0 Peak RSS | v0.70.0 Peak RSS |
| --- | ---: | ---: | ---: |
| `--version` | — | 700 kB (0.68 MB) | **556 kB** (0.54 MB) |
| Default (1 frame) | 448 kB (0.44 MB) | 392 kB (0.38 MB) | **424 kB** (0.41 MB) |
| Default (5,000 frames) | 576 kB (0.56 MB) | 520 kB (0.51 MB) | **516 kB** (0.50 MB) |
| Default (50,000 frames) | 960 kB (0.94 MB) | 904 kB (0.88 MB) | **900 kB** (0.88 MB) |
| All features enabled (1 frame) | 1,856 kB (1.81 MB) | 1,652 kB (1.61 MB) | **1,472 kB** (1.44 MB) |
| All features enabled (5,000 frames) | 1,948 kB (1.90 MB) | 1,672 kB (1.63 MB) | **1,472 kB** (1.44 MB) |

> **Note:** The 28-tool `1 → 100B` tables above were captured prior to `v0.70.0`. On `v0.70.0` (`1c833a8`), alternating `1B` measured speedups (`M`) improved `stat` (`170.22 ms` → **`38.19 ms`**, `26.18 GB/s`, `4.46x`), `terminal_safe_answer` (`50.37 ms` → **`25.72 ms`**, `38.88 GB/s`, `1.96x`), `terminal_safe` (`41.14 ms` → **`24.50 ms`**, `40.82 GB/s`, `1.68x`), `write_json_content` (`47.88 ms` → **`38.62 ms`**, `25.90 GB/s`, `1.24x`), `glob` (`438.66 ms` → **`286.94 ms`**, `3.49 GB/s`, `1.53x`), `json_edit` (`-7.5%`, then `-13.6%` / `1.16x`), `memory` (`194.13 ms` → **`182.18 ms`**, `1.07x`), `fetch` (`-3.7%`), and `todo` (`-1.2%`).

## End-to-End Agent Eval (FrontierHarness v1.1.0 on Muse)

See [FrontierHarness Eval v1.1.0: full suite on DeepSeek-V4.1-Flash-1017](frontier-harness-deepseek.md) for the 248-trial run against the 22 leaderboard harnesses for that model.

See [FrontierHarness Eval (v1.1.0) — 10-Harness Evaluation on Muse](frontier-harness-muse.md) for the full 10-harness isolated Docker comparison (`microagent v0.66.0` vs `codex`, `claude-code`, `kimi-code`, `pi`, `grok-build`, `opencode`, `dsh-standard`, `oh-my-pi`, and `mini-swe-agent`) on `meta/muse-ember-1.1:free`.

## Reproduce

```sh
# Sweep all 28 built-in tools (1 -> 100B, 10x steps)
zig build bench-tools-sweep -Doptimize=ReleaseFast

# Sweep a single tool
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool edit

# Regenerate all charts and markdown subfiles from sweep logs
python3 bench/gen_tool_docs.py
```
