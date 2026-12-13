# `image` Tool — 1 → 100B Scaling Benchmark

![image 1 to 100B benchmark](../charts/tools/image.svg)

- **Benchmarked kernel:** `image.sniffMime + image.encodeDataUri` — Magic-byte MIME sniffing paired with base64 data-URI encoding across 64 KiB PNG chunks.
- **100B elapsed time:** `49.14 s` (`49143.089 ms`)
- **100B steady-state throughput:** `2.03 GB/s`
- **Peak throughput:** `2.05 GB/s` at `10M` bytes
- **Peak resident memory (`VmHWM`):** `3.72 MB` → `3.82 MB` (`3720` → `3816 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.013 | 0.00 | 3,720 kB (3.72 MB) |
| `10` | 10 | 0.001 | 0.02 | 3,724 kB (3.72 MB) |
| `100` | 100 | 0.001 | 0.13 | 3,724 kB (3.72 MB) |
| `1K` | 1,000 | 0.004 | 0.25 | 3,728 kB (3.73 MB) |
| `10K` | 10,000 | 0.005 | 1.94 | 3,728 kB (3.73 MB) |
| `100K` | 100,000 | 0.155 | 0.65 | 3,780 kB (3.78 MB) |
| `1M` | 1,000,000 | 0.527 | 1.90 | 3,816 kB (3.82 MB) |
| `10M` | 10,000,000 | 4.886 | 2.05 | 3,816 kB (3.82 MB) |
| `100M` | 100,000,000 | 48.879 | 2.05 | 3,816 kB (3.82 MB) |
| `1B` | 1,000,000,000 | 491.433 | 2.03 | 3,816 kB (3.82 MB) |
| `10B` | 10,000,000,000 | 4997.224 | 2.00 | 3,816 kB (3.82 MB) |
| `100B` | 100,000,000,000 | 49143.089 | 2.03 | 3,816 kB (3.82 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool image
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
