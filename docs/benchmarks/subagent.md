# `subagent` Tool — 1 → 100B Scaling Benchmark

![subagent 1 to 100B benchmark](../charts/tools/subagent.svg)

- **Benchmarked kernel:** `subagent.parseDepth + subagent.formatSubagentResult` — Recursion depth-guard parsing paired with UTF-8-safe bounded subagent result formatting across 32 KiB chunks.
- **100B elapsed time:** `5.68 s` (`5683.395 ms`)
- **100B steady-state throughput:** `17.60 GB/s`
- **Peak throughput:** `18.42 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** `3.25 MB` → `3.36 MB` (`3248` → `3364 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.001 | 0.00 | 3,248 kB (3.25 MB) |
| `10` | 10 | 0.000 | 0.05 | 3,312 kB (3.31 MB) |
| `100` | 100 | 0.001 | 0.16 | 3,312 kB (3.31 MB) |
| `1K` | 1,000 | 0.004 | 0.28 | 3,316 kB (3.32 MB) |
| `10K` | 10,000 | 0.017 | 0.61 | 3,328 kB (3.33 MB) |
| `100K` | 100,000 | 0.105 | 0.95 | 3,364 kB (3.36 MB) |
| `1M` | 1,000,000 | 0.054 | 18.42 | 3,364 kB (3.36 MB) |
| `10M` | 10,000,000 | 0.580 | 17.25 | 3,364 kB (3.36 MB) |
| `100M` | 100,000,000 | 5.761 | 17.36 | 3,364 kB (3.36 MB) |
| `1B` | 1,000,000,000 | 56.243 | 17.78 | 3,364 kB (3.36 MB) |
| `10B` | 10,000,000,000 | 567.827 | 17.61 | 3,364 kB (3.36 MB) |
| `100B` | 100,000,000,000 | 5683.395 | 17.60 | 3,364 kB (3.36 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool subagent
# Or sweep all 14 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
