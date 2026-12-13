# `file_ops` Tool — 1 → 100B Scaling Benchmark

![file_ops 1 to 100B benchmark](../charts/tools/file_ops.svg)

- **Benchmarked kernel:** `file_ops.validatePath` — Zero-allocation path safety validation (rejecting root, NUL, and traversal) across 64 KiB workspace path lists.
- **100B elapsed time:** `25.29 s` (`25294.539 ms`)
- **100B steady-state throughput:** `3.95 GB/s`
- **Peak throughput:** `3.95 GB/s` at `100B` bytes
- **Peak resident memory (`VmHWM`):** flat `3.65 MB` (`3648 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.001 | 0.00 | 3,648 kB (3.65 MB) |
| `10` | 10 | 0.001 | 0.02 | 3,648 kB (3.65 MB) |
| `100` | 100 | 0.000 | 0.51 | 3,648 kB (3.65 MB) |
| `1K` | 1,000 | 0.000 | 2.07 | 3,648 kB (3.65 MB) |
| `10K` | 10,000 | 0.003 | 3.29 | 3,648 kB (3.65 MB) |
| `100K` | 100,000 | 0.027 | 3.71 | 3,648 kB (3.65 MB) |
| `1M` | 1,000,000 | 0.290 | 3.45 | 3,648 kB (3.65 MB) |
| `10M` | 10,000,000 | 2.567 | 3.90 | 3,648 kB (3.65 MB) |
| `100M` | 100,000,000 | 29.661 | 3.37 | 3,648 kB (3.65 MB) |
| `1B` | 1,000,000,000 | 253.686 | 3.94 | 3,648 kB (3.65 MB) |
| `10B` | 10,000,000,000 | 2549.919 | 3.92 | 3,648 kB (3.65 MB) |
| `100B` | 100,000,000,000 | 25294.539 | 3.95 | 3,648 kB (3.65 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool file_ops
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
