# `fetch` Tool — 1 → 10B Scaling Benchmark

![fetch 1 to 10B benchmark](../charts/tools/fetch.svg)

- **Benchmarked kernel:** `fetch.isBlockedHost + fetch.stripHtmlToText` — SSRF host guard paired with SIMD single-pass HTML-to-text tag/script/entity stripping across 64 KiB HTML chunks.
- **10B elapsed time:** `12.61 s` (`12612.946 ms`)
- **10B steady-state throughput:** `0.79 GB/s`
- **Peak throughput:** `0.81 GB/s` at `100M` bytes
- **Peak resident memory (`VmHWM`):** `3.74 MB` → `3.77 MB` (`3740` → `3772 kB`, O(1) bounded)

## Full 1 → 10B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.015 | 0.00 | 3,740 kB (3.74 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,740 kB (3.74 MB) |
| `100` | 100 | 0.002 | 0.05 | 3,740 kB (3.74 MB) |
| `1K` | 1,000 | 0.006 | 0.16 | 3,744 kB (3.74 MB) |
| `10K` | 10,000 | 0.013 | 0.78 | 3,744 kB (3.74 MB) |
| `100K` | 100,000 | 0.185 | 0.54 | 3,760 kB (3.76 MB) |
| `1M` | 1,000,000 | 1.312 | 0.76 | 3,772 kB (3.77 MB) |
| `10M` | 10,000,000 | 12.509 | 0.80 | 3,772 kB (3.77 MB) |
| `100M` | 100,000,000 | 123.924 | 0.81 | 3,772 kB (3.77 MB) |
| `1B` | 1,000,000,000 | 1245.266 | 0.80 | 3,772 kB (3.77 MB) |
| `10B` | 10,000,000,000 | 12612.946 | 0.79 | 3,772 kB (3.77 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool fetch --max 10000000000
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
