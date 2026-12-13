# `image` Tool — 1 → 100B Scaling Benchmark

![image 1 to 100B benchmark](../charts/tools/image.svg)

- **Benchmarked kernel:** `image.sniffMime + image.encodeDataUri` — Magic-byte MIME sniffing paired with base64 data-URI encoding across 64 KiB PNG chunks.
- **100B elapsed time:** `97.53 s` (`97531.731 ms`)
- **100B steady-state throughput:** `1.03 GB/s`
- **Peak throughput:** `1.05 GB/s` at `100M` bytes
- **Peak resident memory (`VmHWM`):** `3.24 MB` → `3.42 MB` (`3244` → `3416 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.001 | 0.00 | 3,244 kB (3.24 MB) |
| `10` | 10 | 0.000 | 0.03 | 3,308 kB (3.31 MB) |
| `100` | 100 | 0.001 | 0.17 | 3,308 kB (3.31 MB) |
| `1K` | 1,000 | 0.004 | 0.24 | 3,312 kB (3.31 MB) |
| `10K` | 10,000 | 0.027 | 0.37 | 3,328 kB (3.33 MB) |
| `100K` | 100,000 | 0.208 | 0.48 | 3,376 kB (3.38 MB) |
| `1M` | 1,000,000 | 3.586 | 0.28 | 3,416 kB (3.42 MB) |
| `10M` | 10,000,000 | 9.715 | 1.03 | 3,416 kB (3.42 MB) |
| `100M` | 100,000,000 | 95.461 | 1.05 | 3,416 kB (3.42 MB) |
| `1B` | 1,000,000,000 | 957.455 | 1.04 | 3,416 kB (3.42 MB) |
| `10B` | 10,000,000,000 | 9538.428 | 1.05 | 3,416 kB (3.42 MB) |
| `100B` | 100,000,000,000 | 97531.731 | 1.03 | 3,416 kB (3.42 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool image
# Or sweep all 14 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
