# `outline` Tool — 1 → 100B Scaling Benchmark

![outline 1 to 100B benchmark](../charts/tools/outline.svg)

- **Benchmarked kernel:** `outline.extractOutline` — SIMD-accelerated single-pass Zig symbol outline extraction (cap 60 symbols/chunk) across 16 KiB source buffers.
- **100B elapsed time:** `29.12 s` (`29121.647 ms`)
- **100B steady-state throughput:** `3.43 GB/s`
- **Peak throughput:** `3.56 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** `3.61 MB` → `3.62 MB` (`3612` → `3620 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.006 | 0.00 | 3,612 kB (3.61 MB) |
| `10` | 10 | 0.000 | 0.03 | 3,616 kB (3.62 MB) |
| `100` | 100 | 0.001 | 0.08 | 3,616 kB (3.62 MB) |
| `1K` | 1,000 | 0.002 | 0.59 | 3,616 kB (3.62 MB) |
| `10K` | 10,000 | 0.015 | 0.65 | 3,620 kB (3.62 MB) |
| `100K` | 100,000 | 0.029 | 3.43 | 3,620 kB (3.62 MB) |
| `1M` | 1,000,000 | 0.281 | 3.56 | 3,620 kB (3.62 MB) |
| `10M` | 10,000,000 | 3.189 | 3.14 | 3,620 kB (3.62 MB) |
| `100M` | 100,000,000 | 29.558 | 3.38 | 3,620 kB (3.62 MB) |
| `1B` | 1,000,000,000 | 291.882 | 3.43 | 3,620 kB (3.62 MB) |
| `10B` | 10,000,000,000 | 2908.817 | 3.44 | 3,620 kB (3.62 MB) |
| `100B` | 100,000,000,000 | 29121.647 | 3.43 | 3,620 kB (3.62 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool outline
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
