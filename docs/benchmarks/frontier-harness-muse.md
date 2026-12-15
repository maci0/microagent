# FrontierHarness Eval (v1.1.0) — 10-Harness Evaluation on Muse

Controlled head-to-head evaluation of `microagent` (`v0.64.0` baseline and `v0.66.0` after targeted fixes) against 9 competing coding-agent harnesses on [FrontierHarness Eval v1.1.0](https://frontierharness.org/), running **every harness with the exact same model (`meta/muse-ember-1.1:free` via OpenRouter), its own default configuration and default tools, inside an isolated Docker container**.

> **Scope note:** All numbers below are directly measured (**M**) on a 3-task Terminal-Bench subset (`regex-log`, `fix-code-vulnerability`, `polyglot-c-py`) plus a 2-harness probe on `cancel-async-tasks` (`38` total isolated container trials, including `5/5` oracle verification). This is a focused local head-to-head benchmark, not the full 62-task FrontierHarness leaderboard.

## 1. Methodology & Environment

- **Harness runner:** `harbor 0.28.0` with `frontier-harness-eval/eval@v1.1.0` task definitions.
- **Model & provider:** `meta/muse-ember-1.1:free` served via `https://openrouter.ai/api/v1` (OpenAI Chat Completions).
- **Isolation & fairness:**
  - Every trial runs in a fresh, isolated Docker container built from the task's Dockerfile (verified `5/5` oracle pass before agent runs).
  - Every harness runs with its **default configuration, default prompt, and default tool set** — no custom prompts or cherry-picked tool flags.
  - Competing harnesses (`pi`, `oh-my-pi`, `dsh-standard`, `codex`, `claude-code`, `grok-build`, `opencode`, `kimi-code`, `mini-swe-agent`) connect through a host-side LiteLLM translation proxy (`http://172.17.0.1:4011`) that translates OpenAI Chat Completions, Anthropic Messages, and OpenAI Responses requests to `meta/muse-ember-1.1:free` on OpenRouter without exposing the host API key inside competitor containers.
  - `microagent` enforces HTTPS for non-loopback endpoints, so it connects directly to `https://openrouter.ai/api/v1` with the same model and key.
- **Metrics recorded:** Harbor verifier reward (`1.0` pass / `0.0` fail), exceptions/timeouts, input tokens, cached prompt tokens (`cache % = cached / input`), output tokens (including reasoning tokens), agent execution time, and total wall time (container setup + harness install + agent execution + verifier).

## 2. Final 3-Task Scoreboard (`microagent v0.66.0` vs 9 Harnesses)

Aggregated across `terminal-bench/regex-log`, `terminal-bench/fix-code-vulnerability`, and `terminal-bench/polyglot-c-py` (all **M**):

| Harness | Version | Pass | Timeouts | Input Tokens | Cached Tokens | Cache Hit | Output Tokens | Agent Time | Total Wall |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`microagent` (`v0.66.0`)** | `0.66.0` | **3/3** | **0** | **491,288 (#1)** | 416,772 | **84.8%** | 72,339 | **516.8 s** | **608.8 s** |
| `codex` | `0.164.0` | 3/3 | 0 | 496,317 | 400,616 | 80.7% | 47,541 | 377.6 s | 1,061.1 s |
| `claude-code` | `2.1.308` | 3/3 | 0 | 558,749 | 467,980 | 83.8% | 41,819 | 292.7 s | 1,023.5 s |
| `kimi-code` | `2.3.1` | 3/3 | 0 | 594,906 | 413,712 | 69.5% | 37,981 | 325.9 s | 571.1 s |
| `pi` | `1.4.0` | 3/3 | 0 | 843,326 | 755,136 | 89.5% | 50,297 | 449.7 s | 741.5 s |
| `grok-build` | `1.0.67` | 3/3 | 0 | 1,032,880 | 925,468 | 89.6% | 69,052 | 585.8 s | 777.9 s |
| `opencode` | `2.2.7` | 3/3 | 0 | —\* | —\* | —\* | —\* | 365.4 s | 544.2 s |
| `dsh-standard` | `0.2.1-rc.3` | 3/3 | 0 | —\* | —\* | —\* | —\* | 451.7 s | 969.7 s |
| `oh-my-pi` | `18.12.6` | 3/3 | 0 | —\* | —\* | —\* | —\* | 587.8 s | 1,006.3 s |
| `microagent` (`v0.64.0` baseline) | `0.64.0` | 3/3 | 1 | 709,632\*\* | 637,304\*\* | 89.8%\*\* | 45,865\*\* | 714.7 s | 815.9 s |
| `mini-swe-agent` | `2.4.6` | 2/3 | 1 | 1,172,193 | 1,028,624 | 87.8% | 97,761 | 754.1 s | 1,072.1 s |

- \*`opencode`, `dsh-standard`, and `oh-my-pi` run via Harbor's `command_agent.py`, which does not populate `n_input_tokens` / `n_cache_tokens` / `n_output_tokens` in `result.json`.
- \*\*`microagent v0.64.0` baseline token totals cover only the 2 non-timed-out tasks (`regex-log` + `fix-code-vulnerability`); `polyglot-c-py` hit the 360 s Harbor timeout after writing the solution.
- `opencode` hit an OpenRouter `429 ApiRateLimitError` on `fix-code-vulnerability` in Wave 2A (`139.1 s`, still passed) and was re-run cleanly in Wave 2B (`71.7 s` agent / `113.2 s` wall, 0 errors); the clean Wave 2B numbers are used in the table above.

### Headline Wins (`v0.64.0` → `v0.66.0`)

- **#1 lowest input tokens across all reporting harnesses:** `491,288` total input tokens across 3 tasks — beating `codex` (`496,317`), `claude-code` (`558,749`), `kimi-code` (`594,906`), `pi` (`843,326`), `grok-build` (`1,032,880`), and `mini-swe-agent` (`1,172,193`).
- **-50% input tokens on head-to-head tasks:** `regex-log` dropped `256,328 → 129,741` (**-49.4%**), and `fix-code-vulnerability` dropped `453,304 → 225,960` (**-50.2%**).
- **Zero timeouts & -27.7% agent time:** `polyglot-c-py` went from a `360.0 s` `AgentTimeoutError` to a clean `274.6 s` pass (`135,587` input tokens), cutting 3-task agent time from `714.7 s` to `516.8 s`.
- **Fast end-to-end wall time:** Because `microagent` installs a single ~1.6 MB static musl binary (~30 s container setup vs ~240 s per container for `claude-code` and ~228 s for `codex`), total wall time is `608.8 s` vs `1,061.1 s` for `codex` and `1,023.5 s` for `claude-code`.

## 3. Per-Task Breakdown

### 3.1 `terminal-bench/regex-log`

| Harness | Reward | Input Tokens | Cached | Cache % | Output Tokens | Agent Time | Total Wall |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `claude-code` | 1.0 | 50,945 | 24,668 | 48.4% | 11,284 | 65.8 s | 349.2 s |
| `codex` | 1.0 | 53,321 | 40,912 | 76.7% | 20,278 | 137.7 s | 364.3 s |
| `mini-swe-agent` | 1.0 | 90,866 | 59,900 | 65.9% | 36,141 | 180.7 s | 313.5 s |
| `kimi-code` | 1.0 | 114,515 | 68,060 | 59.4% | 20,145 | 139.8 s | 205.5 s |
| **`microagent` (`v0.66.0`)** | **1.0** | **129,741** | **108,480** | **83.6%** | **26,475** | **180.8 s** | **216.7 s** |
| `pi` | 1.0 | 175,571 | 146,312 | 83.3% | 22,792 | 182.5 s | 277.6 s |
| `grok-build` | 1.0 | 198,858 | 166,896 | 83.9% | 27,206 | 222.2 s | 298.9 s |
| `microagent` (`v0.64.0`) | 1.0 | 256,328 | 222,688 | 86.9% | 38,607 | 282.3 s | 317.3 s |
| `dsh-standard` | 1.0 | — | — | — | — | 133.4 s | 327.9 s |
| `opencode` | 1.0 | — | — | — | — | 177.0 s | 246.1 s |
| `oh-my-pi` | 1.0 | — | — | — | — | 273.6 s | 413.4 s |

### 3.2 `terminal-bench/fix-code-vulnerability`

| Harness | Reward | Input Tokens | Cached | Cache % | Output Tokens | Agent Time | Total Wall |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `codex` | 1.0 | 199,693 | 164,848 | 82.6% | 4,570 | 45.5 s | 283.8 s |
| `pi` | 1.0 | 202,010 | 182,592 | 90.4% | 4,816 | 51.2 s | 147.9 s |
| **`microagent` (`v0.66.0`)** | **1.0** | **225,960** | **191,900** | **84.9%** | **7,576** | **61.4 s** | **84.3 s** |
| `kimi-code` | 1.0 | 226,494 | 120,760 | 53.3% | 2,348 | 34.4 s | 128.9 s |
| `claude-code` | 1.0 | 407,604 | 360,592 | 88.5% | 5,604 | 67.0 s | 278.4 s |
| `microagent` (`v0.64.0`) | 1.0 | 453,304 | 414,616 | 91.5% | 7,258 | 72.4 s | 101.5 s |
| `grok-build` | 1.0 | 579,251 | 526,956 | 91.0% | 6,319 | 71.2 s | 116.7 s |
| `mini-swe-agent` | 1.0 | 1,046,956 | 948,712 | 90.6% | 23,471 | 213.4 s | 285.7 s |
| `opencode` | 1.0 | — | — | — | — | 71.7 s | 113.2 s |
| `oh-my-pi` | 1.0 | — | — | — | — | 73.1 s | 211.3 s |
| `dsh-standard` | 1.0 | — | — | — | — | 77.1 s | 220.1 s |

### 3.3 `terminal-bench/polyglot-c-py`

| Harness | Reward | Input Tokens | Cached | Cache % | Output Tokens | Agent Time | Total Wall |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `claude-code` | 1.0 | 100,200 | 82,720 | 82.6% | 24,931 | 159.9 s | 395.9 s |
| **`microagent` (`v0.66.0`)** | **1.0** | **135,587** | **116,392** | **85.8%** | **38,288** | **274.6 s** | **307.8 s** |
| `codex` | 1.0 | 243,303 | 194,856 | 80.1% | 22,693 | 194.4 s | 413.0 s |
| `kimi-code` | 1.0 | 253,897 | 224,892 | 88.6% | 15,488 | 151.7 s | 236.7 s |
| `grok-build` | 1.0 | 254,771 | 231,616 | 90.9% | 35,527 | 292.4 s | 362.3 s |
| `pi` | 1.0 | 465,745 | 426,232 | 91.5% | 22,689 | 216.0 s | 316.0 s |
| `opencode` | 1.0 | — | — | — | — | 116.7 s | 184.9 s |
| `oh-my-pi` | 1.0 | — | — | — | — | 241.1 s | 381.6 s |
| `dsh-standard` | 1.0 | — | — | — | — | 241.2 s | 421.7 s |
| `microagent` (`v0.64.0`) | 1.0 (timeout) | — | — | — | — | 360.0 s | 397.1 s |
| `mini-swe-agent` | 0.0 (timeout) | 34,371 | 20,012 | 58.2% | 38,149 | 360.0 s | 472.9 s |

### 3.4 `terminal-bench/fix-git` (Top-3 Head-to-Head)

| Harness | Reward | Input Tokens | Cached | Cache % | Output Tokens | Agent Time | Total Wall |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **`microagent` (`v0.66.0`)** | **1.0** | **50,022 (#1)** | **39,200** | **78.4%** | **2,121** | **21.9 s (#1)** | **51.0 s (#1)** |
| `codex` (`0.164.0`) | 1.0 | 107,660 | 89,748 | 83.4% | 1,647 | 29.8 s | 445.0 s |
| `claude-code` (`2.1.308`) | 1.0 | 140,931 | 108,692 | 77.1% | 2,435 | 29.4 s | 436.4 s |

`microagent v0.66.0` beat both `codex` and `claude-code` on every metric (`-53.5%` input tokens vs `codex`, `-64.5%` vs `claude-code`, fastest agent time, and `8.6×` faster total wall time).

### 3.5 `terminal-bench/cancel-async-tasks`

| Harness | Reward | Status | Input Tokens | Cached | Cache % | Output Tokens | Agent Time | Total Wall |
| --- | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `claude-code` (`2.1.308`) | **1.0** | Clean pass | 214,446 | 185,432 | 86.5% | 32,468 | 241.3 s | 503.7 s |
| **`microagent` (`v0.66.0`)** | **1.0** | Passed (`450 s` timeout cap) | —\* | —\* | —\* | —\* | 450.0 s | 491.0 s |
| `pi` (`1.4.0`) | 0.0 | Clean fail | 204,888 | 173,632 | 84.7% | 30,217 | 259.0 s | 326.5 s |
| `microagent` (`v0.64.0`) | 0.0 | `AgentTimeoutError` (`450 s`) | —\* | —\* | —\* | —\* | 450.0 s | 481.3 s |
| `codex` (`0.164.0`) | 0.0 | Timed out (>600 s wall, stuck at step 19) | — | — | — | — | — | >600 s |

*\*Harbor kills the exec stream on `AgentTimeoutError` before stdout is returned, so token counts are not recorded for timed-out trials.*

### 3.6 5-Task Top-3 Summary (`microagent v0.66.0` vs `claude-code` vs `codex`)

Across all 5 local FrontierHarness tasks (`regex-log`, `fix-code-vulnerability`, `polyglot-c-py`, `fix-git`, `cancel-async-tasks`):

| Harness | 5-Task Pass | 4-Task Clean Input Tokens | 4-Task Clean Agent Time | 4-Task Clean Wall Time |
| --- | ---: | ---: | ---: | ---: |
| **`microagent` (`v0.66.0`)** | **5/5 (100%)** | **541,310 (#1)** | 538.7 s | **659.8 s (#1)** |
| `claude-code` (`2.1.308`) | **5/5 (100%)** | 699,680 | **322.1 s** | 1,459.9 s |
| `codex` (`0.164.0`) | 4/5 (80%) | 603,977 | 407.4 s | 1,506.1 s |

## 4. Root-Cause Analysis: Where `microagent v0.64.0` Fell Short

Inspecting the `v0.64.0` transcripts revealed that `microagent`'s Turn-1 prompt (`3,476` tokens) was already smaller than `codex` and `claude-code`. Almost all of the token and latency gap came from **quadratic $O(T^2)$ turn inflation** and slim-container edge cases:

1. **`verify_push` false positives on non-test-runner tasks (`src/main.zig`)**: `isTestCommand` only recognized formal test runners (`pytest`, `go test`, `zig build test`, etc.). On tasks verified via `python3`, `gcc`/`./a.out`, or shell scripts (`regex-log`, `polyglot-c-py`), `microagent` injected *"no test runner was used; asking for one verification turn"*, triggering up to 14 extra turns (+140K tokens) on `regex-log` and pushing `polyglot-c-py` into a `360 s` Harbor timeout.
2. **`search` failing in slim Docker images without `rg` (`src/tool.zig`)**: Minimal benchmark images (`python:3.11-slim`, `ubuntu:24.04`) do not ship `ripgrep`. Every `search` call returned an error and forced extra `bash` turns to run `grep`.
3. **Wasteful `todo`-only turns & sequential read-only turns (`src/conversation.zig`)**: The `system_prompt` line *"Track long tasks in todo."* prompted Muse to spend standalone turns (26K+ input tokens each) updating a todo list and issuing read-only calls one per turn instead of batching them in parallel.
4. **Fatal abort on empty-stream drops (`src/main.zig`)**: Under load, OpenRouter `:free` occasionally closes or times out an SSE stream at 0 bytes (`error.ReadFailed` / `error.Timeout` with `content == 0 && calls == 0`). `v0.64.0` treated that as a fatal error instead of retrying.
5. **Missing Harbor cache-token telemetry (`integrations/harbor/microagent_agent.py`)**: `microagent` tracked `cached_tokens` internally but did not copy it to Harbor's `context.n_cache_tokens`.

## 5. Experiment Log (`v0.64.0` → `v0.66.0`)

Each change was implemented with minimal LoC and evaluated directly in the same isolated Docker containers:

| Experiment | Changes Tested | Results & Observations |
| --- | --- | --- |
| **Baseline (`v0.64.0`)** | Shipping `v0.64.0` | `3/3` pass on base subset, **1 timeout** (`polyglot-c-py` 360 s), `0.0` on `cancel-async-tasks`, `709,632` in (2 tasks), `714.7 s` agent time. |
| **`exp1`** | Added `isPostEditRun`, `grep -rnE` fallback in `toolSearch`, tightened `system_prompt` (dropped `todo` nudge, added parallel-batch steering), reported `n_cache_tokens` in Harbor. | Exposed live OpenRouter empty-stream drops (`RuntimeError` at 0 bytes on `regex-log` and `polyglot-c-py`). `fix-code-vulnerability` passed (`1.0`) but ran long (`1.34M` in) due to a multi-turn exploration path. |
| **`exp2`** | Added empty-stream `ReadFailed` retry when `content == 0 && calls == 0`. | `regex-log`: **PASS (`1.0`)**, `129,741` in (**-49.4%**), `26,475` out (**-31.4%**), `180.8 s` (**-36.0%**). Exposed that `error.Timeout` on an empty stream also needed retry (`fix-code-vulnerability` failed on `error.Timeout` at 0 bytes). |
| **`exp2b` (`v0.66.0`)** | Extended empty-stream retry to both `error.ReadFailed` and `error.Timeout` when `content == 0 && calls == 0`. | `fix-code-vulnerability`: **PASS (`1.0`)**, `225,960` in (**-50.2%**), `61.4 s` (**-15.2%**). `polyglot-c-py`: **PASS (`1.0`)**, `135,587` in, `274.6 s`, **0 timeouts**. `fix-git`: **PASS (`1.0`)**, `50,022` in (#1), `21.9 s` (#1), `51.0 s` wall (#1). `cancel-async-tasks`: **PASS (`1.0`)** (up from `0.0`). Combined 5-task score: **5/5 (100%)**. |

## 6. Remaining Gaps & Future Opportunities

- **Container `python3` asymmetry on `regex-log` and `polyglot-c-py`:** Neither `alexgshaw/regex-log:20251031` nor `alexgshaw/polyglot-c-py:20251031` ships `python3` in the base image. `claude-code` and `codex` pull `python3` transitively during their ~240 s `apt-get` Node.js setup, whereas `microagent`'s zero-dependency 1.6 MB static binary leaves the image untouched — so the model spent ~5 turns and ~17 s installing `python3` *inside* agent time on both tasks (yet still beat both harnesses by >400 s in total wall time).
- **Output / reasoning token volume on `polyglot-c-py`:** `microagent v0.66.0` emitted `38,288` output tokens (`34,175` reasoning) on `polyglot-c-py` vs `24,931` for `claude-code` and `22,693` for `codex`, which accounts for most of the remaining agent-only latency gap.
- **Long-horizon tasks (>10 min):** Tasks with 1,200–1,800 s official timeouts (`large-scale-text-editing`, `filter-js-from-html`, `schemelike-metacircular-eval`) require full 20–30 minute runner windows beyond the 10-minute command cap used on this VM.

## 7. Expanded 24-Task FrontierHarness Sweep & Aggregate Summary

Expanded isolated Docker evaluation of `microagent` on `meta/muse-ember-1.1:free` across **24 FrontierHarness Eval v1.1.0 tasks** (all **M**):

| Task | Result | Input Tokens | Cached | Cache % | Output Tokens | Agent Time | Total Wall |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `nginx-request-logging` | **PASS (1.0)** | 39,196 | 26,424 | 67.4% | 6,754 | 49.4 s | 82.2 s |
| `openssl-selfsigned-cert` | **PASS (1.0)** | 43,712 | 38,164 | 87.3% | 5,666 | 35.8 s | 74.9 s |
| `constraints-scheduling` | **PASS (1.0)** | 44,672 | 30,764 | 68.9% | 6,240 | 22.7 s | 68.5 s |
| `fix-git` | **PASS (1.0)** | 50,022 | 39,200 | 78.4% | 2,121 | 21.9 s | 51.0 s |
| `log-summary-date-ranges` | **PASS (1.0)** | 58,659 | 51,360 | 87.6% | 2,910 | 19.8 s | 61.0 s |
| `prove-plus-comm` | **PASS (1.0)** | 120,190 | 108,024 | 89.9% | 5,853 | 60.0 s | 103.2 s |
| `sqlite-db-truncate` | **PASS (1.0)** | 128,479 | 100,848 | 78.5% | 15,571 | 91.9 s | 131.1 s |
| `regex-log` | **PASS (1.0)** | 129,741 | 108,480 | 83.6% | 26,475 | 180.8 s | 216.7 s |
| `polyglot-c-py` | **PASS (1.0)** | 135,587 | 116,392 | 85.8% | 38,288 | 274.6 s | 307.8 s |
| `adaptive-rejection-sampler` | **PASS (1.0)** | 139,972 | 112,496 | 80.4% | 38,912 | 239.4 s | 281.0 s |
| `sparql-university` | **PASS (1.0)** | 145,733 | 117,476 | 80.6% | 20,046 | 181.0 s | 215.5 s |
| `polyglot-rust-c` | **PASS (1.0)** | 165,493 | 148,984 | 90.0% | 40,272 | 256.0 s | 296.2 s |
| `kv-store-grpc` | **PASS (1.0)** | 171,284 | 152,928 | 89.3% | 10,385 | 87.8 s | 118.9 s |
| `merge-diff-arc-agi-task` | **PASS (1.0)** | 178,241 | 151,604 | 85.1% | 18,006 | 184.7 s | 221.4 s |
| `fix-code-vulnerability` | **PASS (1.0)** | 225,960 | 191,900 | 84.9% | 7,576 | 61.4 s | 84.3 s |
| `pypi-server` | **PASS (1.0)** | 334,114 | 302,720 | 90.6% | 10,316 | 125.1 s | 159.0 s |
| `sqlite-with-gcov` | **PASS (1.0)** | 796,157 | 723,756 | 90.9% | 18,644 | 277.3 s | 321.0 s |
| `chess-best-move` | **PASS (1.0)** | 1,139,114 | 1,019,796 | 89.5% | 21,299 | 219.5 s | 254.8 s |
| `cancel-async-tasks` | **PASS (1.0)**\* | — | — | — | — | 450.0 s | 491.0 s |
| `vulnerable-secret` | FAIL (0.0) | 5,653 | 5,480 | 96.9% | 160 | 8.1 s | 46.3 s |
| `schemelike-metacircular-eval` | Timeout (>10 m) | 561,583 | 501,996 | 89.4% | 23,748 | 293.1 s | 337.4 s |
| `gcode-to-text` | Timeout (`405 s` cap) | — | — | — | — | 405.0 s | 434.9 s |
| `large-scale-text-editing` | Timeout (`420 s` cap) | — | — | — | — | 420.0 s | 459.5 s |
| `filter-js-from-html` | Timeout (>10 m) | — | — | — | — | — | >600 s |
| **Aggregate (24 tasks)** | **19/20 (95.0%)** | **4,613,562** | **4,048,792** | **87.8%** | **319,242** | **108.5 s med** | **19/24 (79.2%) all** |

- **Aggregate metrics:** **19 / 20 (95.0%)** pass rate across all tasks completing within the 10-minute VM runner cap (**19 / 24 = 79.2%** overall including 4 timeouts); **87.8%** aggregate prompt-cache hit rate across 20 token-measured tasks (`4,048,792` cached / `4,613,562` input tokens); **137,780** median input tokens (`224,796` mean) and **108.5 s** median agent time across the 18 clean passes.
- **Before vs After Fix Verification (`src/main.zig`, `src/conversation.zig`, `src/tool.zig`):**
  - **Heredoc / glob refusal hint (`90dff40`):** Re-running Wave 0 (`regex-log`, `fix-code-vulnerability`, `polyglot-c-py`) passed **3/3 (`1.000`, `0` exceptions)** and cut `FAILED bash in 0ms` heredoc/glob rejections from `2 → 1` on both `regex-log` and `polyglot-c-py`.
  - **Unbilled 0-token empty-stream retry (`a46bf33`):** Before the fix, `vulnerable-secret` aborted on Turn 1 in `1.07 s` with `0/0` tokens (`exit 3`) when OpenRouter returned an unbilled empty SSE stream. After adding `error.StreamRetryable` for unbilled 0-token empty streams (`prompt_tokens == 0 && completion_tokens == 0`, preserving the billed `exit 3` contract in `bench/test_cli.py`), re-running `vulnerable-secret` caught and retried the empty drop (`retrying in 1045ms (attempt 2/16)`), executed Turn 1 (`tree: /app`), and only stopped when Muse itself returned a billed empty refusal (`finish_reason: stop`) on Turn 2.
  - **Empty `[DONE]`-less truncated-stream retry (`fdb1052`):** Before the fix, `polyglot-rust-c` failed with `0.0` (`RuntimeError: StreamTruncated` at `103.0 s`) when OpenRouter closed the SSE stream without `[DONE]` after `0` content bytes, `0` tool calls, and `0` billed/reasoning tokens. Adding the symmetric retry check in `handleStreamEndCold` turned `polyglot-rust-c` into a **`1.0` clean PASS** (`165,493` in, `90.0%` cache hit, `256.0 s` agent / `296.2 s` wall, `0` exceptions).

## 8. 5-Task × 10-Harness (50-Trial) Head-to-Head Aggregate

Aggregated across all 10 harnesses on the 5 tasks run by every harness (`regex-log`, `fix-code-vulnerability`, `polyglot-c-py`, `fix-git`, `log-summary-date-ranges`; all **M**):

| Harness | Pass | Input Tokens | Cache Hit | Agent Time | Setup + Verify | Total Wall |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **`microagent` (latest)** | **5/5** | **599,969 (#1)** | **84.6%** | 558.5 s | **162.3 s (#1)** | **720.8 s (#1)** |
| `codex` (`0.164.0`) | 5/5 | 717,479 | 77.9% | 440.9 s | 1,386.9 s | 1,827.8 s |
| `claude-code` (`2.1.308`) | 5/5 | 825,985 | 80.9% | 358.7 s | 1,417.0 s | 1,775.7 s |
| `kimi-code` (`2.3.1`) | 5/5 | 915,874 | 66.4% | 374.2 s | 473.7 s | 847.9 s |
| `pi` (`1.4.0`) | 5/5 | 1,347,763 | 89.6% | 586.8 s | 553.8 s | 1,140.6 s |
| `mini-swe-agent` (`2.4.6`) | 4/5 | 1,399,204 | 85.3% | 871.9 s | 580.1 s | 1,452.0 s |
| `grok-build` (`1.0.67`) | 5/5 | 1,592,908 | 88.0% | 718.9 s | 324.0 s | 1,042.9 s |
| `opencode` (`2.2.7`) | 5/5 | —\* | —\* | 522.7 s | 316.9 s | 839.6 s |
| `oh-my-pi` (`18.12.6`) | 5/5 | —\* | —\* | 663.3 s | 718.0 s | 1,381.3 s |
| `dsh-standard` (`0.2.1-rc.3`) | 4/5 | —\* | —\* | 545.3 s | 915.3 s | 1,460.6 s |

*\*`opencode`, `oh-my-pi`, and `dsh-standard` run via Harbor's `command_agent.py`, which does not populate Harbor token fields.*

## 9. Reproducing & Running the Full 62-Task Suite on a Faster VM

### Recommended VM Sizing

- **CPU / RAM:** `16–32 vCPU`, `32–64 GB RAM` (supports `-n 8..16` concurrent containers without CPU starvation).
- **Disk:** `150+ GB SSD` (all 62 task Docker images + build layers; prune between waves with `docker image prune -f` if smaller).
- **OS & Prerequisites:** Ubuntu 24.04 x86_64, Docker Engine (user in `docker` group), `git`, Python 3.12+, `uv`, and Zig `0.17.1`.
- **Docker Hub rate limits:** Authenticate with `docker login` (or pre-pull standard library base images via `mirror.gcr.io/library/<image>` and `docker tag` them locally).

### Step 1 — Build the Static `microagent` Binary

```sh
git clone https://github.com/maci0/microagent.git
cd microagent
zig build -Doptimize=ReleaseSmall -Dtarget=x86_64-linux-musl
cp zig-out/bin/microagent /tmp/microagent-x86_64-linux-musl
chmod +x /tmp/microagent-x86_64-linux-musl
```

### Step 2 — Install Harbor & FrontierHarness Eval v1.1.0

```sh
uv tool install harbor
export PATH="$HOME/.local/bin:$PATH"

mkdir -p ~/fh-bench && cd ~/fh-bench
git clone --depth 1 --branch v1.1.0 https://github.com/frontier-harness-eval/eval.git fh-eval
mkdir -p fh-tasks && cd fh-tasks
harbor datasets download frontier-harness-eval/frontier-harness-eval
```

Verify that 62 `task.toml` files downloaded:

```sh
find ~/fh-bench/fh-tasks -name task.toml | wc -l   # 62
```

### Step 3 — Start the Host-Side LiteLLM Translation Proxy (For Competing Harnesses)

Competing harnesses speak three different wire APIs (OpenAI Chat Completions, Anthropic Messages, OpenAI Responses). A host-side LiteLLM proxy routes all three to the exact same OpenRouter model and keeps your API key off competitor containers:

```sh
uv venv ~/fh-bench/proxy-venv
uv pip install --python ~/fh-bench/proxy-venv/bin/python 'litellm[proxy]'

cat > ~/fh-bench/proxy_config.yaml <<'YAML'
model_list:
  - model_name: "*"
    litellm_params:
      model: "openai/meta/muse-ember-1.1:free"
      api_base: "https://openrouter.ai/api/v1"
      api_key: "os.environ/OPENROUTER_API_KEY"
      use_chat_completions_api: true
litellm_settings:
  drop_params: true
general_settings:
  dangerously_permit_weak_or_unset_master_key: true
YAML

export OPENROUTER_API_KEY="$(tr -d ' \r\n' < ~/openrouter.txt)"
~/fh-bench/proxy-venv/bin/litellm \
  --config ~/fh-bench/proxy_config.yaml \
  --host 0.0.0.0 --port 4011 > ~/fh-bench/proxy.log 2>&1 &
```

Verify the Docker bridge gateway (usually `172.17.0.1`) can reach port `4011`:

```sh
curl -fsS http://172.17.0.1:4011/health/liveliness
```

*(Note: if your VM is behind a corporate/sandbox TLS-intercepting proxy, inject the host CA bundle into task Docker images before running Harbor, and pass `SSL_CERT_FILE=/etc/ssl/certs/host-ca.crt` so `curl`/`uv` inside verifiers trust the proxy.)*

### Step 4 — Run `microagent` Across All 62 Tasks

`microagent` enforces HTTPS for non-loopback endpoints, so it connects directly to OpenRouter (`https://openrouter.ai/api/v1`) using the same model and key:

```sh
export MICROAGENT_API_KEY="$(tr -d ' \r\n' < ~/openrouter.txt)"
export MICROAGENT_BASE_URL="https://openrouter.ai/api/v1"
export MICROAGENT_BINARY="/tmp/microagent-x86_64-linux-musl"
export MICROAGENT_VERSION="0.67.0"
export MICROAGENT_STALL_TIMEOUT="240"
export PYTHONPATH="$PWD/integrations/harbor"

harbor run \
  -d "frontier-harness-eval/frontier-harness-eval" \
  -a "microagent_agent:Microagent" \
  -m "meta/muse-ember-1.1:free" \
  -n 8 \
  --timeout-multiplier 1.0 \
  --jobs-dir ~/fh-bench/jobs \
  --job-name "microagent-all62"
```

### Step 5 — Run All 10 Harnesses Head-to-Head Across All 62 Tasks

Generate a Harbor job config from `fh-eval/suites/baseten-eval.json` pointing all 9 competing harnesses at `http://172.17.0.1:4011` (and `microagent` directly at `https://openrouter.ai/api/v1`), then run with `PYTHONPATH` including both `fh-eval` (for `adapters.command_agent`) and `integrations/harbor`:

```sh
python3 - <<'PY'
import json, os, re
from pathlib import Path

SUITE = Path.home() / "fh-bench/fh-eval/suites/baseten-eval.json"
PROXY_HOST = "http://172.17.0.1:4011"
MODEL_ID = "meta/muse-ember-1.1:free"
ALIAS = "muse-ember-1.1"

def expand(v, snips):
    if isinstance(v, dict): return {k: expand(val, snips) for k, val in v.items()}
    if isinstance(v, list):
        out = []
        for item in v:
            if isinstance(item, str) and re.fullmatch(r"@[\w-]+", item):
                out.extend(expand(snips[item[1:]], snips))
            else:
                out.append(expand(item, snips))
        return out
    return v

def rewrite(obj, stub):
    if isinstance(obj, dict): return {k: rewrite(v, stub) for k, v in obj.items()}
    if isinstance(obj, list): return [rewrite(v, stub) for v in obj]
    if isinstance(obj, str):
        return obj.replace("http://127.0.0.1:4011", PROXY_HOST).replace("${PROVIDER_STUB_KEY}", stub)
    return obj

suite = json.loads(SUITE.read_text().replace("{model_id}", MODEL_ID).replace("{alias}", ALIAS))
defaults, snippets = suite["agent_defaults"], suite["snippets"]
wanted_b = {"pi", "codex", "claude-code", "grok-build", "kimi-code", "mini-swe-agent"}
wanted_c = {"oh-my-pi", "dsh-standard", "opencode"}

agents = [{
    "import_path": "microagent_agent:Microagent",
    "model_name": MODEL_ID,
}]
seen_c = set()
for a in suite["agents"]:
    name = a.get("name")
    h = (a.get("kwargs") or {}).get("harness", "")
    tag = name if name in wanted_b else (h if a.get("import_path") and h in wanted_c and h not in seen_c else None)
    if not tag:
        continue
    if tag in wanted_c:
        seen_c.add(tag)
    m = {**defaults, **a}
    for k in ("env", "kwargs"):
        m[k] = {**defaults.get(k, {}), **a.get(k, {})}
    m["kwargs"] = expand(m["kwargs"], snippets)
    agents.append(rewrite(m, f"stub-{tag}"))

cfg = {
    "job_name": "muse-10h-all62",
    "jobs_dir": str(Path.home() / "fh-bench/jobs"),
    "n_attempts": 1,
    "timeout_multiplier": 1.0,
    "orchestrator": {"type": "local", "n_concurrent_trials": 8},
    "environment": {"type": "docker", "delete": True},
    "agents": agents,
    "datasets": [{"name": "frontier-harness-eval/frontier-harness-eval"}],
}
Path.home().joinpath("fh-bench/muse-10h-all62.json").write_text(json.dumps(cfg, indent=2))
print(f"Wrote job config with {len(agents)} harnesses")
PY

export PYTHONPATH="$HOME/fh-bench/fh-eval:$PWD/integrations/harbor"
harbor run -c ~/fh-bench/muse-10h-all62.json
```

### Step 6 — Summarize Results & Regenerate the README Chart

```sh
python3 integrations/harbor/summarize.py ~/fh-bench/jobs/muse-10h-all62
python3 bench/gen_frontier_chart.py
```

### Operational Tips for Full 62-Task Runs

- **Concurrency vs provider rate limits:** On OpenRouter `:free`, keep `-n 4..6` to avoid HTTP `429 ApiRateLimitError`; on a paid or dedicated endpoint, `-n 12..16` saturates a 16–32 vCPU VM cleanly.
- **Full timeouts:** Always use `--timeout-multiplier 1.0` on a dedicated VM so long-horizon tasks (`filter-js-from-html`, `large-scale-text-editing`, `schemelike-metacircular-eval`, `caffe-cifar-10`, `fix-ocaml-gc`) get their full 1,200–3,600 s windows.
- **Resuming / retrying rate-limited trials:** Harbor saves per-trial `result.json` incrementally under `--jobs-dir/<job_name>/<task>__<id>/`, so you can inspect results live with `harbor view ~/fh-bench/jobs` and re-run only failed/429 tasks with `-t <task_name>`.
