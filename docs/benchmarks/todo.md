# `todo` Tool — 1 → 100B Scaling Benchmark

![todo 1 to 100B benchmark](../charts/tools/todo.svg)

- **Benchmarked kernel:** `tool.benchTodo` — JSON todo-list parsing, status validation, and formatted rendering across ~4 KiB payloads.
- **100B elapsed time:** `25.75 s` (`25750.787 ms`)
- **100B steady-state throughput:** `3.88 GB/s`
- **Peak throughput:** `4.01 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** flat `3.58 MB` (`3576 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.002 | 0.00 | 3,576 kB (3.58 MB) |
| `10` | 10 | 0.000 | 0.03 | 3,576 kB (3.58 MB) |
| `100` | 100 | 0.000 | 0.30 | 3,576 kB (3.58 MB) |
| `1K` | 1,000 | 0.002 | 0.64 | 3,576 kB (3.58 MB) |
| `10K` | 10,000 | 0.006 | 1.73 | 3,576 kB (3.58 MB) |
| `100K` | 100,000 | 0.028 | 3.62 | 3,576 kB (3.58 MB) |
| `1M` | 1,000,000 | 0.250 | 4.01 | 3,576 kB (3.58 MB) |
| `10M` | 10,000,000 | 2.571 | 3.89 | 3,576 kB (3.58 MB) |
| `100M` | 100,000,000 | 25.449 | 3.93 | 3,576 kB (3.58 MB) |
| `1B` | 1,000,000,000 | 264.537 | 3.78 | 3,576 kB (3.58 MB) |
| `10B` | 10,000,000,000 | 2607.077 | 3.84 | 3,576 kB (3.58 MB) |
| `100B` | 100,000,000,000 | 25750.787 | 3.88 | 3,576 kB (3.58 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool todo
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
