# `think` Tool — 1 → 100B Scaling Benchmark

![think 1 to 100B benchmark](../charts/tools/think.svg)

- **Benchmarked kernel:** `think.validateThought` — Zero-allocation UTF-8 and bounded-length thought validation across 16 KiB reasoning buffers.
- **100B elapsed time:** `5.22 s` (`5223.164 ms`)
- **100B steady-state throughput:** `19.15 GB/s`
- **Peak throughput:** `20.14 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** flat `3.64 MB` (`3636 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.005 | 0.00 | 3,636 kB (3.64 MB) |
| `10` | 10 | 0.000 | 0.04 | 3,636 kB (3.64 MB) |
| `100` | 100 | 0.000 | 0.76 | 3,636 kB (3.64 MB) |
| `1K` | 1,000 | 0.000 | 6.25 | 3,636 kB (3.64 MB) |
| `10K` | 10,000 | 0.001 | 11.04 | 3,636 kB (3.64 MB) |
| `100K` | 100,000 | 0.006 | 18.03 | 3,636 kB (3.64 MB) |
| `1M` | 1,000,000 | 0.050 | 20.14 | 3,636 kB (3.64 MB) |
| `10M` | 10,000,000 | 0.503 | 19.87 | 3,636 kB (3.64 MB) |
| `100M` | 100,000,000 | 5.841 | 17.12 | 3,636 kB (3.64 MB) |
| `1B` | 1,000,000,000 | 56.155 | 17.81 | 3,636 kB (3.64 MB) |
| `10B` | 10,000,000,000 | 524.741 | 19.06 | 3,636 kB (3.64 MB) |
| `100B` | 100,000,000,000 | 5223.164 | 19.15 | 3,636 kB (3.64 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool think
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
