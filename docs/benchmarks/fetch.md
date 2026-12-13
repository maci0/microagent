# `fetch` Tool — 1 → 10B Scaling Benchmark

![fetch 1 to 10B benchmark](../charts/tools/fetch.svg)

- **Benchmarked kernel:** `fetch.isBlockedHost + fetch.stripHtmlToText` — SSRF host guard paired with SIMD single-pass HTML-to-text tag/script/entity stripping across 64 KiB HTML chunks.
- **10B elapsed time:** `10.77 s` (`10774.152 ms`)
- **10B steady-state throughput:** `0.93 GB/s`
- **Peak throughput:** `0.94 GB/s` at `100M` bytes
- **Peak resident memory (`VmHWM`):** `3.68 MB` → `3.71 MB` (`3680` → `3712 kB`, O(1) bounded)

## Full 1 → 10B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.020 | 0.00 | 3,680 kB (3.68 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,680 kB (3.68 MB) |
| `100` | 100 | 0.002 | 0.06 | 3,680 kB (3.68 MB) |
| `1K` | 1,000 | 0.006 | 0.17 | 3,684 kB (3.68 MB) |
| `10K` | 10,000 | 0.011 | 0.91 | 3,684 kB (3.68 MB) |
| `100K` | 100,000 | 0.155 | 0.65 | 3,700 kB (3.70 MB) |
| `1M` | 1,000,000 | 4.174 | 0.24 | 3,712 kB (3.71 MB) |
| `10M` | 10,000,000 | 11.494 | 0.87 | 3,712 kB (3.71 MB) |
| `100M` | 100,000,000 | 106.691 | 0.94 | 3,712 kB (3.71 MB) |
| `1B` | 1,000,000,000 | 1084.274 | 0.92 | 3,712 kB (3.71 MB) |
| `10B` | 10,000,000,000 | 10774.152 | 0.93 | 3,712 kB (3.71 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool fetch --max 10000000000
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
