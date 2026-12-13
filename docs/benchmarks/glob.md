# `glob` Tool — 1 → 100B Scaling Benchmark

![glob 1 to 100B benchmark](../charts/tools/glob.svg)

- **Benchmarked kernel:** `glob.matchGlob` — Optimized fast-path recursive ** glob pattern matching across 64 KiB workspace path lists.
- **100B elapsed time:** `41.63 s` (`41628.046 ms`)
- **100B steady-state throughput:** `2.40 GB/s`
- **Peak throughput:** `2.48 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** flat `3.61 MB` (`3612 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.003 | 0.00 | 3,612 kB (3.61 MB) |
| `10` | 10 | 0.000 | 0.02 | 3,612 kB (3.61 MB) |
| `100` | 100 | 0.000 | 0.47 | 3,612 kB (3.61 MB) |
| `1K` | 1,000 | 0.001 | 1.61 | 3,612 kB (3.61 MB) |
| `10K` | 10,000 | 0.004 | 2.34 | 3,612 kB (3.61 MB) |
| `100K` | 100,000 | 0.041 | 2.44 | 3,612 kB (3.61 MB) |
| `1M` | 1,000,000 | 0.403 | 2.48 | 3,612 kB (3.61 MB) |
| `10M` | 10,000,000 | 4.161 | 2.40 | 3,612 kB (3.61 MB) |
| `100M` | 100,000,000 | 41.541 | 2.41 | 3,612 kB (3.61 MB) |
| `1B` | 1,000,000,000 | 411.529 | 2.43 | 3,612 kB (3.61 MB) |
| `10B` | 10,000,000,000 | 4120.361 | 2.43 | 3,612 kB (3.61 MB) |
| `100B` | 100,000,000,000 | 41628.046 | 2.40 | 3,612 kB (3.61 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool glob
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
