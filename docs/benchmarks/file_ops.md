# `file_ops` Tool — 1 → 100B Scaling Benchmark

![file_ops 1 to 100B benchmark](../charts/tools/file_ops.svg)

- **Benchmarked kernel:** `file_ops.validatePath` — Zero-allocation path safety validation (rejecting root, NUL, and traversal) across 64 KiB workspace path lists.
- **100B elapsed time:** `38.62 s` (`38619.001 ms`)
- **100B steady-state throughput:** `2.59 GB/s`
- **Peak throughput:** `2.66 GB/s` at `100K` bytes
- **Peak resident memory (`VmHWM`):** flat `3.57 MB` (`3572 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.001 | 0.00 | 3,572 kB (3.57 MB) |
| `10` | 10 | 0.000 | 0.04 | 3,572 kB (3.57 MB) |
| `100` | 100 | 0.000 | 0.31 | 3,572 kB (3.57 MB) |
| `1K` | 1,000 | 0.001 | 1.53 | 3,572 kB (3.57 MB) |
| `10K` | 10,000 | 0.004 | 2.42 | 3,572 kB (3.57 MB) |
| `100K` | 100,000 | 0.038 | 2.66 | 3,572 kB (3.57 MB) |
| `1M` | 1,000,000 | 0.624 | 1.60 | 3,572 kB (3.57 MB) |
| `10M` | 10,000,000 | 4.526 | 2.21 | 3,572 kB (3.57 MB) |
| `100M` | 100,000,000 | 41.259 | 2.42 | 3,572 kB (3.57 MB) |
| `1B` | 1,000,000,000 | 393.843 | 2.54 | 3,572 kB (3.57 MB) |
| `10B` | 10,000,000,000 | 3845.711 | 2.60 | 3,572 kB (3.57 MB) |
| `100B` | 100,000,000,000 | 38619.001 | 2.59 | 3,572 kB (3.57 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool file_ops
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
