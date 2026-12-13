# `lsp` Tool — 1 → 100B Scaling Benchmark

![lsp 1 to 100B benchmark](../charts/tools/lsp.svg)

- **Benchmarked kernel:** `lsp.parseFrameHeader + lsp.formatPublishDiagnostics` — LSP Content-Length framing parser paired with SIMD publishDiagnostics JSON formatting across ~4 KiB frames.
- **100B elapsed time:** `23.80 s` (`23798.828 ms`)
- **100B steady-state throughput:** `4.20 GB/s`
- **Peak throughput:** `4.31 GB/s` at `100K` bytes
- **Peak resident memory (`VmHWM`):** flat `3.72 MB` (`3724 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.017 | 0.00 | 3,724 kB (3.72 MB) |
| `10` | 10 | 0.001 | 0.02 | 3,724 kB (3.72 MB) |
| `100` | 100 | 0.000 | 0.45 | 3,724 kB (3.72 MB) |
| `1K` | 1,000 | 0.001 | 1.65 | 3,724 kB (3.72 MB) |
| `10K` | 10,000 | 0.003 | 2.87 | 3,724 kB (3.72 MB) |
| `100K` | 100,000 | 0.023 | 4.31 | 3,724 kB (3.72 MB) |
| `1M` | 1,000,000 | 0.234 | 4.27 | 3,724 kB (3.72 MB) |
| `10M` | 10,000,000 | 2.400 | 4.17 | 3,724 kB (3.72 MB) |
| `100M` | 100,000,000 | 23.843 | 4.19 | 3,724 kB (3.72 MB) |
| `1B` | 1,000,000,000 | 243.297 | 4.11 | 3,724 kB (3.72 MB) |
| `10B` | 10,000,000,000 | 2407.252 | 4.15 | 3,724 kB (3.72 MB) |
| `100B` | 100,000,000,000 | 23798.828 | 4.20 | 3,724 kB (3.72 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool lsp
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
