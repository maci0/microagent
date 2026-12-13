# `memory` Tool — 1 → 100B Scaling Benchmark

![memory 1 to 100B benchmark](../charts/tools/memory.svg)

- **Benchmarked kernel:** `memory.isValidKey + memory.looksLikeSecret` — Memory key validation paired with SIMD secret-pattern scanning across 16 KiB note buffers.
- **100B elapsed time:** `20.90 s` (`20902.460 ms`)
- **100B steady-state throughput:** `4.78 GB/s`
- **Peak throughput:** `4.84 GB/s` at `100K` bytes
- **Peak resident memory (`VmHWM`):** flat `3.58 MB` (`3580 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.003 | 0.00 | 3,580 kB (3.58 MB) |
| `10` | 10 | 0.000 | 0.08 | 3,580 kB (3.58 MB) |
| `100` | 100 | 0.000 | 0.38 | 3,580 kB (3.58 MB) |
| `1K` | 1,000 | 0.000 | 2.82 | 3,580 kB (3.58 MB) |
| `10K` | 10,000 | 0.002 | 4.82 | 3,580 kB (3.58 MB) |
| `100K` | 100,000 | 0.021 | 4.84 | 3,580 kB (3.58 MB) |
| `1M` | 1,000,000 | 0.237 | 4.21 | 3,580 kB (3.58 MB) |
| `10M` | 10,000,000 | 2.090 | 4.78 | 3,580 kB (3.58 MB) |
| `100M` | 100,000,000 | 21.387 | 4.68 | 3,580 kB (3.58 MB) |
| `1B` | 1,000,000,000 | 207.819 | 4.81 | 3,580 kB (3.58 MB) |
| `10B` | 10,000,000,000 | 2092.949 | 4.78 | 3,580 kB (3.58 MB) |
| `100B` | 100,000,000,000 | 20902.460 | 4.78 | 3,580 kB (3.58 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool memory
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
