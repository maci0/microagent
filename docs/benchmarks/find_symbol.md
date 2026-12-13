# `find_symbol` Tool — 1 → 100B Scaling Benchmark

![find_symbol 1 to 100B benchmark](../charts/tools/find_symbol.svg)

- **Benchmarked kernel:** `find_symbol.findInContent` — Single-pass symbol outline extraction and query matching across 16 KiB Zig source buffers.
- **100B elapsed time:** `28.41 s` (`28405.364 ms`)
- **100B steady-state throughput:** `3.52 GB/s`
- **Peak throughput:** `3.68 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** `3.72 MB` → `3.80 MB` (`3724` → `3796 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.012 | 0.00 | 3,724 kB (3.72 MB) |
| `10` | 10 | 0.000 | 0.07 | 3,724 kB (3.72 MB) |
| `100` | 100 | 0.012 | 0.01 | 3,728 kB (3.73 MB) |
| `1K` | 1,000 | 0.001 | 0.94 | 3,728 kB (3.73 MB) |
| `10K` | 10,000 | 0.004 | 2.73 | 3,728 kB (3.73 MB) |
| `100K` | 100,000 | 0.031 | 3.23 | 3,732 kB (3.73 MB) |
| `1M` | 1,000,000 | 0.272 | 3.68 | 3,732 kB (3.73 MB) |
| `10M` | 10,000,000 | 2.857 | 3.50 | 3,732 kB (3.73 MB) |
| `100M` | 100,000,000 | 28.058 | 3.56 | 3,732 kB (3.73 MB) |
| `1B` | 1,000,000,000 | 291.528 | 3.43 | 3,796 kB (3.80 MB) |
| `10B` | 10,000,000,000 | 2820.348 | 3.55 | 3,796 kB (3.80 MB) |
| `100B` | 100,000,000,000 | 28405.364 | 3.52 | 3,796 kB (3.80 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool find_symbol
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
