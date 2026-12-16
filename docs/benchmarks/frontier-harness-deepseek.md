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
| 2 | Claude Code | 171/248 | 69.0% | 0.271 | 59.3 | 3,919 | 92.7 | 95.8% |
| 5 | OpenCode 2.2.7 | 168/248 | 67.7% | 0.249 | 40.1 | 4,035 | 72.2 | 95.4% |
| 6 | KimiCode | 166/248 | 66.9% | 0.252 | 52.0 | 4,573 | 76.5 | 96.7% |
| **8** | **`microagent`** | **165/248** | **66.5%** | **0.444** | **35.3** | **5,444** | **190.3** | **98.2%** |
| 8 | Cline CLI | 165/248 | 66.5% | 0.702 | 72.9 | 6,474 | 134.8 | 86.3% |
| 10 | DeepSeek Harness: Minimal | 161/248 | 64.9% | 0.239 | 57.8 | 4,954 | 71.1 | 97.6% |
| 23 | Exo | 135/248 | 54.4% | 0.331 | 76.6 | 4,606 | 66.8 | 95.0% |

All 23 rows are in the chart and in `DEEPSEEK_ROWS` in `bench/gen_frontier_chart.py`, which
regenerates the chart. Every row uses the same formulas: pass rate is passes over 248 graded
trials (a run stopped at its time limit is graded, as the eval does), and cost is tokens times
the leaderboard's own list price ($0.30 input, $0.007 cached, $1.20 output per million).

- **Pass rate:** 66.5%, tied 8th of 23 with Cline CLI, 2.9 points behind the leader. The field
  spans 54.4% to 69.4%.
- **Cost:** $0.444 per pass ($73.30 for the 248 counted runs), about twice the field's typical
  $0.20 to $0.28. Output tokens drive it: 190k per trial against 47k to 149k for the other
  harnesses. Runs replaced by a rerun are not counted.
- **Agent time:** 35.3 minutes per pass, the lowest of the 23.

## Where it falls behind

Of the 83 failures, 73 are graded wrong answers and 10 hit the time limit. Of the wrong answers,
54 are on tasks the field passes less than 30% of the time, 16 at 30% to 69%, and 3 at 70% or
more. The largest per-task gaps against the field mean are `video-processing` (0/4, field 68%)
and `vpp-loss-divergence` (0/4, field 51%). `microagent` does better than the field on
`tune-mjcf` (4/4, field 51%), `rstan-to-pystan` (4/4, field 47%), `intrastat-meldung` (3/4,
field 35%), `html-js-filter` (3/4, field 34%), and is the only harness to pass
`gsea-proteomics` (1/4).

## Method

- **Runner:** Harbor 0.28.0 with the `frontier-harness-eval/eval@v1.1.0` task definitions, one
  fresh VM per trial, the task's own Docker image inside it.
- **Model:** `deepseek/deepseek-v4.1-flash-1017` through OpenRouter, pinned to the BaseTen
  provider the leaderboard used, 131,072 max output tokens. `microagent` ran at reasoning effort
  `xhigh`; the leaderboard lists effort `max` for this model.
- **Agent:** the Harbor adapter in `integrations/harbor/`, default configuration, credentials
  guard off.
- **Builds and aggregation:** the original 248 trials ran on 0.68.0, with the adapter from
  `a415e8c` for the 44 tasks with a time limit of an hour or less and the 0.68.0 adapter for the
  other 18. Failed trials were rerun on `fa07069` through `fe7932e`, which add resending of a
  lost turn, an earlier final turn, tool timeouts that stop before it, and an adapter that stops
  the binary 30 s before the agent timeout. Each trial counts its passing run if any run passed
  (19 passes come from reruns), otherwise its latest graded run. Runs that ended on exhausted
  OpenRouter credits or a provider error are left out. Passing trials were not rerun.
- **Not comparable:** wall time per trial. Leaderboard trials ran on the leaderboard's hosts;
  these ran on separate VMs, so only agent time is reported.
