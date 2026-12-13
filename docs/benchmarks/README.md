# Per-Tool & Core Engine 1 → 100B Benchmarks

Complete 12-order-of-magnitude (`1` → `100B` bytes, 10x steps) sweep results and charts for every built-in tool and core engine hotpath (`Zig 0.17.1`, `ReleaseFast`, `x86_64` Linux).

## Built-In Tools (9 Tools)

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
| [**All 9 concurrent** (900B agg)](concurrent-all.md) | 288.48 s | 3.12 GB/s (agg) | 3.15 GB/s (1B / 9B agg) | 5.42 MB → 7.52 MB (9t) | [`concurrent-all.svg`](../charts/tools/concurrent-all.svg) |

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
# Sweep all 9 built-in tools (1 -> 100B, 10x steps)
zig build bench-tools-sweep -Doptimize=ReleaseFast

# Sweep a single tool
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool edit

# Regenerate all charts and markdown subfiles from sweep logs
python3 bench/gen_tool_docs.py
```
