# `glob` Tool — 1 → 100B Scaling Benchmark

![glob 1 to 100B benchmark](../charts/tools/glob.svg)

- **Benchmarked kernel:** `glob.matchGlob` — Optimized fast-path recursive ** glob pattern matching across 64 KiB workspace path lists.
- **100B elapsed time:** `69.97 s` (`69965.541 ms`)
- **100B steady-state throughput:** `1.43 GB/s`
- **Peak throughput:** `1.52 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** flat `3.63 MB` (`3632 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.005 | 0.00 | 3,632 kB (3.63 MB) |
| `10` | 10 | 0.000 | 0.02 | 3,632 kB (3.63 MB) |
| `100` | 100 | 0.000 | 0.28 | 3,632 kB (3.63 MB) |
| `1K` | 1,000 | 0.001 | 1.18 | 3,632 kB (3.63 MB) |
| `10K` | 10,000 | 0.007 | 1.34 | 3,632 kB (3.63 MB) |
| `100K` | 100,000 | 0.079 | 1.27 | 3,632 kB (3.63 MB) |
| `1M` | 1,000,000 | 0.657 | 1.52 | 3,632 kB (3.63 MB) |
| `10M` | 10,000,000 | 6.997 | 1.43 | 3,632 kB (3.63 MB) |
| `100M` | 100,000,000 | 69.285 | 1.44 | 3,632 kB (3.63 MB) |
| `1B` | 1,000,000,000 | 693.069 | 1.44 | 3,632 kB (3.63 MB) |
| `10B` | 10,000,000,000 | 7113.194 | 1.41 | 3,632 kB (3.63 MB) |
| `100B` | 100,000,000,000 | 69965.541 | 1.43 | 3,632 kB (3.63 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool glob
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
