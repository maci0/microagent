# All 28 Built-In Tools Concurrent — 1 → 1B Scaling Benchmark (28B Aggregate)

![All 28 built-in tools concurrent 1 to 1B benchmark](../charts/tools/concurrent-all.svg)

- **Workload:** All 28 built-in tools (`read`, `write`, `edit`, `multi_edit`, `todo`, `search`, `ast`, `git`, `bash`, `outline`, `fetch`, `image`, `subagent`, `lsp`, `glob`, `tree`, `read_many`, `diff`, `apply_patch`, `json_edit`, `memory`, `bg_process`, `file_ops`, `stat`, `find_symbol`, `think`, `http`, `ask_user`) running simultaneously on 28 OS threads, synchronized at a futex start barrier per scale step (`Zig 0.17.1`, `ReleaseFast`, `x86_64` Linux, 2 vCPU).
- **28B wall-clock time (`1B` per tool × 28):** `24.25 s` (`24246.695 ms`)
- **28B aggregate throughput:** `1.15 GB/s` (peak `1.19 GB/s` at `10M` / `280M` aggregate)
- **Fastest / slowest tool at `1B`:** `write` (`1.71 ms`) / `json_edit` (`24.18 s`)
- **Combined 28-thread Peak RSS (`VmHWM`):** `12.09 MB` → `14.49 MB` (`14,488 kB`, bounded `O(1)` across 10 orders of magnitude)

## Full 1 → 1B Sweep Table (28 → 28B Aggregate)

| Scale / Tool | Aggregate Bytes | Wall-Clock (ms) | Aggregate (GB/s) | Fastest Tool (ms) | Slowest Tool (ms) | Combined Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | --- | --- | ---: |
| `1` | 28 (`28`) | 0.414 | 0.00 | `read_many` (0.000) | `json_edit` (0.219) | 12,088 kB (12.09 MB) |
| `10` | 280 (`280`) | 0.112 | 0.00 | `read_many` (0.000) | `json_edit` (0.012) | 12,096 kB (12.10 MB) |
| `100` | 2,800 (`2.8K`) | 0.098 | 0.03 | `read` (0.000) | `find_symbol` (0.011) | 12,104 kB (12.10 MB) |
| `1K` | 28,000 (`28K`) | 0.107 | 0.26 | `think` (0.000) | `json_edit` (0.028) | 12,104 kB (12.10 MB) |
| `10K` | 280,000 (`280K`) | 3.028 | 0.09 | `ast` (0.001) | `http` (0.631) | 12,148 kB (12.15 MB) |
| `100K` | 2,800,000 (`2.8M`) | 3.429 | 0.82 | `think` (0.005) | `json_edit` (1.605) | 12,556 kB (12.56 MB) |
| `1M` | 28,000,000 (`28M`) | 24.537 | 1.14 | `write` (0.005) | `json_edit` (16.810) | 14,400 kB (14.40 MB) |
| `10M` | 280,000,000 (`280M`) | 235.530 | 1.19 | `write` (0.025) | `json_edit` (195.707) | 14,488 kB (14.49 MB) |
| `100M` | 2,800,000,000 (`2.8B`) | 2394.857 | 1.17 | `write` (0.175) | `json_edit` (2334.649) | 14,488 kB (14.49 MB) |
| `1B` | 28,000,000,000 (`28B`) | 24246.695 | 1.15 | `write` (1.705) | `json_edit` (24177.435) | 14,488 kB (14.49 MB) |

## Per-Tool Concurrent Breakdown at `1B` (`28B` Aggregate)

| Tool | Concurrent Elapsed (ms) | Per-Tool Throughput (GB/s) | % of Wall-Clock |
| --- | ---: | ---: | ---: |
| `read` | 1608.931 | 0.62 | 6.64% |
| `write` | 1.705 | 586.45 | 0.01% |
| `edit` | 1459.107 | 0.69 | 6.02% |
| `multi_edit` | 3770.632 | 0.27 | 15.55% |
| `todo` | 9161.214 | 0.11 | 37.78% |
| `search` | 2.787 | 358.87 | 0.01% |
| `ast` | 2.231 | 448.26 | 0.01% |
| `git` | 109.705 | 9.12 | 0.45% |
| `bash` | 11002.147 | 0.09 | 45.38% |
| `outline` | 5391.098 | 0.19 | 22.23% |
| `fetch` | 7523.089 | 0.13 | 31.03% |
| `image` | 6333.444 | 0.16 | 26.12% |
| `subagent` | 715.375 | 1.40 | 2.95% |
| `lsp` | 7262.053 | 0.14 | 29.95% |
| `glob` | 3949.649 | 0.25 | 16.29% |
| `tree` | 1395.879 | 0.72 | 5.76% |
| `read_many` | 2695.025 | 0.37 | 11.12% |
| `diff` | 4833.421 | 0.21 | 19.93% |
| `apply_patch` | 6403.827 | 0.16 | 26.41% |
| `json_edit` | 24177.435 | 0.04 | 99.71% |
| `memory` | 1543.477 | 0.65 | 6.37% |
| `bg_process` | 935.352 | 1.07 | 3.86% |
| `file_ops` | 3178.132 | 0.31 | 13.11% |
| `stat` | 1785.815 | 0.56 | 7.37% |
| `find_symbol` | 6862.089 | 0.15 | 28.30% |
| `think` | 476.899 | 2.10 | 1.97% |
| `http` | 723.329 | 1.38 | 2.98% |
| `ask_user` | 936.352 | 1.07 | 3.86% |

## Reproduce

```sh
zig build-exe -OReleaseFast -target x86_64-native -mcpu baseline \
  --dep tool -Mroot=bench/concurrent_all.zig \
  -OReleaseFast -target x86_64-native -mcpu baseline -Mtool=src/tool.zig \
  -femit-bin=/tmp/bench-concurrent-all
/tmp/bench-concurrent-all --max 1000000000
```

[All tool benchmarks](README.md)
