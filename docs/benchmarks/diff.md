# `diff` Tool — 1 → 100B Scaling Benchmark

![diff 1 to 100B benchmark](../charts/tools/diff.svg)

- **Benchmarked kernel:** `diff.unifiedDiff` — Byte-level prefix/suffix trimming paired with Myers shortest-edit-script unified diff across ~14 KiB files.
- **100B elapsed time:** `13.96 s` (`13963.482 ms`)
- **100B steady-state throughput:** `7.16 GB/s`
- **Peak throughput:** `7.26 GB/s` at `100M` bytes
- **Peak resident memory (`VmHWM`):** flat `3.62 MB` (`3620 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.006 | 0.00 | 3,620 kB (3.62 MB) |
| `10` | 10 | 0.002 | 0.01 | 3,620 kB (3.62 MB) |
| `100` | 100 | 0.001 | 0.11 | 3,620 kB (3.62 MB) |
| `1K` | 1,000 | 0.004 | 0.27 | 3,620 kB (3.62 MB) |
| `10K` | 10,000 | 0.030 | 0.33 | 3,620 kB (3.62 MB) |
| `100K` | 100,000 | 0.055 | 1.81 | 3,620 kB (3.62 MB) |
| `1M` | 1,000,000 | 0.163 | 6.12 | 3,620 kB (3.62 MB) |
| `10M` | 10,000,000 | 1.395 | 7.17 | 3,620 kB (3.62 MB) |
| `100M` | 100,000,000 | 13.777 | 7.26 | 3,620 kB (3.62 MB) |
| `1B` | 1,000,000,000 | 139.674 | 7.16 | 3,620 kB (3.62 MB) |
| `10B` | 10,000,000,000 | 1392.190 | 7.18 | 3,620 kB (3.62 MB) |
| `100B` | 100,000,000,000 | 13963.482 | 7.16 | 3,620 kB (3.62 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool diff
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
