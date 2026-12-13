# `diff` Tool — 1 → 100B Scaling Benchmark

![diff 1 to 100B benchmark](../charts/tools/diff.svg)

- **Benchmarked kernel:** `diff.unifiedDiff` — Byte-level prefix/suffix trimming paired with Myers shortest-edit-script unified diff across ~14 KiB files.
- **100B elapsed time:** `51.71 s` (`51712.071 ms`)
- **100B steady-state throughput:** `1.93 GB/s`
- **Peak throughput:** `1.96 GB/s` at `10M` bytes
- **Peak resident memory (`VmHWM`):** flat `3.58 MB` (`3576 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.007 | 0.00 | 3,576 kB (3.58 MB) |
| `10` | 10 | 0.002 | 0.01 | 3,576 kB (3.58 MB) |
| `100` | 100 | 0.001 | 0.07 | 3,576 kB (3.58 MB) |
| `1K` | 1,000 | 0.006 | 0.17 | 3,576 kB (3.58 MB) |
| `10K` | 10,000 | 0.050 | 0.20 | 3,576 kB (3.58 MB) |
| `100K` | 100,000 | 0.149 | 0.67 | 3,576 kB (3.58 MB) |
| `1M` | 1,000,000 | 0.617 | 1.62 | 3,576 kB (3.58 MB) |
| `10M` | 10,000,000 | 5.092 | 1.96 | 3,576 kB (3.58 MB) |
| `100M` | 100,000,000 | 51.987 | 1.92 | 3,576 kB (3.58 MB) |
| `1B` | 1,000,000,000 | 521.255 | 1.92 | 3,576 kB (3.58 MB) |
| `10B` | 10,000,000,000 | 5102.582 | 1.96 | 3,576 kB (3.58 MB) |
| `100B` | 100,000,000,000 | 51712.071 | 1.93 | 3,576 kB (3.58 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool diff
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
