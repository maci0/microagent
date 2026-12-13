# All 28 Built-In Tools Concurrent — 1 → 10B Scaling Benchmark (280B Aggregate)

![All 28 built-in tools concurrent 1 to 10B benchmark](../charts/tools/concurrent-all.svg)

- **Workload:** All 28 built-in tools (`read`, `write`, `edit`, `multi_edit`, `todo`, `search`, `ast`, `git`, `bash`, `outline`, `fetch`, `image`, `subagent`, `lsp`, `glob`, `tree`, `read_many`, `diff`, `apply_patch`, `json_edit`, `memory`, `bg_process`, `file_ops`, `stat`, `find_symbol`, `think`, `http`, `ask_user`) running simultaneously on 28 OS threads, synchronized at a futex start barrier per scale step (`Zig 0.17.1`, `ReleaseFast`, `x86_64` Linux, 2 vCPU).
- **280B wall-clock time (`10B` per tool × 28):** `38.88 s` (`38881.109 ms`)
- **280B aggregate throughput:** `7.20 GB/s` (peak `7.20 GB/s` at `10B` / `280B` aggregate)
- **Fastest / slowest tool at `10B`:** `write` (`205.9 ms`) / `fetch` (`38.88 s`)
- **Combined 28-thread Peak RSS (`VmHWM`):** `12.07 MB` → `14.44 MB` (`14,440 kB`, bounded `O(1)` across 11 orders of magnitude)

## Full 1 → 10B Sweep Table (28 → 280B Aggregate)

| Scale / Tool | Aggregate Bytes | Wall-Clock (ms) | Aggregate (GB/s) | Fastest Tool (ms) | Slowest Tool (ms) | Combined Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | --- | --- | ---: |
| `1` | 28 (`28`) | 0.311 | 0.00 | `memory` (0.000) | `write` (0.017) | 12,072 kB (12.07 MB) |
| `10` | 280 (`280`) | 0.143 | 0.00 | `bg_process` (0.000) | `git` (0.008) | 12,084 kB (12.08 MB) |
| `100` | 2,800 (`2.8K`) | 0.175 | 0.02 | `tree` (0.000) | `search` (0.038) | 12,092 kB (12.09 MB) |
| `1K` | 28,000 (`28K`) | 0.231 | 0.12 | `read_many` (0.001) | `diff` (0.008) | 12,092 kB (12.09 MB) |
| `10K` | 280,000 (`280K`) | 0.963 | 0.29 | `ast` (0.001) | `ask_user` (0.710) | 12,116 kB (12.12 MB) |
| `100K` | 2,800,000 (`2.8M`) | 1.549 | 1.81 | `write` (0.005) | `http` (1.161) | 12,548 kB (12.55 MB) |
| `1M` | 28,000,000 (`28M`) | 5.056 | 5.54 | `write` (0.005) | `multi_edit` (1.232) | 14,352 kB (14.35 MB) |
| `10M` | 280,000,000 (`280M`) | 44.659 | 6.27 | `write` (0.019) | `bash` (34.482) | 14,440 kB (14.44 MB) |
| `100M` | 2,800,000,000 (`2.8B`) | 424.926 | 6.59 | `write` (0.180) | `fetch` (414.422) | 14,440 kB (14.44 MB) |
| `1B` | 28,000,000,000 (`28B`) | 4051.946 | 6.91 | `write` (1.728) | `fetch` (4026.430) | 14,440 kB (14.44 MB) |
| `10B` | 280,000,000,000 (`280B`) | 38881.109 | 7.20 | `write` (205.927) | `fetch` (38875.564) | 14,440 kB (14.44 MB) |

## Per-Tool Concurrent Breakdown at `10B` (`280B` Aggregate)

| Tool | Concurrent Elapsed (ms) | Per-Tool Throughput (GB/s) | % of Wall-Clock |
| --- | ---: | ---: | ---: |
| `read` | 14801.889 | 0.68 | 38.07% |
| `write` | 205.927 | 48.56 | 0.53% |
| `edit` | 15129.520 | 0.66 | 38.91% |
| `multi_edit` | 29826.237 | 0.34 | 76.71% |
| `todo` | 22639.852 | 0.44 | 58.23% |
| `search` | 380.213 | 26.30 | 0.98% |
| `ast` | 290.972 | 34.37 | 0.75% |
| `git` | 1207.542 | 8.28 | 3.11% |
| `bash` | 37404.213 | 0.27 | 96.20% |
| `outline` | 24402.889 | 0.41 | 62.76% |
| `fetch` | 38875.564 | 0.26 | 99.99% |
| `image` | 31355.420 | 0.32 | 80.64% |
| `subagent` | 6888.662 | 1.45 | 17.72% |
| `lsp` | 28940.730 | 0.35 | 74.43% |
| `glob` | 30072.062 | 0.33 | 77.34% |
| `tree` | 10952.410 | 0.91 | 28.17% |
| `read_many` | 24458.125 | 0.41 | 62.90% |
| `diff` | 32984.233 | 0.30 | 84.83% |
| `apply_patch` | 14939.486 | 0.67 | 38.42% |
| `json_edit` | 21734.444 | 0.46 | 55.90% |
| `memory` | 18928.685 | 0.53 | 48.68% |
| `bg_process` | 9141.194 | 1.09 | 23.51% |
| `file_ops` | 21131.174 | 0.47 | 54.35% |
| `stat` | 19183.154 | 0.52 | 49.34% |
| `find_symbol` | 23625.203 | 0.42 | 60.76% |
| `think` | 4972.287 | 2.01 | 12.79% |
| `http` | 8234.221 | 1.21 | 21.18% |
| `ask_user` | 10142.202 | 0.99 | 26.09% |

## Reproduce

```sh
zig build-exe -OReleaseFast -target x86_64-native -mcpu baseline \
  --dep tool -Mroot=bench/concurrent_all.zig \
  -OReleaseFast -target x86_64-native -mcpu baseline -Mtool=src/tool.zig \
  -femit-bin=/tmp/bench-concurrent-all
/tmp/bench-concurrent-all --max 10000000000
```

[All tool benchmarks](README.md)
