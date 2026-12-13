# `find_symbol` Tool — 1 → 10B Scaling Benchmark

![find_symbol 1 to 10B benchmark](../charts/tools/find_symbol.svg)

- **Benchmarked kernel:** `find_symbol.findInContent` — Single-pass symbol outline extraction and query matching across 16 KiB Zig source buffers.
- **10B elapsed time:** `11.93 s` (`11934.429 ms`)
- **10B steady-state throughput:** `0.84 GB/s`
- **Peak throughput:** `0.86 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** `3.57 MB` → `3.57 MB` (`3568` → `3572 kB`, O(1) bounded)

## Full 1 → 10B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.002 | 0.00 | 3,568 kB (3.57 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,568 kB (3.57 MB) |
| `100` | 100 | 0.002 | 0.04 | 3,568 kB (3.57 MB) |
| `1K` | 1,000 | 0.003 | 0.31 | 3,568 kB (3.57 MB) |
| `10K` | 10,000 | 0.068 | 0.15 | 3,572 kB (3.57 MB) |
| `100K` | 100,000 | 0.123 | 0.81 | 3,572 kB (3.57 MB) |
| `1M` | 1,000,000 | 1.166 | 0.86 | 3,572 kB (3.57 MB) |
| `10M` | 10,000,000 | 11.961 | 0.84 | 3,572 kB (3.57 MB) |
| `100M` | 100,000,000 | 118.368 | 0.84 | 3,572 kB (3.57 MB) |
| `1B` | 1,000,000,000 | 1181.421 | 0.85 | 3,572 kB (3.57 MB) |
| `10B` | 10,000,000,000 | 11934.429 | 0.84 | 3,572 kB (3.57 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool find_symbol --max 10000000000
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
