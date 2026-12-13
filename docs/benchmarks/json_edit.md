# `json_edit` Tool — 1 → 1B Scaling Benchmark

![json_edit 1 to 1B benchmark](../charts/tools/json_edit.svg)

- **Benchmarked kernel:** `json_edit.editJson` — RFC 6901 JSON Pointer parse, mutation, and serialization across ~2.5 KiB notebook payloads.
- **1B elapsed time:** `16.16 s` (`16157.206 ms`)
- **1B steady-state throughput:** `0.06 GB/s`
- **Peak throughput:** `0.06 GB/s` at `100K` bytes
- **Peak resident memory (`VmHWM`):** `3.65 MB` → `3.69 MB` (`3648` → `3688 kB`, O(1) bounded)

## Full 1 → 1B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.027 | 0.00 | 3,648 kB (3.65 MB) |
| `10` | 10 | 0.007 | 0.00 | 3,648 kB (3.65 MB) |
| `100` | 100 | 0.005 | 0.02 | 3,648 kB (3.65 MB) |
| `1K` | 1,000 | 0.023 | 0.04 | 3,648 kB (3.65 MB) |
| `10K` | 10,000 | 0.239 | 0.04 | 3,688 kB (3.69 MB) |
| `100K` | 100,000 | 1.541 | 0.06 | 3,688 kB (3.69 MB) |
| `1M` | 1,000,000 | 15.761 | 0.06 | 3,688 kB (3.69 MB) |
| `10M` | 10,000,000 | 157.122 | 0.06 | 3,688 kB (3.69 MB) |
| `100M` | 100,000,000 | 1589.173 | 0.06 | 3,688 kB (3.69 MB) |
| `1B` | 1,000,000,000 | 16157.206 | 0.06 | 3,688 kB (3.69 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool json_edit --max 1000000000
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
