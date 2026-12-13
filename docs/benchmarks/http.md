# `http` Tool — 1 → 100B Scaling Benchmark

![http 1 to 100B benchmark](../charts/tools/http.svg)

- **Benchmarked kernel:** `http_tool.isAllowedUrl + validateHeader + formatResponse` — SSRF URL guard, header validation, and HTTP response formatting across 32 KiB payloads.
- **100B elapsed time:** `6.12 s` (`6116.556 ms`)
- **100B steady-state throughput:** `16.35 GB/s`
- **Peak throughput:** `16.52 GB/s` at `100M` bytes
- **Peak resident memory (`VmHWM`):** `3.64 MB` → `3.68 MB` (`3636` → `3676 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.010 | 0.00 | 3,636 kB (3.64 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,636 kB (3.64 MB) |
| `100` | 100 | 0.000 | 0.21 | 3,636 kB (3.64 MB) |
| `1K` | 1,000 | 0.005 | 0.21 | 3,640 kB (3.64 MB) |
| `10K` | 10,000 | 0.002 | 5.44 | 3,640 kB (3.64 MB) |
| `100K` | 100,000 | 0.075 | 1.34 | 3,676 kB (3.68 MB) |
| `1M` | 1,000,000 | 0.066 | 15.05 | 3,676 kB (3.68 MB) |
| `10M` | 10,000,000 | 0.619 | 16.15 | 3,676 kB (3.68 MB) |
| `100M` | 100,000,000 | 6.054 | 16.52 | 3,676 kB (3.68 MB) |
| `1B` | 1,000,000,000 | 64.068 | 15.61 | 3,676 kB (3.68 MB) |
| `10B` | 10,000,000,000 | 609.818 | 16.40 | 3,676 kB (3.68 MB) |
| `100B` | 100,000,000,000 | 6116.556 | 16.35 | 3,676 kB (3.68 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool http
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
