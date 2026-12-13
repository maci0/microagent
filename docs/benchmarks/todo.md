# `todo` Tool — 1 → 100B Scaling Benchmark

![todo 1 to 100B benchmark](../charts/tools/todo.svg)

- **Benchmarked kernel:** `tool.benchTodo` — JSON todo-list parsing, status validation, and formatted rendering across ~4 KiB payloads.
- **100B elapsed time:** `416.99 s` (`416993.738 ms`)
- **100B steady-state throughput:** `0.24 GB/s`
- **Peak throughput:** `0.46 GB/s` at `100K` bytes
- **Peak resident memory (`VmHWM`):** `3.09 MB` → `3.10 MB` (`3092` → `3096 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.006 | 0.00 | 3,092 kB (3.09 MB) |
| `10` | 10 | 0.001 | 0.02 | 3,096 kB (3.10 MB) |
| `100` | 100 | 0.001 | 0.14 | 3,096 kB (3.10 MB) |
| `1K` | 1,000 | 0.004 | 0.27 | 3,096 kB (3.10 MB) |
| `10K` | 10,000 | 0.025 | 0.40 | 3,096 kB (3.10 MB) |
| `100K` | 100,000 | 0.216 | 0.46 | 3,096 kB (3.10 MB) |
| `1M` | 1,000,000 | 5.439 | 0.18 | 3,096 kB (3.10 MB) |
| `10M` | 10,000,000 | 43.053 | 0.23 | 3,096 kB (3.10 MB) |
| `100M` | 100,000,000 | 461.842 | 0.22 | 3,096 kB (3.10 MB) |
| `1B` | 1,000,000,000 | 4175.204 | 0.24 | 3,096 kB (3.10 MB) |
| `10B` | 10,000,000,000 | 25662.421 | 0.39 | 3,096 kB (3.10 MB) |
| `100B` | 100,000,000,000 | 416993.738 | 0.24 | 3,096 kB (3.10 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool todo
# Or sweep all 14 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
