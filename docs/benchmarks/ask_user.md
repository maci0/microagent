# `ask_user` Tool — 1 → 100B Scaling Benchmark

![ask_user 1 to 100B benchmark](../charts/tools/ask_user.svg)

- **Benchmarked kernel:** `ask_user.formatPrompt + ask_user.resolveAnswer` — Interactive choice-list prompt rendering paired with 1-based answer resolution across 4 KiB prompts.
- **100B elapsed time:** `8.81 s` (`8813.100 ms`)
- **100B steady-state throughput:** `11.35 GB/s`
- **Peak throughput:** `11.95 GB/s` at `1M` bytes
- **Peak resident memory (`VmHWM`):** flat `3.64 MB` (`3636 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.006 | 0.00 | 3,636 kB (3.64 MB) |
| `10` | 10 | 0.000 | 0.02 | 3,636 kB (3.64 MB) |
| `100` | 100 | 0.001 | 0.13 | 3,636 kB (3.64 MB) |
| `1K` | 1,000 | 0.001 | 1.58 | 3,636 kB (3.64 MB) |
| `10K` | 10,000 | 0.002 | 6.66 | 3,636 kB (3.64 MB) |
| `100K` | 100,000 | 0.008 | 11.85 | 3,636 kB (3.64 MB) |
| `1M` | 1,000,000 | 0.084 | 11.95 | 3,636 kB (3.64 MB) |
| `10M` | 10,000,000 | 0.871 | 11.48 | 3,636 kB (3.64 MB) |
| `100M` | 100,000,000 | 8.721 | 11.47 | 3,636 kB (3.64 MB) |
| `1B` | 1,000,000,000 | 86.463 | 11.57 | 3,636 kB (3.64 MB) |
| `10B` | 10,000,000,000 | 865.660 | 11.55 | 3,636 kB (3.64 MB) |
| `100B` | 100,000,000,000 | 8813.100 | 11.35 | 3,636 kB (3.64 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool ask_user
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
