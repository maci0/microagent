# `search` Tool — 1 → 100B Scaling Benchmark

![search 1 to 100B benchmark](../charts/tools/search.svg)

- **Benchmarked kernel:** `tool.benchWriteCheck + tool.benchFirstLines` — Credential path guard plus 200-line output capping across 1 MiB search result chunks.
- **100B elapsed time:** `581.4 ms` (`581.377 ms`)
- **100B steady-state throughput:** `172.0 GB/s`
- **Peak throughput:** `360.9 GB/s` at `100M` bytes
- **Peak resident memory (`VmHWM`):** `3.03 MB` → `3.04 MB` (`3028` → `3040 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.004 | 0.00 | 3,028 kB (3.03 MB) |
| `10` | 10 | 0.002 | 0.01 | 3,028 kB (3.03 MB) |
| `100` | 100 | 0.001 | 0.07 | 3,028 kB (3.03 MB) |
| `1K` | 1,000 | 0.001 | 0.68 | 3,028 kB (3.03 MB) |
| `10K` | 10,000 | 0.003 | 3.58 | 3,028 kB (3.03 MB) |
| `100K` | 100,000 | 0.018 | 5.45 | 3,040 kB (3.04 MB) |
| `1M` | 1,000,000 | 0.003 | 305.81 | 3,040 kB (3.04 MB) |
| `10M` | 10,000,000 | 0.030 | 337.28 | 3,040 kB (3.04 MB) |
| `100M` | 100,000,000 | 0.277 | 360.91 | 3,040 kB (3.04 MB) |
| `1B` | 1,000,000,000 | 6.948 | 143.93 | 3,040 kB (3.04 MB) |
| `10B` | 10,000,000,000 | 57.140 | 175.01 | 3,040 kB (3.04 MB) |
| `100B` | 100,000,000,000 | 581.377 | 172.01 | 3,040 kB (3.04 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool search
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
