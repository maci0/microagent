# `bg_process` Tool — 1 → 100B Scaling Benchmark

![bg_process 1 to 100B benchmark](../charts/tools/bg_process.svg)

- **Benchmarked kernel:** `bg_process.RingBuf (append + readTail)` — Bounded 32 KiB circular RingBuf append with wraparound paired with 4 KiB tail reads.
- **100B elapsed time:** `7.85 s` (`7853.463 ms`)
- **100B steady-state throughput:** `12.73 GB/s`
- **Peak throughput:** `13.46 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** `3.52 MB` → `3.53 MB` (`3520` → `3528 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.002 | 0.00 | 3,520 kB (3.52 MB) |
| `10` | 10 | 0.000 | 0.04 | 3,520 kB (3.52 MB) |
| `100` | 100 | 0.000 | 0.22 | 3,520 kB (3.52 MB) |
| `1K` | 1,000 | 0.000 | 2.35 | 3,520 kB (3.52 MB) |
| `10K` | 10,000 | 0.017 | 0.60 | 3,528 kB (3.53 MB) |
| `100K` | 100,000 | 0.008 | 12.64 | 3,528 kB (3.53 MB) |
| `1M` | 1,000,000 | 0.074 | 13.46 | 3,528 kB (3.53 MB) |
| `10M` | 10,000,000 | 0.800 | 12.50 | 3,528 kB (3.53 MB) |
| `100M` | 100,000,000 | 7.937 | 12.60 | 3,528 kB (3.53 MB) |
| `1B` | 1,000,000,000 | 77.878 | 12.84 | 3,528 kB (3.53 MB) |
| `10B` | 10,000,000,000 | 793.578 | 12.60 | 3,528 kB (3.53 MB) |
| `100B` | 100,000,000,000 | 7853.463 | 12.73 | 3,528 kB (3.53 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool bg_process
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
