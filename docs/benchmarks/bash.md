# `bash` Tool — 1 → 10B Scaling Benchmark

![bash 1 to 10B benchmark](../charts/tools/bash.svg)

- **Benchmarked kernel:** `tool.benchBashScan` — Shell command-safety scanner (credential + deny-list matcher) across 4 KiB command buffers.
- **10B elapsed time:** `9.09 s` (`9093.738 ms`)
- **10B steady-state throughput:** `1.10 GB/s`
- **Peak throughput:** `1.15 GB/s` at `100K` bytes
- **Peak resident memory (`VmHWM`):** `3.64 MB` → `3.65 MB` (`3644` → `3648 kB`, O(1) bounded)

## Full 1 → 10B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.014 | 0.00 | 3,644 kB (3.64 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,648 kB (3.65 MB) |
| `100` | 100 | 0.001 | 0.10 | 3,648 kB (3.65 MB) |
| `1K` | 1,000 | 0.002 | 0.66 | 3,648 kB (3.65 MB) |
| `10K` | 10,000 | 0.009 | 1.08 | 3,648 kB (3.65 MB) |
| `100K` | 100,000 | 0.087 | 1.15 | 3,648 kB (3.65 MB) |
| `1M` | 1,000,000 | 0.900 | 1.11 | 3,648 kB (3.65 MB) |
| `10M` | 10,000,000 | 9.254 | 1.08 | 3,648 kB (3.65 MB) |
| `100M` | 100,000,000 | 90.518 | 1.10 | 3,648 kB (3.65 MB) |
| `1B` | 1,000,000,000 | 920.286 | 1.09 | 3,648 kB (3.65 MB) |
| `10B` | 10,000,000,000 | 9093.738 | 1.10 | 3,648 kB (3.65 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool bash --max 10000000000
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
