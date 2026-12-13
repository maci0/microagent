# `outline` Tool — 1 → 100B Scaling Benchmark

![outline 1 to 100B benchmark](../charts/tools/outline.svg)

- **Benchmarked kernel:** `outline.extractOutline` — SIMD-accelerated single-pass Zig symbol outline extraction (cap 60 symbols/chunk) across 16 KiB source buffers.
- **100B elapsed time:** `77.03 s` (`77026.397 ms`)
- **100B steady-state throughput:** `1.30 GB/s`
- **Peak throughput:** `1.30 GB/s` at `10B` bytes
- **Peak resident memory (`VmHWM`):** `3.25 MB` → `3.31 MB` (`3248` → `3312 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.001 | 0.00 | 3,248 kB (3.25 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,312 kB (3.31 MB) |
| `100` | 100 | 0.002 | 0.05 | 3,312 kB (3.31 MB) |
| `1K` | 1,000 | 0.005 | 0.20 | 3,312 kB (3.31 MB) |
| `10K` | 10,000 | 0.019 | 0.52 | 3,312 kB (3.31 MB) |
| `100K` | 100,000 | 0.186 | 0.54 | 3,312 kB (3.31 MB) |
| `1M` | 1,000,000 | 0.989 | 1.01 | 3,312 kB (3.31 MB) |
| `10M` | 10,000,000 | 8.081 | 1.24 | 3,312 kB (3.31 MB) |
| `100M` | 100,000,000 | 91.005 | 1.10 | 3,312 kB (3.31 MB) |
| `1B` | 1,000,000,000 | 773.110 | 1.29 | 3,312 kB (3.31 MB) |
| `10B` | 10,000,000,000 | 7687.166 | 1.30 | 3,312 kB (3.31 MB) |
| `100B` | 100,000,000,000 | 77026.397 | 1.30 | 3,312 kB (3.31 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool outline
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
