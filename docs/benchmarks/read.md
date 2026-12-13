# `read` Tool — 1 → 100B Scaling Benchmark

![read 1 to 100B benchmark](../charts/tools/read.svg)

- **Benchmarked kernel:** `tool.benchReadScan` — SIMD-accelerated newline and line-offset scanning across chunked 1 MiB source buffers.
- **100B elapsed time:** `17.97 s` (`17966.633 ms`)
- **100B steady-state throughput:** `5.57 GB/s`
- **Peak throughput:** `6.10 GB/s` at `100K` bytes
- **Peak resident memory (`VmHWM`):** flat `3.03 MB` (`3028 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.000 | 0.00 | 3,028 kB (3.03 MB) |
| `10` | 10 | 0.000 | 0.08 | 3,028 kB (3.03 MB) |
| `100` | 100 | 0.000 | 0.76 | 3,028 kB (3.03 MB) |
| `1K` | 1,000 | 0.000 | 4.26 | 3,028 kB (3.03 MB) |
| `10K` | 10,000 | 0.002 | 5.97 | 3,028 kB (3.03 MB) |
| `100K` | 100,000 | 0.016 | 6.10 | 3,028 kB (3.03 MB) |
| `1M` | 1,000,000 | 0.178 | 5.62 | 3,028 kB (3.03 MB) |
| `10M` | 10,000,000 | 5.414 | 1.85 | 3,028 kB (3.03 MB) |
| `100M` | 100,000,000 | 26.623 | 3.76 | 3,028 kB (3.03 MB) |
| `1B` | 1,000,000,000 | 299.397 | 3.34 | 3,028 kB (3.03 MB) |
| `10B` | 10,000,000,000 | 2209.557 | 4.53 | 3,028 kB (3.03 MB) |
| `100B` | 100,000,000,000 | 17966.633 | 5.57 | 3,028 kB (3.03 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool read
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
