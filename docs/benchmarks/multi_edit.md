# `multi_edit` Tool — 1 → 100B Scaling Benchmark

![multi_edit 1 to 100B benchmark](../charts/tools/multi_edit.svg)

- **Benchmarked kernel:** `tool.benchEdit (4-hunk batch)` — Four sequential hunk replacements per 1 MiB chunk matching multi_edit batch semantics.
- **100B elapsed time:** `84.96 s` (`84958.027 ms`)
- **100B steady-state throughput:** `1.18 GB/s`
- **Peak throughput:** `2.30 GB/s` at `10M` bytes
- **Peak resident memory (`VmHWM`):** `3.10 MB` → `4.12 MB` (`3104` → `4124 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.007 | 0.00 | 3,104 kB (3.10 MB) |
| `10` | 10 | 0.003 | 0.00 | 3,104 kB (3.10 MB) |
| `100` | 100 | 0.002 | 0.05 | 3,104 kB (3.10 MB) |
| `1K` | 1,000 | 0.002 | 0.64 | 3,104 kB (3.10 MB) |
| `10K` | 10,000 | 0.010 | 0.96 | 3,112 kB (3.11 MB) |
| `100K` | 100,000 | 0.100 | 1.00 | 3,200 kB (3.20 MB) |
| `1M` | 1,000,000 | 1.196 | 0.84 | 4,080 kB (4.08 MB) |
| `10M` | 10,000,000 | 4.356 | 2.30 | 4,124 kB (4.12 MB) |
| `100M` | 100,000,000 | 45.959 | 2.18 | 4,124 kB (4.12 MB) |
| `1B` | 1,000,000,000 | 484.042 | 2.07 | 4,124 kB (4.12 MB) |
| `10B` | 10,000,000,000 | 5845.020 | 1.71 | 4,124 kB (4.12 MB) |
| `100B` | 100,000,000,000 | 84958.027 | 1.18 | 4,124 kB (4.12 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool multi_edit
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
