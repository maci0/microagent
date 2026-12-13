# Core Engine — 1 → 100B Scaling Benchmarks

![Core engine 1 to 100B benchmarks](../charts/tools/core-100b.svg)

All 6 core engine hotpaths swept across 12 orders of magnitude (`1` → `100B` bytes, 10x steps) on `x86_64` Linux (`ReleaseFast`) via [`bench/scale.zig`](../../bench/scale.zig).

## 100B Summary

| Kernel | Symbol | 100B Elapsed | 100B Throughput | Peak Throughput | Peak RSS (`VmHWM`) |
| --- | --- | ---: | ---: | ---: | ---: |
| `compact` | `conversation.ToolIndex.compact` | 2.60 s | 38.40 GB/s | 1923.1 GB/s (100K) | 10,260 kB (10.26 MB) |
| `terminal_safe` | `chat.terminalSafe` | 10.25 s | 9.75 GB/s | 25.28 GB/s (10M) | 1,960 kB (1.96 MB) |
| `write_json_content` | `chat.writeJsonContent` | 11.68 s | 8.56 GB/s | 18.95 GB/s (10M) | 1,976 kB (1.98 MB) |
| `terminal_safe_answer` | `chat.terminalSafeAnswer` | 13.85 s | 7.22 GB/s | 20.68 GB/s (10M) | 1,956 kB (1.96 MB) |
| `sse_content` | `stream.applyFrame (49 B content frame)` | 175.82 s | 0.57 GB/s | 1.29 GB/s (10K) | 1,636 kB (1.64 MB) |
| `sse_tool_args` | `stream.applyFrame (120 B tool-arg frame)` | 352.34 s | 0.28 GB/s | 0.50 GB/s (100K) | 952 kB (0.95 MB) |

## `compact` (`conversation.ToolIndex.compact`)

Conversation history tool-result compaction across 1 -> 100B bytes.

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.0002 | 0.18 | 7,160 kB (7.16 MB) |
| `10` | 10 | 0.0003 | 0.11 | 7,160 kB (7.16 MB) |
| `100` | 100 | 0.0001 | 1.93 | 7,160 kB (7.16 MB) |
| `1K` | 1,000 | 0.0001 | 9.10 | 7,160 kB (7.16 MB) |
| `10K` | 10,000 | 0.0001 | 178.57 | 7,160 kB (7.16 MB) |
| `100K` | 100,000 | 0.0001 | 1923.08 | 7,160 kB (7.16 MB) |
| `1M` | 1,000,000 | 0.0265 | 40.01 | 7,160 kB (7.16 MB) |
| `10M` | 10,000,000 | 0.2017 | 62.86 | 10,260 kB (10.26 MB) |
| `100M` | 100,000,000 | 0.8725 | 116.25 | 10,260 kB (10.26 MB) |
| `1B` | 1,000,000,000 | 13.0851 | 76.55 | 10,260 kB (10.26 MB) |
| `10B` | 10,000,000,000 | 286.0102 | 34.98 | 10,260 kB (10.26 MB) |
| `100B` | 100,000,000,000 | 2604.5323 | 38.40 | 10,260 kB (10.26 MB) |

## `terminal_safe` (`chat.terminalSafe`)

SIMD terminal-escape sanitization for raw output streams.

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.0002 | 0.00 | 1,956 kB (1.96 MB) |
| `10` | 10 | 0.0001 | 0.12 | 1,960 kB (1.96 MB) |
| `100` | 100 | 0.0001 | 1.28 | 1,960 kB (1.96 MB) |
| `1K` | 1,000 | 0.0001 | 8.62 | 1,960 kB (1.96 MB) |
| `10K` | 10,000 | 0.0010 | 10.16 | 1,960 kB (1.96 MB) |
| `100K` | 100,000 | 0.0051 | 19.42 | 1,960 kB (1.96 MB) |
| `1M` | 1,000,000 | 0.0447 | 22.36 | 1,960 kB (1.96 MB) |
| `10M` | 10,000,000 | 0.3955 | 25.28 | 1,960 kB (1.96 MB) |
| `100M` | 100,000,000 | 12.1428 | 8.24 | 1,960 kB (1.96 MB) |
| `1B` | 1,000,000,000 | 122.8781 | 8.14 | 1,960 kB (1.96 MB) |
| `10B` | 10,000,000,000 | 869.4377 | 11.50 | 1,960 kB (1.96 MB) |
| `100B` | 100,000,000,000 | 10254.5081 | 9.75 | 1,960 kB (1.96 MB) |

## `write_json_content` (`chat.writeJsonContent`)

SIMD JSON string escaping and chunked writer for LLM request payloads.

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.0003 | 0.00 | 1,960 kB (1.96 MB) |
| `10` | 10 | 0.0001 | 0.07 | 1,964 kB (1.96 MB) |
| `100` | 100 | 0.0001 | 0.69 | 1,964 kB (1.96 MB) |
| `1K` | 1,000 | 0.0031 | 0.33 | 1,968 kB (1.97 MB) |
| `10K` | 10,000 | 0.0060 | 1.66 | 1,976 kB (1.98 MB) |
| `100K` | 100,000 | 0.0080 | 12.49 | 1,976 kB (1.98 MB) |
| `1M` | 1,000,000 | 0.0625 | 16.01 | 1,976 kB (1.98 MB) |
| `10M` | 10,000,000 | 0.5278 | 18.95 | 1,976 kB (1.98 MB) |
| `100M` | 100,000,000 | 8.6056 | 11.62 | 1,976 kB (1.98 MB) |
| `1B` | 1,000,000,000 | 90.2737 | 11.08 | 1,976 kB (1.98 MB) |
| `10B` | 10,000,000,000 | 1107.2538 | 9.03 | 1,976 kB (1.98 MB) |
| `100B` | 100,000,000,000 | 11678.9091 | 8.56 | 1,976 kB (1.98 MB) |

## `terminal_safe_answer` (`chat.terminalSafeAnswer`)

SIMD terminal-escape sanitization for streaming assistant answers.

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.0001 | 0.01 | 1,952 kB (1.95 MB) |
| `10` | 10 | 0.0002 | 0.05 | 1,956 kB (1.96 MB) |
| `100` | 100 | 0.0001 | 1.16 | 1,956 kB (1.96 MB) |
| `1K` | 1,000 | 0.0002 | 5.46 | 1,956 kB (1.96 MB) |
| `10K` | 10,000 | 0.0009 | 11.51 | 1,956 kB (1.96 MB) |
| `100K` | 100,000 | 0.0087 | 11.47 | 1,956 kB (1.96 MB) |
| `1M` | 1,000,000 | 0.0712 | 14.05 | 1,956 kB (1.96 MB) |
| `10M` | 10,000,000 | 0.4836 | 20.68 | 1,956 kB (1.96 MB) |
| `100M` | 100,000,000 | 9.2661 | 10.79 | 1,956 kB (1.96 MB) |
| `1B` | 1,000,000,000 | 98.9834 | 10.10 | 1,956 kB (1.96 MB) |
| `10B` | 10,000,000,000 | 1287.7516 | 7.77 | 1,956 kB (1.96 MB) |
| `100B` | 100,000,000,000 | 13854.6568 | 7.22 | 1,956 kB (1.96 MB) |

## `sse_content` (`stream.applyFrame (49 B content frame)`)

SSE JSON delta frame parser for streaming text content tokens.

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Frames/s | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.0003 | 0.17 | 3.45 M/s | 944 kB (0.94 MB) |
| `10` | 10 | 0.0001 | 0.36 | 7.41 M/s | 944 kB (0.94 MB) |
| `100` | 100 | 0.0002 | 0.61 | 12.40 M/s | 944 kB (0.94 MB) |
| `1K` | 1,000 | 0.0009 | 1.14 | 23.18 M/s | 944 kB (0.94 MB) |
| `10K` | 10,000 | 0.0078 | 1.29 | 26.24 M/s | 944 kB (0.94 MB) |
| `100K` | 100,000 | 0.0931 | 1.07 | 21.93 M/s | 956 kB (0.96 MB) |
| `1M` | 1,000,000 | 0.9905 | 1.01 | 20.60 M/s | 1,152 kB (1.15 MB) |
| `10M` | 10,000,000 | 24.5089 | 0.41 | 8.33 M/s | 1,636 kB (1.64 MB) |
| `100M` | 100,000,000 | 228.9045 | 0.44 | 8.92 M/s | 1,636 kB (1.64 MB) |
| `1B` | 1,000,000,000 | 2038.6002 | 0.49 | 10.01 M/s | 1,636 kB (1.64 MB) |
| `10B` | 10,000,000,000 | 20266.6431 | 0.49 | 10.07 M/s | 1,636 kB (1.64 MB) |
| `100B` | 100,000,000,000 | 175821.7518 | 0.57 | 11.61 M/s | 1,636 kB (1.64 MB) |

## `sse_tool_args` (`stream.applyFrame (120 B tool-arg frame)`)

SSE JSON delta frame parser for streaming tool-call argument chunks.

| Scale | Bytes | Elapsed (ms) | Throughput (GB/s) | Frames/s | Peak RSS (`VmHWM`) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `1` | 1 | 0.0005 | 0.27 | 2.22 M/s | 948 kB (0.95 MB) |
| `10` | 10 | 0.0005 | 0.27 | 2.21 M/s | 952 kB (0.95 MB) |
| `100` | 100 | 0.0004 | 0.29 | 2.46 M/s | 952 kB (0.95 MB) |
| `1K` | 1,000 | 0.0024 | 0.44 | 3.70 M/s | 952 kB (0.95 MB) |
| `10K` | 10,000 | 0.0204 | 0.49 | 4.11 M/s | 952 kB (0.95 MB) |
| `100K` | 100,000 | 0.2003 | 0.50 | 4.16 M/s | 952 kB (0.95 MB) |
| `1M` | 1,000,000 | 2.0615 | 0.49 | 4.04 M/s | 952 kB (0.95 MB) |
| `10M` | 10,000,000 | 69.2025 | 0.14 | 1.20 M/s | 952 kB (0.95 MB) |
| `100M` | 100,000,000 | 562.0273 | 0.18 | 1.48 M/s | 952 kB (0.95 MB) |
| `1B` | 1,000,000,000 | 5454.9421 | 0.18 | 1.53 M/s | 952 kB (0.95 MB) |
| `10B` | 10,000,000,000 | 52921.5453 | 0.19 | 1.57 M/s | 952 kB (0.95 MB) |
| `100B` | 100,000,000,000 | 352343.3941 | 0.28 | 2.37 M/s | 952 kB (0.95 MB) |

## Reproduce

```sh
zig build-exe -OReleaseFast \
  --dep chat --dep stream --dep conversation \
  -Mroot=bench/scale.zig \
  -Mchat=src/chat.zig \
  --dep chat.zig=chat -Mnet=src/net.zig \
  --dep chat.zig=chat --dep net.zig=net -Mskill=src/skill.zig \
  --dep chat.zig=chat -Mstream=src/stream.zig \
  --dep chat.zig=chat --dep net.zig=net --dep skill.zig=skill -Mconversation=src/conversation.zig \
  -femit-bin=/tmp/bench-core-100b
/tmp/bench-core-100b
```

[All tool benchmarks](README.md)
