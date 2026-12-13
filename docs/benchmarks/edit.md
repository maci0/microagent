# `edit` Tool — 1 → 100B Scaling Benchmark

![edit 1 to 100B benchmark](../charts/tools/edit.svg)

- **Benchmarked kernel:** `tool.benchEdit` — Single-hunk exact substring search-and-replace over 1 MiB chunks with arena reuse.
- **100B elapsed time:** `7.92 s` (`7918.270 ms`)
- **100B steady-state throughput:** `12.63 GB/s`
- **Peak throughput:** `12.63 GB/s` at `100B` bytes
- **Peak resident memory (`VmHWM`):** `3.52 MB` → `4.54 MB` (`3516` → `4540 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.080 | 0.00 | 3,516 kB (3.52 MB) |
| `10` | 10 | 0.001 | 0.02 | 3,520 kB (3.52 MB) |
| `100` | 100 | 0.001 | 0.18 | 3,520 kB (3.52 MB) |
| `1K` | 1,000 | 0.001 | 1.81 | 3,520 kB (3.52 MB) |
| `10K` | 10,000 | 0.006 | 1.65 | 3,528 kB (3.53 MB) |
| `100K` | 100,000 | 0.184 | 0.54 | 3,616 kB (3.62 MB) |
| `1M` | 1,000,000 | 0.768 | 1.30 | 4,496 kB (4.50 MB) |
| `10M` | 10,000,000 | 0.876 | 11.41 | 4,540 kB (4.54 MB) |
| `100M` | 100,000,000 | 8.012 | 12.48 | 4,540 kB (4.54 MB) |
| `1B` | 1,000,000,000 | 80.240 | 12.46 | 4,540 kB (4.54 MB) |
| `10B` | 10,000,000,000 | 794.964 | 12.58 | 4,540 kB (4.54 MB) |
| `100B` | 100,000,000,000 | 7918.270 | 12.63 | 4,540 kB (4.54 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool edit
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
