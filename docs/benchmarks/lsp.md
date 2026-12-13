# `lsp` Tool — 1 → 100B Scaling Benchmark

![lsp 1 to 100B benchmark](../charts/tools/lsp.svg)

- **Benchmarked kernel:** `lsp.parseFrameHeader + lsp.formatPublishDiagnostics` — LSP Content-Length framing parser paired with SIMD publishDiagnostics JSON formatting across ~4 KiB frames.
- **100B elapsed time:** `123.23 s` (`123225.790 ms`)
- **100B steady-state throughput:** `0.81 GB/s`
- **Peak throughput:** `0.85 GB/s` at `100K` bytes
- **Peak resident memory (`VmHWM`):** `3.31 MB` → `3.38 MB` (`3308` → `3376 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.009 | 0.00 | 3,308 kB (3.31 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,372 kB (3.37 MB) |
| `100` | 100 | 0.001 | 0.17 | 3,372 kB (3.37 MB) |
| `1K` | 1,000 | 0.002 | 0.62 | 3,372 kB (3.37 MB) |
| `10K` | 10,000 | 0.016 | 0.63 | 3,376 kB (3.38 MB) |
| `100K` | 100,000 | 0.118 | 0.85 | 3,376 kB (3.38 MB) |
| `1M` | 1,000,000 | 1.466 | 0.68 | 3,376 kB (3.38 MB) |
| `10M` | 10,000,000 | 13.319 | 0.75 | 3,376 kB (3.38 MB) |
| `100M` | 100,000,000 | 126.523 | 0.79 | 3,376 kB (3.38 MB) |
| `1B` | 1,000,000,000 | 1247.806 | 0.80 | 3,376 kB (3.38 MB) |
| `10B` | 10,000,000,000 | 12399.902 | 0.81 | 3,376 kB (3.38 MB) |
| `100B` | 100,000,000,000 | 123225.790 | 0.81 | 3,376 kB (3.38 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool lsp
# Or sweep all 14 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
