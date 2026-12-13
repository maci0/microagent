# `write` Tool — 1 → 100B Scaling Benchmark

![write 1 to 100B benchmark](../charts/tools/write.svg)

- **Benchmarked kernel:** `tool.benchWriteCheck + streaming write` — Credential/path-safety validation paired with 1 MiB chunked streaming writes to /dev/null.
- **100B elapsed time:** `409.3 ms` (`409.301 ms`)
- **100B steady-state throughput:** `244.3 GB/s`
- **Peak throughput:** `443.5 GB/s` at `100M` bytes
- **Peak resident memory (`VmHWM`):** flat `3.03 MB` (`3028 kB`)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.020 | 0.00 | 3,028 kB (3.03 MB) |
| `10` | 10 | 0.006 | 0.00 | 3,028 kB (3.03 MB) |
| `100` | 100 | 0.005 | 0.02 | 3,028 kB (3.03 MB) |
| `1K` | 1,000 | 0.005 | 0.19 | 3,028 kB (3.03 MB) |
| `10K` | 10,000 | 0.005 | 2.03 | 3,028 kB (3.03 MB) |
| `100K` | 100,000 | 0.005 | 20.32 | 3,028 kB (3.03 MB) |
| `1M` | 1,000,000 | 0.005 | 202.59 | 3,028 kB (3.03 MB) |
| `10M` | 10,000,000 | 0.023 | 438.85 | 3,028 kB (3.03 MB) |
| `100M` | 100,000,000 | 0.226 | 443.46 | 3,028 kB (3.03 MB) |
| `1B` | 1,000,000,000 | 6.045 | 165.43 | 3,028 kB (3.03 MB) |
| `10B` | 10,000,000,000 | 39.887 | 250.71 | 3,028 kB (3.03 MB) |
| `100B` | 100,000,000,000 | 409.301 | 244.32 | 3,028 kB (3.03 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool write
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
