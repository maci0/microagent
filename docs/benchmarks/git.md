# `git` Tool — 1 → 100B Scaling Benchmark

![git 1 to 100B benchmark](../charts/tools/git.svg)

- **Benchmarked kernel:** `tool.benchGitBlame` — Git blame output redaction and 200-line capping across 1 MiB blame chunks.
- **100B elapsed time:** `2.50 s` (`2504.694 ms`)
- **100B steady-state throughput:** `39.93 GB/s`
- **Peak throughput:** `93.54 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** `3.09 MB` → `3.12 MB` (`3092` → `3116 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.004 | 0.00 | 3,092 kB (3.09 MB) |
| `10` | 10 | 0.001 | 0.01 | 3,092 kB (3.09 MB) |
| `100` | 100 | 0.001 | 0.07 | 3,092 kB (3.09 MB) |
| `1K` | 1,000 | 0.012 | 0.09 | 3,096 kB (3.10 MB) |
| `10K` | 10,000 | 0.022 | 0.45 | 3,108 kB (3.11 MB) |
| `100K` | 100,000 | 0.017 | 5.96 | 3,116 kB (3.12 MB) |
| `1M` | 1,000,000 | 0.011 | 93.54 | 3,116 kB (3.12 MB) |
| `10M` | 10,000,000 | 0.113 | 88.74 | 3,116 kB (3.12 MB) |
| `100M` | 100,000,000 | 5.083 | 19.67 | 3,116 kB (3.12 MB) |
| `1B` | 1,000,000,000 | 18.481 | 54.11 | 3,116 kB (3.12 MB) |
| `10B` | 10,000,000,000 | 212.315 | 47.10 | 3,116 kB (3.12 MB) |
| `100B` | 100,000,000,000 | 2504.694 | 39.93 | 3,116 kB (3.12 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool git
# Or sweep all 14 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
