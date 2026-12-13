# `apply_patch` Tool — 1 → 100B Scaling Benchmark

![apply_patch 1 to 100B benchmark](../charts/tools/apply_patch.svg)

- **Benchmarked kernel:** `patch.parseUnifiedDiff + patch.applyFilePatch` — Unified diff hunk parser paired with in-memory file patch application across ~14 KiB files.
- **100B elapsed time:** `8.89 s` (`8894.212 ms`)
- **100B steady-state throughput:** `11.24 GB/s`
- **Peak throughput:** `11.24 GB/s` at `100B` bytes
- **Peak resident memory (`VmHWM`):** `3.71 MB` → `3.73 MB` (`3712` → `3728 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.019 | 0.00 | 3,712 kB (3.71 MB) |
| `10` | 10 | 0.003 | 0.00 | 3,712 kB (3.71 MB) |
| `100` | 100 | 0.002 | 0.04 | 3,712 kB (3.71 MB) |
| `1K` | 1,000 | 0.004 | 0.23 | 3,712 kB (3.71 MB) |
| `10K` | 10,000 | 0.057 | 0.17 | 3,712 kB (3.71 MB) |
| `100K` | 100,000 | 0.123 | 0.81 | 3,728 kB (3.73 MB) |
| `1M` | 1,000,000 | 0.110 | 9.12 | 3,728 kB (3.73 MB) |
| `10M` | 10,000,000 | 0.913 | 10.95 | 3,728 kB (3.73 MB) |
| `100M` | 100,000,000 | 16.940 | 5.90 | 3,728 kB (3.73 MB) |
| `1B` | 1,000,000,000 | 96.602 | 10.35 | 3,728 kB (3.73 MB) |
| `10B` | 10,000,000,000 | 917.852 | 10.89 | 3,728 kB (3.73 MB) |
| `100B` | 100,000,000,000 | 8894.212 | 11.24 | 3,728 kB (3.73 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool apply_patch
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
