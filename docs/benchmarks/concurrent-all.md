# All 28 Built-In Tools Concurrent — 1 → 10B Scaling Benchmark (280B Aggregate)

![All 28 built-in tools concurrent 1 to 10B benchmark](../charts/tools/concurrent-all.svg)

- **Workload:** All 28 built-in tools (`read`, `write`, `edit`, `multi_edit`, `todo`, `search`, `ast`, `git`, `bash`, `outline`, `fetch`, `image`, `subagent`, `lsp`, `glob`, `tree`, `read_many`, `diff`, `apply_patch`, `json_edit`, `memory`, `bg_process`, `file_ops`, `stat`, `find_symbol`, `think`, `http`, `ask_user`) running simultaneously on 28 OS threads, synchronized at a futex start barrier per scale step (`Zig 0.17.1`, `ReleaseFast`, `x86_64` Linux, 2 vCPU).
- **280B wall-clock time (`10B` per tool × 28):** `29.46 s` (`29460.434 ms`)
- **280B aggregate throughput:** `9.50 GB/s` (peak `9.50 GB/s` at `10B` / `280B` aggregate)
- **Fastest / slowest tool at `10B`:** `write` (`213.3 ms`) / `fetch` (`29.46 s`)
- **Combined 28-thread Peak RSS (`VmHWM`):** `11.93 MB` → `14.30 MB` (`14,296 kB`, bounded `O(1)` across 11 orders of magnitude)

## Full 1 → 10B Sweep Table (28 → 280B Aggregate)

| Scale / Tool | Aggregate Bytes | Wall-Clock (ms) | Aggregate (GB/s) | Fastest Tool (ms) | Slowest Tool (ms) | Combined Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | --- | --- | ---: |
| `1` | 28 (`28`) | 0.393 | 0.00 | `memory` (0.000) | `outline` (0.237) | 11,928 kB (11.93 MB) |
| `10` | 280 (`280`) | 0.228 | 0.00 | `tree` (0.000) | `git` (0.007) | 11,940 kB (11.94 MB) |
| `100` | 2,800 (`2.8K`) | 0.188 | 0.01 | `read_many` (0.000) | `find_symbol` (0.010) | 11,948 kB (11.95 MB) |
| `1K` | 28,000 (`28K`) | 0.192 | 0.15 | `read_many` (0.000) | `diff` (0.005) | 11,948 kB (11.95 MB) |
| `10K` | 280,000 (`280K`) | 0.949 | 0.29 | `read_many` (0.001) | `http` (0.647) | 11,972 kB (11.97 MB) |
| `100K` | 2,800,000 (`2.8M`) | 1.409 | 1.99 | `write` (0.005) | `image` (0.496) | 12,364 kB (12.36 MB) |
| `1M` | 28,000,000 (`28M`) | 4.189 | 6.68 | `write` (0.005) | `think` (2.811) | 14,208 kB (14.21 MB) |
| `10M` | 280,000,000 (`280M`) | 30.421 | 9.20 | `ast` (0.025) | `fetch` (22.683) | 14,296 kB (14.30 MB) |
| `100M` | 2,800,000,000 (`2.8B`) | 306.240 | 9.14 | `write` (0.182) | `fetch` (297.033) | 14,296 kB (14.30 MB) |
| `1B` | 28,000,000,000 (`28B`) | 2949.870 | 9.49 | `ast` (2.310) | `fetch` (2926.936) | 14,296 kB (14.30 MB) |
| `10B` | 280,000,000,000 (`280B`) | 29460.434 | 9.50 | `write` (213.274) | `fetch` (29455.459) | 14,296 kB (14.30 MB) |

## Per-Tool Concurrent Breakdown at `10B` (`280B` Aggregate)

| Tool | Concurrent Elapsed (ms) | Per-Tool Throughput (GB/s) | % of Wall-Clock |
| --- | ---: | ---: | ---: |
| `read` | 14374.155 | 0.70 | 48.79% |
| `write` | 213.274 | 46.89 | 0.72% |
| `edit` | 9365.137 | 1.07 | 31.79% |
| `multi_edit` | 19398.118 | 0.52 | 65.84% |
| `todo` | 20575.246 | 0.49 | 69.84% |
| `search` | 380.683 | 26.27 | 1.29% |
| `ast` | 266.297 | 37.55 | 0.90% |
| `git` | 1184.529 | 8.44 | 4.02% |
| `bash` | 22191.018 | 0.45 | 75.32% |
| `outline` | 21740.217 | 0.46 | 73.79% |
| `fetch` | 29455.459 | 0.34 | 99.98% |
| `image` | 23829.472 | 0.42 | 80.89% |
| `subagent` | 6888.874 | 1.45 | 23.38% |
| `lsp` | 19753.165 | 0.51 | 67.05% |
| `glob` | 19762.271 | 0.51 | 67.08% |
| `tree` | 15396.038 | 0.65 | 52.26% |
| `read_many` | 7642.559 | 1.31 | 25.94% |
| `diff` | 13974.276 | 0.72 | 47.43% |
| `apply_patch` | 14035.031 | 0.71 | 47.64% |
| `json_edit` | 20798.836 | 0.48 | 70.60% |
| `memory` | 17518.403 | 0.57 | 59.46% |
| `bg_process` | 8959.918 | 1.12 | 30.41% |
| `file_ops` | 19985.656 | 0.50 | 67.84% |
| `stat` | 18088.370 | 0.55 | 61.40% |
| `find_symbol` | 21090.245 | 0.47 | 71.59% |
| `think` | 5124.559 | 1.95 | 17.39% |
| `http` | 7128.651 | 1.40 | 24.20% |
| `ask_user` | 9446.753 | 1.06 | 32.07% |

## Reproduce

```sh
zig build-exe -OReleaseFast -target x86_64-native -mcpu baseline \
  --dep tool -Mroot=bench/concurrent_all.zig \
  -OReleaseFast -target x86_64-native -mcpu baseline -Mtool=src/tool.zig \
  -femit-bin=/tmp/bench-concurrent-all
/tmp/bench-concurrent-all --max 10000000000
```

[All tool benchmarks](README.md)
