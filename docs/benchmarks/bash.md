# `bash` Tool — 1 → 100B Scaling Benchmark

![bash 1 to 100B benchmark](../charts/tools/bash.svg)

- **Benchmarked kernel:** `tool.benchBashScan` — Shell command-safety scanner (credential + deny-list matcher) across 4 KiB command buffers.
- **100B elapsed time:** `31.67 s` (`31671.536 ms`)
- **100B steady-state throughput:** `3.16 GB/s`
- **Peak throughput:** `3.25 GB/s` at `100K` bytes
- **Peak resident memory (`VmHWM`):** flat `3.58 MB` (`3584 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.008 | 0.00 | 3,584 kB (3.58 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,584 kB (3.58 MB) |
| `100` | 100 | 0.001 | 0.08 | 3,584 kB (3.58 MB) |
| `1K` | 1,000 | 0.001 | 0.87 | 3,584 kB (3.58 MB) |
| `10K` | 10,000 | 0.004 | 2.29 | 3,584 kB (3.58 MB) |
| `100K` | 100,000 | 0.031 | 3.25 | 3,584 kB (3.58 MB) |
| `1M` | 1,000,000 | 0.333 | 3.00 | 3,584 kB (3.58 MB) |
| `10M` | 10,000,000 | 3.120 | 3.21 | 3,584 kB (3.58 MB) |
| `100M` | 100,000,000 | 32.083 | 3.12 | 3,584 kB (3.58 MB) |
| `1B` | 1,000,000,000 | 309.793 | 3.23 | 3,584 kB (3.58 MB) |
| `10B` | 10,000,000,000 | 3123.885 | 3.20 | 3,584 kB (3.58 MB) |
| `100B` | 100,000,000,000 | 31671.536 | 3.16 | 3,584 kB (3.58 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool bash
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
