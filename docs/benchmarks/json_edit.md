# `json_edit` Tool — 1 → 100B Scaling Benchmark

![json_edit 1 to 100B benchmark](../charts/tools/json_edit.svg)

- **Benchmarked kernel:** `json_edit.editJson` — RFC 6901 JSON Pointer parse, mutation, and serialization across ~2.5 KiB notebook payloads.
- **100B elapsed time:** `26.74 s` (`26736.199 ms`)
- **100B steady-state throughput:** `3.74 GB/s`
- **Peak throughput:** `3.74 GB/s` at `100B` bytes
- **Peak resident memory (`VmHWM`):** `3.71 MB` → `3.71 MB` (`3708` → `3712 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.018 | 0.00 | 3,708 kB (3.71 MB) |
| `10` | 10 | 0.002 | 0.01 | 3,708 kB (3.71 MB) |
| `100` | 100 | 0.001 | 0.08 | 3,708 kB (3.71 MB) |
| `1K` | 1,000 | 0.006 | 0.17 | 3,708 kB (3.71 MB) |
| `10K` | 10,000 | 0.013 | 0.75 | 3,712 kB (3.71 MB) |
| `100K` | 100,000 | 0.056 | 1.79 | 3,712 kB (3.71 MB) |
| `1M` | 1,000,000 | 3.275 | 0.31 | 3,712 kB (3.71 MB) |
| `10M` | 10,000,000 | 5.583 | 1.79 | 3,712 kB (3.71 MB) |
| `100M` | 100,000,000 | 55.089 | 1.82 | 3,712 kB (3.71 MB) |
| `1B` | 1,000,000,000 | 277.066 | 3.61 | 3,712 kB (3.71 MB) |
| `10B` | 10,000,000,000 | 2705.070 | 3.70 | 3,712 kB (3.71 MB) |
| `100B` | 100,000,000,000 | 26736.199 | 3.74 | 3,712 kB (3.71 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool json_edit
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
