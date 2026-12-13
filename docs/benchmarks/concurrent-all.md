# All 28 Built-In Tools Concurrent — 1 → 1B Scaling Benchmark (28B Aggregate)

![All 28 built-in tools concurrent 1 to 1B benchmark](../charts/tools/concurrent-all.svg)

- **Workload:** All 28 built-in tools (`read`, `write`, `edit`, `multi_edit`, `todo`, `search`, `ast`, `git`, `bash`, `outline`, `fetch`, `image`, `subagent`, `lsp`, `glob`, `tree`, `read_many`, `diff`, `apply_patch`, `json_edit`, `memory`, `bg_process`, `file_ops`, `stat`, `find_symbol`, `think`, `http`, `ask_user`) running simultaneously on 28 OS threads, synchronized at a futex start barrier per scale step (`Zig 0.17.1`, `ReleaseFast`, `x86_64` Linux, 2 vCPU).
- **28B wall-clock time (`1B` per tool × 28):** `6.30 s` (`6299.598 ms`)
- **28B aggregate throughput:** `4.44 GB/s` (peak `4.50 GB/s` at `10M` / `280M` aggregate)
- **Fastest / slowest tool at `1B`:** `ast` (`1.94 ms`) / `bash` (`6.28 s`)
- **Combined 28-thread Peak RSS (`VmHWM`):** `12.13 MB` → `14.50 MB` (`14,496 kB`, bounded `O(1)` across 10 orders of magnitude)

## Full 1 → 1B Sweep Table (28 → 28B Aggregate)

| Scale / Tool | Aggregate Bytes | Wall-Clock (ms) | Aggregate (GB/s) | Fastest Tool (ms) | Slowest Tool (ms) | Combined Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | --- | --- | ---: |
| `1` | 28 (`28`) | 0.469 | 0.00 | `git` (0.003) | `json_edit` (0.136) | 12,132 kB (12.13 MB) |
| `10` | 280 (`280`) | 0.180 | 0.00 | `think` (0.000) | `lsp` (0.061) | 12,140 kB (12.14 MB) |
| `100` | 2,800 (`2.8K`) | 0.289 | 0.01 | `think` (0.000) | `find_symbol` (0.009) | 12,148 kB (12.15 MB) |
| `1K` | 28,000 (`28K`) | 0.160 | 0.17 | `tree` (0.000) | `json_edit` (0.096) | 12,148 kB (12.15 MB) |
| `10K` | 280,000 (`280K`) | 0.997 | 0.28 | `think` (0.001) | `subagent` (0.925) | 12,172 kB (12.17 MB) |
| `100K` | 2,800,000 (`2.8M`) | 2.040 | 1.37 | `think` (0.003) | `http` (1.604) | 12,564 kB (12.56 MB) |
| `1M` | 28,000,000 (`28M`) | 7.903 | 3.54 | `ast` (0.005) | `bash` (5.308) | 14,408 kB (14.41 MB) |
| `10M` | 280,000,000 (`280M`) | 62.185 | 4.50 | `write` (0.023) | `bash` (56.914) | 14,496 kB (14.50 MB) |
| `100M` | 2,800,000,000 (`2.8B`) | 635.856 | 4.40 | `write` (0.191) | `bash` (611.286) | 14,496 kB (14.50 MB) |
| `1B` | 28,000,000,000 (`28B`) | 6299.598 | 4.44 | `ast` (1.943) | `bash` (6278.969) | 14,496 kB (14.50 MB) |

## Per-Tool Concurrent Breakdown at `1B` (`28B` Aggregate)

| Tool | Concurrent Elapsed (ms) | Per-Tool Throughput (GB/s) | % of Wall-Clock |
| --- | ---: | ---: | ---: |
| `read` | 742.912 | 1.35 | 11.79% |
| `write` | 1.975 | 506.38 | 0.03% |
| `edit` | 1109.517 | 0.90 | 17.61% |
| `multi_edit` | 2605.309 | 0.38 | 41.36% |
| `todo` | 5862.110 | 0.17 | 93.06% |
| `search` | 2.072 | 482.58 | 0.03% |
| `ast` | 1.943 | 514.71 | 0.03% |
| `git` | 92.620 | 10.80 | 1.47% |
| `bash` | 6278.969 | 0.16 | 99.67% |
| `outline` | 3871.506 | 0.26 | 61.46% |
| `fetch` | 5096.671 | 0.20 | 80.90% |
| `image` | 4337.607 | 0.23 | 68.86% |
| `subagent` | 436.456 | 2.29 | 6.93% |
| `lsp` | 4919.069 | 0.20 | 78.09% |
| `glob` | 2842.920 | 0.35 | 45.13% |
| `tree` | 1064.422 | 0.94 | 16.90% |
| `read_many` | 1996.113 | 0.50 | 31.69% |
| `diff` | 2872.698 | 0.35 | 45.60% |
| `apply_patch` | 935.679 | 1.07 | 14.85% |
| `json_edit` | 1798.999 | 0.56 | 28.56% |
| `memory` | 1378.801 | 0.73 | 21.89% |
| `bg_process` | 697.300 | 1.43 | 11.07% |
| `file_ops` | 1999.514 | 0.50 | 31.74% |
| `stat` | 686.488 | 1.46 | 10.90% |
| `find_symbol` | 1809.317 | 0.55 | 28.72% |
| `think` | 253.769 | 3.94 | 4.03% |
| `http` | 457.287 | 2.19 | 7.26% |
| `ask_user` | 639.123 | 1.56 | 10.15% |

## Reproduce

```sh
zig build-exe -OReleaseFast -target x86_64-native -mcpu baseline \
  --dep tool -Mroot=bench/concurrent_all.zig \
  -OReleaseFast -target x86_64-native -mcpu baseline -Mtool=src/tool.zig \
  -femit-bin=/tmp/bench-concurrent-all
/tmp/bench-concurrent-all --max 1000000000
```

[All tool benchmarks](README.md)
