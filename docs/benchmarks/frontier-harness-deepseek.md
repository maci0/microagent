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

## What the data shows

Computed from the 248 counted runs and the leaderboard's per-trial data for the same model.

- **Consistency is the largest gap.** 47 of the 62 tasks were solved at least once, 35 in all four
  attempts, and 12 in some attempts but not others. Those 12 at 4/4 would make the score 188/248
  (75.8%), above the leader's 69.4%.
- **Wrong answers often break a requirement the task states.** `large-scale-text-editing` wrote
  a macro file without `:wq` (2 trials); `dna-assembly` designed a 48 nt primer against a stated
  15 to 45 nt limit, and primers without a clamp base before the BsaI site (2 trials);
  `intrastat-meldung` passed 46 of 47 cases and failed one memo (2 trials, all-or-nothing). In
  the five wrong answers on tasks the field passes 70% of the time or more, the model's own
  checks encoded the same misreading as its solution.
- **Long runs almost never pass.**

  | Turns | Trials | Passed |
  | ---: | ---: | ---: |
  | 0 to 19 | 62 | 60 (97%) |
  | 20 to 39 | 59 | 49 (83%) |
  | 40 to 79 | 65 | 38 (58%) |
  | 80 to 149 | 39 | 17 (44%) |
  | 150 or more | 23 | 1 (4%) |

  A median pass took 27 turns and 33k output tokens; a median failure took 81 turns and 227k.
- **Failures carry the cost.** Failed trials spent 74% of all output tokens (the field: 59%).
  Passing runs are not expensive: the median pass used fewer output tokens than the field's
  median trial (45k). The doubled cost per pass comes from failures that run long, such as
  `vpp-loss-divergence.1`: 813 turns, 104M prompt tokens, its conversation at 632 KB with no
  tool output left to elide, so every later turn re-sent all of it.
- **Most output is reasoning.** Reasoning tokens are 85% of output tokens. The leaderboard ran
  effort `max`, this run `xhigh`; what that difference does to the score is not measured.
- **Tasks with the largest gaps** to the field mean, with the cause where the trials show one:

  | Task | `microagent` | Field mean | Best harness | What the trials show |
  | --- | ---: | ---: | ---: | --- |
  | `video-processing` | 0/4 | 68% | 100% | frame detection tuned on the one example video; test videos off by 1 to 17 frames; in one trial the example video was gone when the tests ran |
  | `vpp-loss-divergence` | 0/4 | 51% | 100% | losses off by 0.004 against a 0.00005 tolerance after 700 to 800 turns |
  | `sam-cell-seg` | 2/4 | 85% | 100% | mask IoU 0.4997 against 0.5; a polyline classed as a rectangle |
  | `dna-insert` | 2/4 | 72% | 100% | primer design that the model's own check accepted |
  | `install-windows-3.11` | 2/4 | 66% | 100% | no key press changed the screen by 10% |

  The leaderboard publishes no transcripts, so what the other harnesses did differently is not
  known.
- **Rank differences of a few points are noise.** At 66.5% over 248 trials the standard error is
  about 3 points, so ranks 1 to about 15 lie within two standard errors of each other. The 12
  tasks with mixed results show how much one run varies.
- **Harness failures found and fixed during the run:** a turn lost after its request was sent
  ended the run (12 trials; `fa07069` resends it); the final turn started only at the deadline,
  so it was cut off in flight (`f1ef709` starts it once the time left is shorter than the
  longest turn); a tool call could run to the deadline and leave the final turn 30 s
  (`fe7932e` ends tool timeouts before that window); the adapter lost a stopped run's
  transcript and tokens (`f1ef709` reads them back); `apply_patch` reported a patch that
  changed nothing as applied (`f1ef709`).

## How to raise the score

In the order they are worth trying. None is measured yet; each needs a full 248-trial run on
one build, because rerunning only failed trials biases the score upward.

1. **Check the task's requirements before the final answer.** One turn that re-reads the task
   and checks each stated requirement (lengths, formats, required files, commands) against what
   was produced. It targets the 12 inconsistent tasks and the requirement violations above.
   microagent already adds a turn when the model changed files without running a test; this
   would generalize it.
2. **Restart a run that is stuck.** Past about 80 turns fewer than half of runs pass, past 150
   almost none. Summarize what was learned and continue in a fresh context instead of eliding
   more tool output. It would cut cost, since failures carry 74% of output tokens; its effect on
   passes is unknown.
3. **Run at effort `max`**, the leaderboard's setting, so the comparison is like for like.
4. **Summarize instead of eliding when the conversation stops shrinking.** A conversation that
   holds no tool output left to elide is re-sent whole on every turn (632 KB in
   `vpp-loss-divergence.1`).
5. **Study the five gap tasks** for causes in microagent rather than the model, starting with
   the example video that disappeared in `video-processing.2` and fitting to example data.
6. **Measure variance before claiming a rank change.** Run the suite more than once, or report
   the standard error with every score.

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
