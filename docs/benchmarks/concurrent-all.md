# All 28 Built-In Tools Concurrent — 1 → 10B Scaling Benchmark (280B Aggregate)

![All 28 built-in tools concurrent 1 to 10B benchmark](../charts/tools/concurrent-all.svg)

- **Workload:** All 28 built-in tools (`read`, `write`, `edit`, `multi_edit`, `todo`, `search`, `ast`, `git`, `bash`, `outline`, `fetch`, `image`, `subagent`, `lsp`, `glob`, `tree`, `read_many`, `diff`, `apply_patch`, `json_edit`, `memory`, `bg_process`, `file_ops`, `stat`, `find_symbol`, `think`, `http`, `ask_user`) running simultaneously on 28 OS threads, synchronized at a futex start barrier per scale step (`Zig 0.17.1`, `ReleaseFast`, `x86_64` Linux, 2 vCPU).
- **280B wall-clock time (`10B` per tool × 28):** `36.51 s` (`36506.769 ms`)
- **280B aggregate throughput:** `7.67 GB/s` (peak `7.88 GB/s` at `100M` / `2.8B` aggregate)
- **Fastest / slowest tool at `10B`:** `write` (`225.2 ms`) / `fetch` (`36.49 s`)
- **Combined 28-thread Peak RSS (`VmHWM`):** `11.91 MB` → `14.28 MB` (`14,276 kB`, bounded `O(1)` across 11 orders of magnitude)

## Full 1 → 10B Sweep Table (28 → 280B Aggregate)

| Scale / Tool | Aggregate Bytes | Wall-Clock (ms) | Aggregate (GB/s) | Fastest Tool (ms) | Slowest Tool (ms) | Combined Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | --- | --- | ---: |
| `1` | 28 (`28`) | 0.290 | 0.00 | `read` (0.000) | `fetch` (0.085) | 11,908 kB (11.91 MB) |
| `10` | 280 (`280`) | 0.222 | 0.00 | `read` (0.000) | `git` (0.011) | 11,920 kB (11.92 MB) |
| `100` | 2,800 (`2.8K`) | 0.317 | 0.01 | `tree` (0.000) | `find_symbol` (0.151) | 11,928 kB (11.93 MB) |
| `1K` | 28,000 (`28K`) | 0.240 | 0.12 | `read` (0.000) | `diff` (0.008) | 11,928 kB (11.93 MB) |
| `10K` | 280,000 (`280K`) | 1.095 | 0.26 | `read` (0.002) | `lsp` (0.569) | 11,952 kB (11.95 MB) |
| `100K` | 2,800,000 (`2.8M`) | 1.329 | 2.11 | `write` (0.005) | `tree` (0.536) | 12,344 kB (12.34 MB) |
| `1M` | 28,000,000 (`28M`) | 4.858 | 5.76 | `ast` (0.005) | `fetch` (1.072) | 14,188 kB (14.19 MB) |
| `10M` | 280,000,000 (`280M`) | 45.466 | 6.16 | `write` (0.022) | `fetch` (42.649) | 14,276 kB (14.28 MB) |
| `100M` | 2,800,000,000 (`2.8B`) | 355.189 | 7.88 | `write` (0.173) | `fetch` (346.205) | 14,276 kB (14.28 MB) |
| `1B` | 28,000,000,000 (`28B`) | 3614.594 | 7.75 | `write` (1.741) | `fetch` (3537.023) | 14,276 kB (14.28 MB) |
| `10B` | 280,000,000,000 (`280B`) | 36506.769 | 7.67 | `write` (225.250) | `fetch` (36488.009) | 14,276 kB (14.28 MB) |

## Per-Tool Concurrent Breakdown at `10B` (`280B` Aggregate)

| Tool | Concurrent Elapsed (ms) | Per-Tool Throughput (GB/s) | % of Wall-Clock |
| --- | ---: | ---: | ---: |
| `read` | 15387.211 | 0.65 | 42.15% |
| `write` | 225.250 | 44.40 | 0.62% |
| `edit` | 10324.369 | 0.97 | 28.28% |
| `multi_edit` | 20533.164 | 0.49 | 56.24% |
| `todo` | 23556.967 | 0.42 | 64.53% |
| `search` | 376.406 | 26.57 | 1.03% |
| `ast` | 274.358 | 36.45 | 0.75% |
| `git` | 1240.121 | 8.06 | 3.40% |
| `bash` | 26048.613 | 0.38 | 71.35% |
| `outline` | 24999.791 | 0.40 | 68.48% |
| `fetch` | 36488.009 | 0.27 | 99.95% |
| `image` | 30972.191 | 0.32 | 84.84% |
| `subagent` | 7138.452 | 1.40 | 19.55% |
| `lsp` | 27577.840 | 0.36 | 75.54% |
| `glob` | 29155.436 | 0.34 | 79.86% |
| `tree` | 11378.614 | 0.88 | 31.17% |
| `read_many` | 24657.031 | 0.41 | 67.54% |
| `diff` | 31211.914 | 0.32 | 85.50% |
| `apply_patch` | 15453.308 | 0.65 | 42.33% |
| `json_edit` | 21533.943 | 0.46 | 58.99% |
| `memory` | 15093.146 | 0.66 | 41.34% |
| `bg_process` | 9483.214 | 1.05 | 25.98% |
| `file_ops` | 21366.372 | 0.47 | 58.53% |
| `stat` | 17732.508 | 0.56 | 48.57% |
| `find_symbol` | 24113.369 | 0.41 | 66.05% |
| `think` | 5387.280 | 1.86 | 14.76% |
| `http` | 7633.450 | 1.31 | 20.91% |
| `ask_user` | 10237.710 | 0.98 | 28.04% |

## Reproduce

```sh
zig build-exe -OReleaseFast -target x86_64-native -mcpu baseline \
  --dep tool -Mroot=bench/concurrent_all.zig \
  -OReleaseFast -target x86_64-native -mcpu baseline -Mtool=src/tool.zig \
  -femit-bin=/tmp/bench-concurrent-all
/tmp/bench-concurrent-all --max 10000000000
```

[All tool benchmarks](README.md)
