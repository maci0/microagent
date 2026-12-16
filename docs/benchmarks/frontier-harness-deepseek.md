# FrontierHarness Eval v1.1.0: full suite on DeepSeek-V4.1-Flash-1017

![23 harnesses on DeepSeek-V4.1-Flash-1017](../charts/frontier-harness-deepseek.svg)

`microagent` on the whole [FrontierHarness Eval v1.1.0](https://frontierharness.org/) suite (62
tasks, 4 attempts each, 248 trials), compared with the 22 harnesses on the public leaderboard for
the same model. The leaderboard rows come from its published trial data; the `microagent` row is
measured here.

## Result

| # | Harness | Pass | Rate | $/pass | Agent min/pass | Input k/trial | Output k/trial | Cache hit |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | Codex CLI | 172/248 | 69.4% | 0.229 | 44.1 | 4,911 | 65.0 | 96.8% |
| 2 | ZCode | 171/248 | 69.0% | 0.214 | 48.8 | 4,498 | 66.7 | 97.3% |
| 3 | Claude Code | 171/248 | 69.0% | 0.271 | 59.3 | 3,919 | 92.7 | 95.8% |
| 5 | OpenCode 2.2.7 | 168/248 | 67.7% | 0.249 | 40.1 | 4,035 | 72.2 | 95.4% |
| 9 | DeepSeek Harness: Minimal | 161/248 | 64.9% | 0.239 | 57.8 | 4,954 | 71.1 | 97.6% |
| 17 | Alma | 156/248 | 62.9% | 0.236 | 59.9 | 4,229 | 65.6 | 96.8% |
| **18** | **`microagent`** | **152/248** | **61.3%** | **0.485** | **36.3** | **5,445** | **190.9** | **98.1%** |
| 19 | Maka | 150/248 | 60.5% | 0.193 | 49.4 | 2,587 | 56.6 | 95.9% |
| 23 | Exo | 135/248 | 54.4% | 0.331 | 76.6 | 4,606 | 66.8 | 95.0% |

All 23 rows are in the chart and in `DEEPSEEK_ROWS` in `bench/gen_frontier_chart.py`, which
regenerates the chart. Every row uses the same formulas: pass rate is passes over 248 graded
trials (a run stopped at its time limit is graded, as the eval does), and cost is tokens times
the leaderboard's own list price ($0.30 input, $0.007 cached, $1.20 output per million).

- **Pass rate:** 18th of 23, 8.1 points behind the leader. The field spans 54.4% to 69.4%.
- **Cost:** $0.485 per pass ($73.69 for the 248 trials), about twice the field's typical $0.20 to
  $0.28. Output tokens drive it: 191k per trial against 47k to 149k for the other harnesses.
- **Agent time:** 36.3 minutes per pass, the lowest of the 23.

## Where it falls behind

Of the 96 failures, 72 are graded wrong answers, 23 hit the time limit and 1 produced no output.
Of the wrong answers, 52 are on tasks the field passes less than 30% of the time, 15 at 30% to
69%, and 5 at 70% or more. The largest per-task gaps against the field mean are
`video-processing` (0/4, field 68%), `vpp-loss-divergence` (0/4, field 51%) and `dna-insert`
(1/4, field 71%). `microagent` does better than the field on `tune-mjcf` (4/4, field 51%),
`rstan-to-pystan` (4/4, field 47%), `html-js-filter` (3/4, field 34%), and is the only harness to
pass `gsea-proteomics` (1/4).

The 23 time-limit failures and the no-output trial ran on builds without the deadline fixes
that followed 0.68.0: the final turn now starts before the budget ends, tool timeouts stop short
of it, and the Harbor adapter stops the binary 30 s before the agent timeout and keeps its
output. Rerunning failed trials on those later builds (`fa07069` to `fe7932e`) turned 13 of them
into passes. Of the 33 reruns on `f1ef709`, one was stopped by the adapter before its final turn
finished; `fe7932e` ends tool timeouts before the final turn's window, and the trial's rerun on it finished
inside its budget. Only failed trials were rerun, so the 13 are not a score: rerunning the
passing trials could lose some of them.

## Method

- **Runner:** Harbor 0.28.0 with the `frontier-harness-eval/eval@v1.1.0` task definitions, one
  fresh VM per trial, the task's own Docker image inside it.
- **Model:** `deepseek/deepseek-v4.1-flash-1017` through OpenRouter, pinned to the BaseTen
  provider the leaderboard used, 131,072 max output tokens. `microagent` ran at reasoning effort
  `xhigh`; the leaderboard lists effort `max` for this model.
- **Agent:** the Harbor adapter in `integrations/harbor/`, default configuration, credentials
  guard off.
- **Builds:** the 248 trials ran on 0.68.0, with the adapter from `a415e8c` for the 44 tasks
  with a time limit of an hour or less and the 0.68.0 adapter for the other 18. 26 trials that
  failed for reasons outside the agent were replaced by reruns: 14 that ran out of OpenRouter
  credits and 12 that ended on a provider timeout or stream error, which `fa07069` now resends.
  The replacements ran on `fa07069` through `fe7932e`.
- **Not comparable:** wall time per trial. Leaderboard trials ran on the leaderboard's hosts;
  these ran on separate VMs, so only agent time is reported.
