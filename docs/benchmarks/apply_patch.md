# `apply_patch` Tool — 1 → 100B Scaling Benchmark

![apply_patch 1 to 100B benchmark](../charts/tools/apply_patch.svg)

- **Benchmarked kernel:** `patch.parseUnifiedDiff + patch.applyFilePatch` — Unified diff hunk parser paired with in-memory file patch application across ~14 KiB files.
- **100B elapsed time:** `96.92 s` (`96917.334 ms`)
- **100B steady-state throughput:** `1.03 GB/s`
- **Peak throughput:** `1.04 GB/s` at `100M` bytes
- **Peak resident memory (`VmHWM`):** `3.59 MB` → `3.60 MB` (`3588` → `3600 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.010 | 0.00 | 3,588 kB (3.59 MB) |
| `10` | 10 | 0.002 | 0.01 | 3,588 kB (3.59 MB) |
| `100` | 100 | 0.001 | 0.10 | 3,588 kB (3.59 MB) |
| `1K` | 1,000 | 0.004 | 0.28 | 3,588 kB (3.59 MB) |
| `10K` | 10,000 | 0.030 | 0.33 | 3,588 kB (3.59 MB) |
| `100K` | 100,000 | 0.140 | 0.71 | 3,600 kB (3.60 MB) |
| `1M` | 1,000,000 | 0.983 | 1.02 | 3,600 kB (3.60 MB) |
| `10M` | 10,000,000 | 9.771 | 1.02 | 3,600 kB (3.60 MB) |
| `100M` | 100,000,000 | 95.859 | 1.04 | 3,600 kB (3.60 MB) |
| `1B` | 1,000,000,000 | 958.023 | 1.04 | 3,600 kB (3.60 MB) |
| `10B` | 10,000,000,000 | 9676.346 | 1.03 | 3,600 kB (3.60 MB) |
| `100B` | 100,000,000,000 | 96917.334 | 1.03 | 3,600 kB (3.60 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool apply_patch
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
