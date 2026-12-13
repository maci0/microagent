# `edit` Tool — 1 → 100B Scaling Benchmark

![edit 1 to 100B benchmark](../charts/tools/edit.svg)

- **Benchmarked kernel:** `tool.benchEdit` — Single-hunk exact substring search-and-replace over 1 MiB chunks with arena reuse.
- **100B elapsed time:** `15.60 s` (`15600.700 ms`)
- **100B steady-state throughput:** `6.41 GB/s`
- **Peak throughput:** `6.41 GB/s` at `100B` bytes
- **Peak resident memory (`VmHWM`):** `3.10 MB` → `4.12 MB` (`3096` → `4116 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.007 | 0.00 | 3,096 kB (3.10 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,096 kB (3.10 MB) |
| `100` | 100 | 0.001 | 0.16 | 3,096 kB (3.10 MB) |
| `1K` | 1,000 | 0.001 | 1.68 | 3,096 kB (3.10 MB) |
| `10K` | 10,000 | 0.007 | 1.46 | 3,104 kB (3.10 MB) |
| `100K` | 100,000 | 0.069 | 1.46 | 3,192 kB (3.19 MB) |
| `1M` | 1,000,000 | 0.840 | 1.19 | 4,072 kB (4.07 MB) |
| `10M` | 10,000,000 | 5.557 | 1.80 | 4,116 kB (4.12 MB) |
| `100M` | 100,000,000 | 25.973 | 3.85 | 4,116 kB (4.12 MB) |
| `1B` | 1,000,000,000 | 247.201 | 4.05 | 4,116 kB (4.12 MB) |
| `10B` | 10,000,000,000 | 2028.103 | 4.93 | 4,116 kB (4.12 MB) |
| `100B` | 100,000,000,000 | 15600.700 | 6.41 | 4,116 kB (4.12 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool edit
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
