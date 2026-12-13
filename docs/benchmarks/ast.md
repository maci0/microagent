# `ast` Tool — 1 → 100B Scaling Benchmark

![ast 1 to 100B benchmark](../charts/tools/ast.svg)

- **Benchmarked kernel:** `tool.benchWriteCheck + tool.benchCaptureResult` — Credential path guard plus bounded AST capture-result truncation across 1 MiB chunks.
- **100B elapsed time:** `519.4 ms` (`519.398 ms`)
- **100B steady-state throughput:** `192.5 GB/s`
- **Peak throughput:** `408.6 GB/s` at `100M` bytes
- **Peak resident memory (`VmHWM`):** `3.03 MB` → `3.12 MB` (`3028` → `3120 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.003 | 0.00 | 3,028 kB (3.03 MB) |
| `10` | 10 | 0.002 | 0.01 | 3,028 kB (3.03 MB) |
| `100` | 100 | 0.001 | 0.07 | 3,028 kB (3.03 MB) |
| `1K` | 1,000 | 0.001 | 0.79 | 3,028 kB (3.03 MB) |
| `10K` | 10,000 | 0.001 | 8.02 | 3,028 kB (3.03 MB) |
| `100K` | 100,000 | 0.035 | 2.83 | 3,120 kB (3.12 MB) |
| `1M` | 1,000,000 | 0.003 | 305.53 | 3,120 kB (3.12 MB) |
| `10M` | 10,000,000 | 4.073 | 2.46 | 3,120 kB (3.12 MB) |
| `100M` | 100,000,000 | 0.245 | 408.63 | 3,120 kB (3.12 MB) |
| `1B` | 1,000,000,000 | 2.483 | 402.79 | 3,120 kB (3.12 MB) |
| `10B` | 10,000,000,000 | 53.946 | 185.37 | 3,120 kB (3.12 MB) |
| `100B` | 100,000,000,000 | 519.398 | 192.53 | 3,120 kB (3.12 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool ast
# Or sweep all 14 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
