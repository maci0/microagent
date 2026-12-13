# `stat` Tool — 1 → 100B Scaling Benchmark

![stat 1 to 100B benchmark](../charts/tools/stat.svg)

- **Benchmarked kernel:** `stat.countLines (16B SIMD) + stat.formatStat` — 16-byte SIMD newline counting paired with compact metadata formatting across 1 MiB source buffers.
- **100B elapsed time:** `17.03 s` (`17027.216 ms`)
- **100B steady-state throughput:** `5.87 GB/s`
- **Peak throughput:** `5.87 GB/s` at `100B` bytes
- **Peak resident memory (`VmHWM`):** flat `3.57 MB` (`3572 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.003 | 0.00 | 3,572 kB (3.57 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,572 kB (3.57 MB) |
| `100` | 100 | 0.001 | 0.13 | 3,572 kB (3.57 MB) |
| `1K` | 1,000 | 0.001 | 1.02 | 3,572 kB (3.57 MB) |
| `10K` | 10,000 | 0.003 | 2.86 | 3,572 kB (3.57 MB) |
| `100K` | 100,000 | 0.029 | 3.45 | 3,572 kB (3.57 MB) |
| `1M` | 1,000,000 | 0.324 | 3.09 | 3,572 kB (3.57 MB) |
| `10M` | 10,000,000 | 2.881 | 3.47 | 3,572 kB (3.57 MB) |
| `100M` | 100,000,000 | 26.475 | 3.78 | 3,572 kB (3.57 MB) |
| `1B` | 1,000,000,000 | 174.952 | 5.72 | 3,572 kB (3.57 MB) |
| `10B` | 10,000,000,000 | 2080.101 | 4.81 | 3,572 kB (3.57 MB) |
| `100B` | 100,000,000,000 | 17027.216 | 5.87 | 3,572 kB (3.57 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool stat
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
