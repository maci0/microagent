# `tree` Tool — 1 → 100B Scaling Benchmark

![tree 1 to 100B benchmark](../charts/tools/tree.svg)

- **Benchmarked kernel:** `tree.formatTreeEntry` — Zero-intermediate-allocation ASCII directory tree entry formatting across 64 KiB output chunks.
- **100B elapsed time:** `77.39 s` (`77388.680 ms`)
- **100B steady-state throughput:** `1.29 GB/s`
- **Peak throughput:** `1.30 GB/s` at `10M` bytes
- **Peak resident memory (`VmHWM`):** `3.52 MB` → `3.58 MB` (`3516` → `3584 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.001 | 0.00 | 3,516 kB (3.52 MB) |
| `10` | 10 | 0.000 | 0.03 | 3,516 kB (3.52 MB) |
| `100` | 100 | 0.000 | 0.36 | 3,516 kB (3.52 MB) |
| `1K` | 1,000 | 0.001 | 0.76 | 3,516 kB (3.52 MB) |
| `10K` | 10,000 | 0.008 | 1.24 | 3,516 kB (3.52 MB) |
| `100K` | 100,000 | 0.179 | 0.56 | 3,552 kB (3.55 MB) |
| `1M` | 1,000,000 | 0.786 | 1.27 | 3,584 kB (3.58 MB) |
| `10M` | 10,000,000 | 7.696 | 1.30 | 3,584 kB (3.58 MB) |
| `100M` | 100,000,000 | 77.728 | 1.29 | 3,584 kB (3.58 MB) |
| `1B` | 1,000,000,000 | 776.918 | 1.29 | 3,584 kB (3.58 MB) |
| `10B` | 10,000,000,000 | 7755.086 | 1.29 | 3,584 kB (3.58 MB) |
| `100B` | 100,000,000,000 | 77388.680 | 1.29 | 3,584 kB (3.58 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool tree
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
