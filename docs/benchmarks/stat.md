# `stat` Tool — 1 → 100B Scaling Benchmark

![stat 1 to 100B benchmark](../charts/tools/stat.svg)

- **Benchmarked kernel:** `stat.countLines (16B SIMD) + stat.formatStat` — 16-byte SIMD newline counting paired with compact metadata formatting across 1 MiB source buffers.
- **100B elapsed time:** `16.94 s` (`16942.266 ms`)
- **100B steady-state throughput:** `5.90 GB/s`
- **Peak throughput:** `5.90 GB/s` at `100B` bytes
- **Peak resident memory (`VmHWM`):** `3.66 MB` → `3.66 MB` (`3656` → `3660 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.009 | 0.00 | 3,656 kB (3.66 MB) |
| `10` | 10 | 0.001 | 0.02 | 3,660 kB (3.66 MB) |
| `100` | 100 | 0.000 | 0.21 | 3,660 kB (3.66 MB) |
| `1K` | 1,000 | 0.000 | 2.15 | 3,660 kB (3.66 MB) |
| `10K` | 10,000 | 0.002 | 4.31 | 3,660 kB (3.66 MB) |
| `100K` | 100,000 | 0.019 | 5.17 | 3,660 kB (3.66 MB) |
| `1M` | 1,000,000 | 0.178 | 5.63 | 3,660 kB (3.66 MB) |
| `10M` | 10,000,000 | 1.728 | 5.79 | 3,660 kB (3.66 MB) |
| `100M` | 100,000,000 | 17.081 | 5.85 | 3,660 kB (3.66 MB) |
| `1B` | 1,000,000,000 | 170.254 | 5.87 | 3,660 kB (3.66 MB) |
| `10B` | 10,000,000,000 | 1711.030 | 5.84 | 3,660 kB (3.66 MB) |
| `100B` | 100,000,000,000 | 16942.266 | 5.90 | 3,660 kB (3.66 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool stat
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
