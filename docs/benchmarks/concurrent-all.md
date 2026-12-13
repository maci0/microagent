# All 14 Built-In Tools Concurrent — 1 → 10B Scaling Benchmark (140B Aggregate)

![All 14 built-in tools concurrent 1 to 10B benchmark](../charts/tools/concurrent-all.svg)

- **Workload:** All 14 built-in tools (`read`, `write`, `edit`, `multi_edit`, `todo`, `search`, `ast`, `git`, `bash`, `outline`, `fetch`, `image`, `subagent`, `lsp`) running simultaneously on 14 OS threads, synchronized at a futex start barrier per scale step (`Zig 0.17.1`, `ReleaseFast`, `x86_64` Linux, 2 vCPU).
- **140B wall-clock time (`10B` per tool × 14):** `61.93 s` (`61931.448 ms`)
- **140B aggregate throughput:** `2.26 GB/s` (peak `2.42 GB/s` at `100M` / `1.4B` aggregate)
- **Fastest / slowest tool at `10B`:** `write` (`113.6 ms`) / `bash` (`61.91 s`)
- **Combined 14-thread Peak RSS (`VmHWM`):** `7.03 MB` → `9.28 MB` (`9,276 kB`, bounded `O(1)` across 11 orders of magnitude)

## Full 1 → 10B Sweep Table (14 → 140B Aggregate)

| Scale / Tool | Aggregate Bytes | Wall-Clock (ms) | Aggregate (GB/s) | Fastest Tool (ms) | Slowest Tool (ms) | Combined Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | --- | --- | ---: |
| `1` | 14 (`14`) | 0.224 | 0.00 | `git` (0.001) | `fetch` (0.013) | 7,028 kB (7.03 MB) |
| `10` | 140 (`140`) | 0.275 | 0.00 | `read` (0.000) | `multi_edit` (0.013) | 7,040 kB (7.04 MB) |
| `100` | 1,400 (`1.4K`) | 0.277 | 0.01 | `subagent` (0.000) | `outline` (0.013) | 7,048 kB (7.05 MB) |
| `1K` | 14,000 (`14K`) | 0.241 | 0.06 | `read` (0.000) | `bash` (0.007) | 7,048 kB (7.05 MB) |
| `10K` | 140,000 (`140K`) | 1.015 | 0.14 | `ast` (0.002) | `git` (0.525) | 7,064 kB (7.06 MB) |
| `100K` | 1,400,000 (`1.4M`) | 1.065 | 1.31 | `write` (0.004) | `image` (0.631) | 7,376 kB (7.38 MB) |
| `1M` | 14,000,000 (`14M`) | 6.908 | 2.03 | `search` (0.004) | `fetch` (3.490) | 9,188 kB (9.19 MB) |
| `10M` | 140,000,000 (`140M`) | 65.448 | 2.14 | `write` (0.019) | `bash` (63.390) | 9,276 kB (9.28 MB) |
| `100M` | 1,400,000,000 (`1.4B`) | 579.600 | 2.42 | `write` (0.177) | `todo` (574.866) | 9,276 kB (9.28 MB) |
| `1B` | 14,000,000,000 (`14B`) | 6046.781 | 2.32 | `write` (1.755) | `bash` (6030.414) | 9,276 kB (9.28 MB) |
| `10B` | 140,000,000,000 (`140B`) | 61931.448 | 2.26 | `write` (113.614) | `bash` (61909.946) | 9,276 kB (9.28 MB) |

## Per-Tool Concurrent Breakdown at `10B` (`140B` Aggregate)

| Tool | Concurrent Elapsed (ms) | Per-Tool Throughput (GB/s) | % of Wall-Clock |
| --- | ---: | ---: | ---: |
| `read` | 6782.967 | 1.47 | 10.95% |
| `write` | 113.614 | 88.02 | 0.18% |
| `edit` | 7796.062 | 1.28 | 12.59% |
| `multi_edit` | 20676.714 | 0.48 | 33.39% |
| `todo` | 58692.641 | 0.17 | 94.77% |
| `search` | 150.613 | 66.40 | 0.24% |
| `ast` | 131.434 | 76.08 | 0.21% |
| `git` | 605.811 | 16.51 | 0.98% |
| `bash` | 61909.946 | 0.16 | 99.97% |
| `outline` | 31606.434 | 0.32 | 51.03% |
| `fetch` | 47564.313 | 0.21 | 76.80% |
| `image` | 38280.353 | 0.26 | 61.81% |
| `subagent` | 3316.811 | 3.01 | 5.36% |
| `lsp` | 46120.808 | 0.22 | 74.47% |

## Reproduce

```sh
zig build-exe -OReleaseFast -target x86_64-native -mcpu baseline \
  --dep tool -Mroot=bench/concurrent_all.zig \
  -OReleaseFast -target x86_64-native -mcpu baseline -Mtool=src/tool.zig \
  -femit-bin=/tmp/bench-concurrent-all
/tmp/bench-concurrent-all --max 10000000000
```

[All tool benchmarks](README.md)
