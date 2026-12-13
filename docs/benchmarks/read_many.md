# `read_many` Tool — 1 → 100B Scaling Benchmark

![read_many 1 to 100B benchmark](../charts/tools/read_many.svg)

- **Benchmarked kernel:** `read_many.sliceLines` — SIMD-accelerated single-pass 1-based line-range slicing across 1 MiB source buffers.
- **100B elapsed time:** `28.00 s` (`27998.249 ms`)
- **100B steady-state throughput:** `3.57 GB/s`
- **Peak throughput:** `3.69 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** flat `3.52 MB` (`3524 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.000 | 0.00 | 3,524 kB (3.52 MB) |
| `10` | 10 | 0.000 | 0.11 | 3,524 kB (3.52 MB) |
| `100` | 100 | 0.000 | 0.62 | 3,524 kB (3.52 MB) |
| `1K` | 1,000 | 0.000 | 2.08 | 3,524 kB (3.52 MB) |
| `10K` | 10,000 | 0.003 | 3.08 | 3,524 kB (3.52 MB) |
| `100K` | 100,000 | 0.034 | 2.97 | 3,524 kB (3.52 MB) |
| `1M` | 1,000,000 | 0.271 | 3.69 | 3,524 kB (3.52 MB) |
| `10M` | 10,000,000 | 2.833 | 3.53 | 3,524 kB (3.52 MB) |
| `100M` | 100,000,000 | 28.126 | 3.56 | 3,524 kB (3.52 MB) |
| `1B` | 1,000,000,000 | 280.303 | 3.57 | 3,524 kB (3.52 MB) |
| `10B` | 10,000,000,000 | 2788.124 | 3.59 | 3,524 kB (3.52 MB) |
| `100B` | 100,000,000,000 | 27998.249 | 3.57 | 3,524 kB (3.52 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool read_many
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
