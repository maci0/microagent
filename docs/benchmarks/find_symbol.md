# `find_symbol` Tool — 1 → 100B Scaling Benchmark

![find_symbol 1 to 100B benchmark](../charts/tools/find_symbol.svg)

- **Benchmarked kernel:** `find_symbol.findInContent` — Single-pass symbol outline extraction and query matching across 16 KiB Zig source buffers.
- **100B elapsed time:** `22.73 s` (`22733.445 ms`)
- **100B steady-state throughput:** `4.40 GB/s`
- **Peak throughput:** `4.62 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** `3.71 MB` → `3.72 MB` (`3708` → `3716 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.041 | 0.00 | 3,708 kB (3.71 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,708 kB (3.71 MB) |
| `100` | 100 | 0.018 | 0.01 | 3,712 kB (3.71 MB) |
| `1K` | 1,000 | 0.002 | 0.54 | 3,712 kB (3.71 MB) |
| `10K` | 10,000 | 0.005 | 2.22 | 3,712 kB (3.71 MB) |
| `100K` | 100,000 | 0.065 | 1.54 | 3,716 kB (3.72 MB) |
| `1M` | 1,000,000 | 0.216 | 4.62 | 3,716 kB (3.72 MB) |
| `10M` | 10,000,000 | 2.252 | 4.44 | 3,716 kB (3.72 MB) |
| `100M` | 100,000,000 | 22.692 | 4.41 | 3,716 kB (3.72 MB) |
| `1B` | 1,000,000,000 | 227.415 | 4.40 | 3,716 kB (3.72 MB) |
| `10B` | 10,000,000,000 | 2240.438 | 4.46 | 3,716 kB (3.72 MB) |
| `100B` | 100,000,000,000 | 22733.445 | 4.40 | 3,716 kB (3.72 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool find_symbol
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
