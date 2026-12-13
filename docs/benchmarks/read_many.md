# `read_many` Tool — 1 → 100B Scaling Benchmark

![read_many 1 to 100B benchmark](../charts/tools/read_many.svg)

- **Benchmarked kernel:** `read_many.sliceLines` — SIMD-accelerated single-pass 1-based line-range slicing across 1 MiB source buffers.
- **100B elapsed time:** `6.33 s` (`6326.414 ms`)
- **100B steady-state throughput:** `15.81 GB/s`
- **Peak throughput:** `15.81 GB/s` at `100B` bytes
- **Peak resident memory (`VmHWM`):** flat `3.68 MB` (`3676 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.006 | 0.00 | 3,676 kB (3.68 MB) |
| `10` | 10 | 0.000 | 0.08 | 3,676 kB (3.68 MB) |
| `100` | 100 | 0.000 | 0.38 | 3,676 kB (3.68 MB) |
| `1K` | 1,000 | 0.000 | 2.91 | 3,676 kB (3.68 MB) |
| `10K` | 10,000 | 0.001 | 10.38 | 3,676 kB (3.68 MB) |
| `100K` | 100,000 | 0.010 | 9.82 | 3,676 kB (3.68 MB) |
| `1M` | 1,000,000 | 0.092 | 10.82 | 3,676 kB (3.68 MB) |
| `10M` | 10,000,000 | 0.676 | 14.79 | 3,676 kB (3.68 MB) |
| `100M` | 100,000,000 | 6.356 | 15.73 | 3,676 kB (3.68 MB) |
| `1B` | 1,000,000,000 | 63.347 | 15.79 | 3,676 kB (3.68 MB) |
| `10B` | 10,000,000,000 | 639.454 | 15.64 | 3,676 kB (3.68 MB) |
| `100B` | 100,000,000,000 | 6326.414 | 15.81 | 3,676 kB (3.68 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool read_many
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
