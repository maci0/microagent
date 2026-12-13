# All 9 Built-In Tools Concurrent — 1 → 100B Scaling Benchmark (900B Aggregate)

![All 9 built-in tools concurrent 1 to 100B benchmark](../charts/tools/concurrent-all.svg)

- **Workload:** All 9 built-in tools (`read`, `write`, `edit`, `multi_edit`, `todo`, `search`, `ast`, `git`, `bash`) running simultaneously on 9 OS threads, synchronized at a futex start barrier per scale step (`Zig 0.17.1`, `ReleaseFast`, `x86_64` Linux, 2 vCPU).
- **900B wall-clock time (`100B` per tool × 9):** `288.48 s` (`288475.641 ms`)
- **900B aggregate throughput:** `3.12 GB/s` (peak `3.15 GB/s` at `1B` / `9B` aggregate)
- **Fastest / slowest tool at `100B`:** `write` (`1.21 s`) / `bash` (`288.48 s`)
- **Combined 9-thread Peak RSS (`VmHWM`):** `5.42 MB` → `7.52 MB` (`7,516 kB`, bounded `O(1)` across 12 orders of magnitude)

## Full 1 → 100B Sweep Table (9 → 900B Aggregate)

| Scale / Tool | Aggregate Bytes | Wall-Clock (ms) | Aggregate (GB/s) | Fastest Tool (ms) | Slowest Tool (ms) | Combined Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | --- | --- | ---: |
| `1` | 9 (`9`) | 0.387 | 0.00 | `read` (0.000) | `todo` (0.015) | 5,416 kB (5.42 MB) |
| `10` | 90 (`90`) | 0.266 | 0.00 | `read` (0.000) | `multi_edit` (0.014) | 5,428 kB (5.43 MB) |
| `100` | 900 (`900`) | 0.076 | 0.01 | `read` (0.000) | `write` (0.003) | 5,428 kB (5.43 MB) |
| `1K` | 9,000 (`9K`) | 0.291 | 0.03 | `read` (0.001) | `bash` (0.004) | 5,428 kB (5.43 MB) |
| `10K` | 90,000 (`90K`) | 0.215 | 0.42 | `ast` (0.001) | `git` (0.110) | 5,444 kB (5.44 MB) |
| `100K` | 900,000 (`900K`) | 0.811 | 1.11 | `write` (0.003) | `bash` (0.352) | 5,668 kB (5.67 MB) |
| `1M` | 9,000,000 (`9M`) | 3.475 | 2.59 | `write` (0.005) | `bash` (2.476) | 7,428 kB (7.43 MB) |
| `10M` | 90,000,000 (`90M`) | 30.195 | 2.98 | `write` (0.022) | `bash` (24.447) | 7,516 kB (7.52 MB) |
| `100M` | 900,000,000 (`900M`) | 301.683 | 2.98 | `write` (0.174) | `bash` (301.331) | 7,516 kB (7.52 MB) |
| `1B` | 9,000,000,000 (`9B`) | 2856.725 | 3.15 | `write` (1.755) | `bash` (2848.128) | 7,516 kB (7.52 MB) |
| `10B` | 90,000,000,000 (`90B`) | 32130.973 | 2.80 | `write` (89.382) | `bash` (32123.540) | 7,516 kB (7.52 MB) |
| `100B` | 900,000,000,000 (`900B`) | 288475.641 | 3.12 | `write` (1209.410) | `bash` (288475.347) | 7,516 kB (7.52 MB) |

## Per-Tool Concurrent Breakdown at `100B` (`900B` Aggregate)

| Tool | Concurrent Elapsed (ms) | Per-Tool Throughput (GB/s) | % of Wall-Clock |
| --- | ---: | ---: | ---: |
| `read` | 33361.227 | 3.00 | 11.56% |
| `write` | 1209.410 | 82.68 | 0.42% |
| `edit` | 36958.014 | 2.71 | 12.81% |
| `multi_edit` | 78981.358 | 1.27 | 27.38% |
| `todo` | 229812.544 | 0.44 | 79.66% |
| `search` | 1771.609 | 56.45 | 0.61% |
| `ast` | 1546.588 | 64.66 | 0.54% |
| `git` | 4316.184 | 23.17 | 1.50% |
| `bash` | 288475.347 | 0.35 | 100.00% |

## Reproduce

```sh
zig build-exe -OReleaseFast -target x86_64-native -mcpu baseline \
  --dep tool -Mroot=bench/concurrent_all.zig \
  -OReleaseFast -target x86_64-native -mcpu baseline -Mtool=src/tool.zig \
  -femit-bin=/tmp/bench-concurrent-all
/tmp/bench-concurrent-all
```

[All tool benchmarks](README.md)
