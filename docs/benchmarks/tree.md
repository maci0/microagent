# `tree` Tool — 1 → 100B Scaling Benchmark

![tree 1 to 100B benchmark](../charts/tools/tree.svg)

- **Benchmarked kernel:** `tree.formatTreeEntry` — Zero-intermediate-allocation ASCII directory tree entry formatting across 64 KiB output chunks.
- **100B elapsed time:** `16.59 s` (`16585.713 ms`)
- **100B steady-state throughput:** `6.03 GB/s`
- **Peak throughput:** `6.03 GB/s` at `100B` bytes
- **Peak resident memory (`VmHWM`):** `3.61 MB` → `3.69 MB` (`3612` → `3688 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.001 | 0.00 | 3,612 kB (3.61 MB) |
| `10` | 10 | 0.000 | 0.07 | 3,616 kB (3.62 MB) |
| `100` | 100 | 0.000 | 0.75 | 3,616 kB (3.62 MB) |
| `1K` | 1,000 | 0.004 | 0.27 | 3,620 kB (3.62 MB) |
| `10K` | 10,000 | 0.002 | 5.25 | 3,620 kB (3.62 MB) |
| `100K` | 100,000 | 0.104 | 0.96 | 3,656 kB (3.66 MB) |
| `1M` | 1,000,000 | 0.176 | 5.70 | 3,688 kB (3.69 MB) |
| `10M` | 10,000,000 | 1.712 | 5.84 | 3,688 kB (3.69 MB) |
| `100M` | 100,000,000 | 16.740 | 5.97 | 3,688 kB (3.69 MB) |
| `1B` | 1,000,000,000 | 166.873 | 5.99 | 3,688 kB (3.69 MB) |
| `10B` | 10,000,000,000 | 1670.006 | 5.99 | 3,688 kB (3.69 MB) |
| `100B` | 100,000,000,000 | 16585.713 | 6.03 | 3,688 kB (3.69 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool tree
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
