# `image` Tool — 1 → 100B Scaling Benchmark

![image 1 to 100B benchmark](../charts/tools/image.svg)

- **Benchmarked kernel:** `image.sniffMime + image.encodeDataUri` — Magic-byte MIME sniffing paired with base64 data-URI encoding across 64 KiB PNG chunks.
- **100B elapsed time:** `52.43 s` (`52434.751 ms`)
- **100B steady-state throughput:** `1.91 GB/s`
- **Peak throughput:** `1.93 GB/s` at `10M` bytes
- **Peak resident memory (`VmHWM`):** `3.63 MB` → `3.73 MB` (`3632` → `3728 kB`, O(1) bounded)

## Full 1 → 100B Sweep Table

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.005 | 0.00 | 3,632 kB (3.63 MB) |
| `10` | 10 | 0.001 | 0.02 | 3,636 kB (3.64 MB) |
| `100` | 100 | 0.001 | 0.09 | 3,636 kB (3.64 MB) |
| `1K` | 1,000 | 0.005 | 0.22 | 3,640 kB (3.64 MB) |
| `10K` | 10,000 | 0.005 | 1.83 | 3,640 kB (3.64 MB) |
| `100K` | 100,000 | 0.166 | 0.60 | 3,688 kB (3.69 MB) |
| `1M` | 1,000,000 | 0.553 | 1.81 | 3,728 kB (3.73 MB) |
| `10M` | 10,000,000 | 5.194 | 1.93 | 3,728 kB (3.73 MB) |
| `100M` | 100,000,000 | 51.922 | 1.93 | 3,728 kB (3.73 MB) |
| `1B` | 1,000,000,000 | 531.003 | 1.88 | 3,728 kB (3.73 MB) |
| `10B` | 10,000,000,000 | 5262.955 | 1.90 | 3,728 kB (3.73 MB) |
| `100B` | 100,000,000,000 | 52434.751 | 1.91 | 3,728 kB (3.73 MB) |

## Reproduce

```sh
zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool image
# Or sweep all 28 built-in tools:
zig build bench-tools-sweep -Doptimize=ReleaseFast
```

[All tool benchmarks](README.md)
