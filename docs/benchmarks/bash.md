# `bash` Tool — 1 → 100B Scaling Benchmark

![bash 1 to 100B benchmark](../charts/tools/bash.svg)

- **Benchmarked kernel:** `tool.benchBashScan` — Shell command-safety scanner (credential + deny-list matcher) across 4 KiB command buffers.
- **100B elapsed time:** `547.38 s` (`547380.544 ms`)
- **100B steady-state throughput:** `0.18 GB/s`
- **Peak throughput:** `0.36 GB/s` at `10K` bytes
- **Peak resident memory (`VmHWM`):** flat `3.10 MB` (`3096 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.009 | 0.00 | 3,096 kB (3.10 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,096 kB (3.10 MB) |
| `100` | 100 | 0.002 | 0.06 | 3,096 kB (3.10 MB) |
| `1K` | 1,000 | 0.004 | 0.28 | 3,096 kB (3.10 MB) |
| `10K` | 10,000 | 0.028 | 0.36 | 3,096 kB (3.10 MB) |
| `100K` | 100,000 | 0.279 | 0.36 | 3,096 kB (3.10 MB) |
| `1M` | 1,000,000 | 3.117 | 0.32 | 3,096 kB (3.10 MB) |
| `10M` | 10,000,000 | 30.746 | 0.33 | 3,096 kB (3.10 MB) |
| `100M` | 100,000,000 | 332.023 | 0.30 | 3,096 kB (3.10 MB) |
| `1B` | 1,000,000,000 | 4750.010 | 0.21 | 3,096 kB (3.10 MB) |
| `10B` | 10,000,000,000 | 36257.306 | 0.28 | 3,096 kB (3.10 MB) |
| `100B` | 100,000,000,000 | 547380.544 | 0.18 | 3,096 kB (3.10 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool bash
# Or sweep all 14 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
