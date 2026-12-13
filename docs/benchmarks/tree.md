# `tree` Tool — 1 → 100B Scaling Benchmark

![tree 1 to 100B benchmark](../charts/tools/tree.svg)

- **Benchmarked kernel:** `tree.formatTreeEntry` — Zero-intermediate-allocation ASCII directory tree entry formatting across 64 KiB output chunks.
- **100B elapsed time:** `43.75 s` (`43749.687 ms`)
- **100B steady-state throughput:** `2.29 GB/s`
- **Peak throughput:** `2.32 GB/s` at `1B` bytes
- **Peak resident memory (`VmHWM`):** `3.64 MB` → `3.72 MB` (`3644` → `3716 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.002 | 0.00 | 3,644 kB (3.64 MB) |
| `10` | 10 | 0.001 | 0.02 | 3,644 kB (3.64 MB) |
| `100` | 100 | 0.001 | 0.15 | 3,644 kB (3.64 MB) |
| `1K` | 1,000 | 0.006 | 0.16 | 3,648 kB (3.65 MB) |
| `10K` | 10,000 | 0.006 | 1.81 | 3,648 kB (3.65 MB) |
| `100K` | 100,000 | 0.130 | 0.77 | 3,684 kB (3.68 MB) |
| `1M` | 1,000,000 | 0.568 | 1.76 | 3,716 kB (3.72 MB) |
| `10M` | 10,000,000 | 4.506 | 2.22 | 3,716 kB (3.72 MB) |
| `100M` | 100,000,000 | 43.276 | 2.31 | 3,716 kB (3.72 MB) |
| `1B` | 1,000,000,000 | 431.422 | 2.32 | 3,716 kB (3.72 MB) |
| `10B` | 10,000,000,000 | 4385.078 | 2.28 | 3,716 kB (3.72 MB) |
| `100B` | 100,000,000,000 | 43749.687 | 2.29 | 3,716 kB (3.72 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool tree
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
