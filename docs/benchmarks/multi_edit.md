# `multi_edit` Tool — 1 → 100B Scaling Benchmark

![multi_edit 1 to 100B benchmark](../charts/tools/multi_edit.svg)

- **Benchmarked kernel:** `tool.benchEdit (4-hunk batch)` — Four sequential hunk replacements per 1 MiB chunk matching multi_edit batch semantics.
- **100B elapsed time:** `21.28 s` (`21279.549 ms`)
- **100B steady-state throughput:** `4.70 GB/s`
- **Peak throughput:** `4.76 GB/s` at `10B` bytes
- **Peak resident memory (`VmHWM`):** `3.52 MB` → `4.61 MB` (`3524` → `4608 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.005 | 0.00 | 3,524 kB (3.52 MB) |
| `10` | 10 | 0.008 | 0.00 | 3,588 kB (3.59 MB) |
| `100` | 100 | 0.002 | 0.06 | 3,588 kB (3.59 MB) |
| `1K` | 1,000 | 0.002 | 0.63 | 3,588 kB (3.59 MB) |
| `10K` | 10,000 | 0.008 | 1.21 | 3,596 kB (3.60 MB) |
| `100K` | 100,000 | 0.127 | 0.79 | 3,684 kB (3.68 MB) |
| `1M` | 1,000,000 | 0.870 | 1.15 | 4,564 kB (4.56 MB) |
| `10M` | 10,000,000 | 2.190 | 4.57 | 4,608 kB (4.61 MB) |
| `100M` | 100,000,000 | 21.124 | 4.73 | 4,608 kB (4.61 MB) |
| `1B` | 1,000,000,000 | 212.341 | 4.71 | 4,608 kB (4.61 MB) |
| `10B` | 10,000,000,000 | 2103.008 | 4.76 | 4,608 kB (4.61 MB) |
| `100B` | 100,000,000,000 | 21279.549 | 4.70 | 4,608 kB (4.61 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool multi_edit
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
