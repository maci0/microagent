# To do

These are candidates, not commitments. Build one only when failed benchmark
trajectories show the need. Move shipped work to the [changelog](../CHANGELOG.md);
record rejected proposals and their reasons under
[Deliberately absent](../README.md#status).

## To evaluate

- **Requirements check, stuck-run restart, summarizing compaction.** The DeepSeek
  full-suite run shows where the score is lost: 12 tasks pass in some attempts only,
  wrong answers break stated requirements, runs past 150 turns pass 4% of the time,
  and failures spend 74% of output tokens. The ranked list and its evidence are in
  [How to raise the score](benchmarks/frontier-harness-deepseek.md#how-to-raise-the-score).
- **Read-only exploration sub-agent.** Search and read in a separate context,
  returning a summary to keep the main conversation small. Evaluate when trajectories,
  especially long DeepSWE tasks, show exploration filling the context. It requires a
  nested loop with its own budget and turn limit, plus enforced write prevention.
- **Language-server diagnostics and definitions.** Get compiler diagnostics and
  definitions directly. Evaluate when trajectories spend turns searching for symbols
  a definition lookup would find at once. It requires a server and lifecycle per
  language; `semcode` through `bash` already covers part of this for C, C++ and Rust.
- **Native Anthropic Messages backend.** `POST /v1/messages` with Claude's own
  request and stream format, so microagent reaches `api.anthropic.com` (`x-api-key`)
  and Bedrock's `bedrock-mantle` endpoint (bearer API key) without a gateway, with
  cache markers on the system blocks and the conversation. Today only
  `/chat/completions` is spoken, and Anthropic's OpenAI-compatible endpoint does not
  cache at all. Evaluate when a Claude user has no gateway. It requires a request
  writer, an SSE parser for Claude's events, a send-time conversion from the stored
  OpenAI-format history, and a config key choosing the API. Vertex AI also needs a
  GCP OAuth token microagent cannot mint.
- **Rename to `attogent` (CLI binary: `atto`).** Candidate rebrand for the project and
  CLI (`attogent` / `atto`) to reflect the sub-megabyte (~0.5 MB RSS) footprint and avoid
  collision with other "microagent" projects; evaluate alongside config/env/install-path
  migration and backward-compatible aliases.

## Zero-footprint roadmap candidates

All 9 zero-footprint roadmap features (`parallel read-only tools`, `--output-schema`,
`--output-file`, `--resume`/`--fork`, `[hooks]`, `outline`, opt-in `fetch`, `--image`,
opt-in `subagent`, and opt-in `[lsp]` diagnostics) plus the all-features-on benchmark and
1 -> 100B scale sweeps have shipped across `v0.54.0`–`v0.57.0` (see
[CHANGELOG.md](../CHANGELOG.md)).
