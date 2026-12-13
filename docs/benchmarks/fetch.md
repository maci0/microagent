# `fetch` Tool — 1 → 100B Scaling Benchmark

![fetch 1 to 100B benchmark](../charts/tools/fetch.svg)

- **Benchmarked kernel:** `fetch.isBlockedHost + fetch.stripHtmlToText` — SSRF host guard paired with SIMD single-pass HTML-to-text tag/script/entity stripping across 64 KiB HTML chunks.
- **100B elapsed time:** `141.67 s` (`141668.157 ms`)
- **100B steady-state throughput:** `0.71 GB/s`
- **Peak throughput:** `0.74 GB/s` at `10M` bytes
- **Peak resident memory (`VmHWM`):** `3.31 MB` → `3.41 MB` (`3312` → `3412 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.005 | 0.00 | 3,312 kB (3.31 MB) |
| `10` | 10 | 0.001 | 0.02 | 3,376 kB (3.38 MB) |
| `100` | 100 | 0.002 | 0.05 | 3,376 kB (3.38 MB) |
| `1K` | 1,000 | 0.006 | 0.17 | 3,380 kB (3.38 MB) |
| `10K` | 10,000 | 0.027 | 0.38 | 3,384 kB (3.38 MB) |
| `100K` | 100,000 | 0.217 | 0.46 | 3,400 kB (3.40 MB) |
| `1M` | 1,000,000 | 1.393 | 0.72 | 3,412 kB (3.41 MB) |
| `10M` | 10,000,000 | 13.470 | 0.74 | 3,412 kB (3.41 MB) |
| `100M` | 100,000,000 | 141.412 | 0.71 | 3,412 kB (3.41 MB) |
| `1B` | 1,000,000,000 | 1364.318 | 0.73 | 3,412 kB (3.41 MB) |
| `10B` | 10,000,000,000 | 13488.189 | 0.74 | 3,412 kB (3.41 MB) |
| `100B` | 100,000,000,000 | 141668.157 | 0.71 | 3,412 kB (3.41 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool fetch
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
