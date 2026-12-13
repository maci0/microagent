# `lsp` Tool — 1 → 100B Scaling Benchmark

![lsp 1 to 100B benchmark](../charts/tools/lsp.svg)

- **Benchmarked kernel:** `lsp.parseFrameHeader + lsp.formatPublishDiagnostics` — LSP Content-Length framing parser paired with SIMD publishDiagnostics JSON formatting across ~4 KiB frames.
- **100B elapsed time:** `39.52 s` (`39517.132 ms`)
- **100B steady-state throughput:** `2.53 GB/s`
- **Peak throughput:** `2.62 GB/s` at `100K` bytes
- **Peak resident memory (`VmHWM`):** `3.67 MB` → `3.68 MB` (`3672` → `3680 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.017 | 0.00 | 3,672 kB (3.67 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,676 kB (3.68 MB) |
| `100` | 100 | 0.000 | 0.35 | 3,676 kB (3.68 MB) |
| `1K` | 1,000 | 0.001 | 1.40 | 3,676 kB (3.68 MB) |
| `10K` | 10,000 | 0.015 | 0.66 | 3,680 kB (3.68 MB) |
| `100K` | 100,000 | 0.038 | 2.62 | 3,680 kB (3.68 MB) |
| `1M` | 1,000,000 | 0.410 | 2.44 | 3,680 kB (3.68 MB) |
| `10M` | 10,000,000 | 4.000 | 2.50 | 3,680 kB (3.68 MB) |
| `100M` | 100,000,000 | 39.240 | 2.55 | 3,680 kB (3.68 MB) |
| `1B` | 1,000,000,000 | 393.762 | 2.54 | 3,680 kB (3.68 MB) |
| `10B` | 10,000,000,000 | 3949.832 | 2.53 | 3,680 kB (3.68 MB) |
| `100B` | 100,000,000,000 | 39517.132 | 2.53 | 3,680 kB (3.68 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool lsp
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
