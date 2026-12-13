# `file_ops` Tool — 1 → 100B Scaling Benchmark

![file_ops 1 to 100B benchmark](../charts/tools/file_ops.svg)

- **Benchmarked kernel:** `file_ops.validatePath` — Zero-allocation path safety validation (rejecting root, NUL, and traversal) across 64 KiB workspace path lists.
- **100B elapsed time:** `23.13 s` (`23128.256 ms`)
- **100B steady-state throughput:** `4.32 GB/s`
- **Peak throughput:** `4.55 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** flat `3.61 MB` (`3612 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.001 | 0.00 | 3,612 kB (3.61 MB) |
| `10` | 10 | 0.000 | 0.08 | 3,612 kB (3.61 MB) |
| `100` | 100 | 0.000 | 0.42 | 3,612 kB (3.61 MB) |
| `1K` | 1,000 | 0.000 | 2.33 | 3,612 kB (3.61 MB) |
| `10K` | 10,000 | 0.003 | 3.58 | 3,612 kB (3.61 MB) |
| `100K` | 100,000 | 0.024 | 4.20 | 3,612 kB (3.61 MB) |
| `1M` | 1,000,000 | 0.220 | 4.55 | 3,612 kB (3.61 MB) |
| `10M` | 10,000,000 | 2.316 | 4.32 | 3,612 kB (3.61 MB) |
| `100M` | 100,000,000 | 23.150 | 4.32 | 3,612 kB (3.61 MB) |
| `1B` | 1,000,000,000 | 231.611 | 4.32 | 3,612 kB (3.61 MB) |
| `10B` | 10,000,000,000 | 2321.269 | 4.31 | 3,612 kB (3.61 MB) |
| `100B` | 100,000,000,000 | 23128.256 | 4.32 | 3,612 kB (3.61 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool file_ops
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
