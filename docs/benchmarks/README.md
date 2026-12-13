# Per-Tool & Core Engine 1 → 100B Benchmarks

Complete 12-order-of-magnitude (`1` → `100B` bytes, 10x steps) sweep results and charts for every built-in tool and core engine hotpath (`Zig 0.17.1`, `ReleaseFast`, `x86_64` Linux).

## Built-In Tools (28 Tools)

| Tool | 100B Elapsed | 100B Steady-State | Peak Throughput | Flat / Peak `VmHWM` | Chart |
| --- | ---: | ---: | ---: | ---: | --- |
| [`read`](read.md) | 17.97 s | 5.57 GB/s | 6.10 GB/s (100K) | 3.03 MB (3,028 kB) | [`read.svg`](../charts/tools/read.svg) |
| [`write`](write.md) | 409.3 ms | 244.3 GB/s | 443.5 GB/s (100M) | 3.03 MB (3,028 kB) | [`write.svg`](../charts/tools/write.svg) |
| [`edit`](edit.md) | 15.60 s | 6.41 GB/s | 6.41 GB/s (100B) | 3.10 MB → 4.12 MB | [`edit.svg`](../charts/tools/edit.svg) |
| [`multi_edit`](multi_edit.md) | 84.96 s | 1.18 GB/s | 2.30 GB/s (10M) | 3.10 MB → 4.12 MB | [`multi_edit.svg`](../charts/tools/multi_edit.svg) |
| [`todo`](todo.md) | 416.99 s | 0.24 GB/s | 0.46 GB/s (100K) | 3.09 MB → 3.10 MB | [`todo.svg`](../charts/tools/todo.svg) |
| [`search`](search.md) | 581.4 ms | 172.0 GB/s | 360.9 GB/s (100M) | 3.03 MB → 3.04 MB | [`search.svg`](../charts/tools/search.svg) |
| [`ast`](ast.md) | 519.4 ms | 192.5 GB/s | 408.6 GB/s (100M) | 3.03 MB → 3.12 MB | [`ast.svg`](../charts/tools/ast.svg) |
| [`git`](git.md) | 2.50 s | 39.93 GB/s | 93.54 GB/s (1M) | 3.09 MB → 3.12 MB | [`git.svg`](../charts/tools/git.svg) |
| [`bash`](bash.md) | 547.38 s | 0.18 GB/s | 0.36 GB/s (10K) | 3.10 MB (3,096 kB) | [`bash.svg`](../charts/tools/bash.svg) |
| [`outline`](outline.md) | 77.03 s | 1.30 GB/s | 1.30 GB/s (10B) | 3.25 MB → 3.31 MB | [`outline.svg`](../charts/tools/outline.svg) |
| [`fetch`](fetch.md) | 141.67 s | 0.71 GB/s | 0.74 GB/s (10M) | 3.31 MB → 3.41 MB | [`fetch.svg`](../charts/tools/fetch.svg) |
| [`image`](image.md) | 97.53 s | 1.03 GB/s | 1.05 GB/s (100M) | 3.24 MB → 3.42 MB | [`image.svg`](../charts/tools/image.svg) |
| [`subagent`](subagent.md) | 5.68 s | 17.60 GB/s | 18.42 GB/s (1M) | 3.25 MB → 3.36 MB | [`subagent.svg`](../charts/tools/subagent.svg) |
| [`lsp`](lsp.md) | 123.23 s | 0.81 GB/s | 0.85 GB/s (100K) | 3.31 MB → 3.38 MB | [`lsp.svg`](../charts/tools/lsp.svg) |
| [`glob`](glob.md) | 69.97 s | 1.43 GB/s | 1.52 GB/s (1M) | 3.63 MB (3,632 kB) | [`glob.svg`](../charts/tools/glob.svg) |
| [`tree`](tree.md) | 77.39 s | 1.29 GB/s | 1.30 GB/s (10M) | 3.52 MB → 3.58 MB | [`tree.svg`](../charts/tools/tree.svg) |
| [`read_many`](read_many.md) | 28.00 s | 3.57 GB/s | 3.69 GB/s (1M) | 3.52 MB (3,524 kB) | [`read_many.svg`](../charts/tools/read_many.svg) |
| [`diff`](diff.md) | 51.71 s | 1.93 GB/s | 1.96 GB/s (10M) | 3.58 MB (3,576 kB) | [`diff.svg`](../charts/tools/diff.svg) |
| [`apply_patch`](apply_patch.md) | 96.92 s | 1.03 GB/s | 1.04 GB/s (100M) | 3.59 MB → 3.60 MB | [`apply_patch.svg`](../charts/tools/apply_patch.svg) |
| [`json_edit`](json_edit.md) | 16.16 s (1B) | 0.06 GB/s | 0.06 GB/s (100K) | 3.65 MB → 3.69 MB | [`json_edit.svg`](../charts/tools/json_edit.svg) |
| [`memory`](memory.md) | 20.90 s | 4.78 GB/s | 4.84 GB/s (100K) | 3.58 MB (3,580 kB) | [`memory.svg`](../charts/tools/memory.svg) |
| [`bg_process`](bg_process.md) | 7.85 s | 12.73 GB/s | 13.46 GB/s (1M) | 3.52 MB → 3.53 MB | [`bg_process.svg`](../charts/tools/bg_process.svg) |
| [`file_ops`](file_ops.md) | 38.62 s | 2.59 GB/s | 2.66 GB/s (100K) | 3.57 MB (3,572 kB) | [`file_ops.svg`](../charts/tools/file_ops.svg) |
| [`stat`](stat.md) | 17.03 s | 5.87 GB/s | 5.87 GB/s (100B) | 3.57 MB (3,572 kB) | [`stat.svg`](../charts/tools/stat.svg) |
| [`find_symbol`](find_symbol.md) | 11.93 s (10B) | 0.84 GB/s | 0.86 GB/s (1M) | 3.57 MB → 3.57 MB | [`find_symbol.svg`](../charts/tools/find_symbol.svg) |
| [`think`](think.md) | 5.22 s | 19.15 GB/s | 20.14 GB/s (1M) | 3.64 MB (3,636 kB) | [`think.svg`](../charts/tools/think.svg) |
| [`http`](http.md) | 6.12 s | 16.35 GB/s | 16.52 GB/s (100M) | 3.64 MB → 3.68 MB | [`http.svg`](../charts/tools/http.svg) |
| [`ask_user`](ask_user.md) | 8.81 s | 11.35 GB/s | 11.95 GB/s (1M) | 3.64 MB (3,636 kB) | [`ask_user.svg`](../charts/tools/ask_user.svg) |
| [**All 28 concurrent** (28B agg)](concurrent-all.md) | 24.25 s | 1.15 GB/s (agg) | 1.19 GB/s (10M / 280M agg) | 12.09 MB → 14.49 MB (28t) | [`concurrent-all.svg`](../charts/tools/concurrent-all.svg) |

## Core Engine Hotpaths (6 Kernels)

See [Core Engine 1 → 100B Benchmarks](core.md) and [`core-100b.svg`](../charts/tools/core-100b.svg).

| Kernel | 100B Elapsed | 100B Steady-State | Peak Throughput | Peak `VmHWM` |
| --- | ---: | ---: | ---: | ---: |
| [`compact`](core.md) | 2.60 s | 38.40 GB/s | 1923.1 GB/s (100K) | 10.26 MB (10,260 kB) |
| [`terminal_safe`](core.md) | 10.25 s | 9.75 GB/s | 25.28 GB/s (10M) | 1.96 MB (1,960 kB) |
| [`write_json_content`](core.md) | 11.68 s | 8.56 GB/s | 18.95 GB/s (10M) | 1.98 MB (1,976 kB) |
| [`terminal_safe_answer`](core.md) | 13.85 s | 7.22 GB/s | 20.68 GB/s (10M) | 1.96 MB (1,956 kB) |
| [`sse_content`](core.md) | 175.82 s | 0.57 GB/s | 1.29 GB/s (10K) | 1.64 MB (1,636 kB) |
| [`sse_tool_args`](core.md) | 352.34 s | 0.28 GB/s | 0.50 GB/s (100K) | 0.95 MB (952 kB) |

## Reproduce

```sh
# Sweep all 28 built-in tools (1 -> 100B, 10x steps)
zig build bench-tools-sweep -Doptimize=ReleaseFast

# Sweep a single tool
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool edit

# Regenerate all charts and markdown subfiles from sweep logs
python3 bench/gen_tool_docs.py
```
