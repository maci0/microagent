# To do

These are candidates, not commitments. Build one only when failed benchmark
trajectories show the need. Move shipped work to the [changelog](../CHANGELOG.md);
record rejected proposals and their reasons under
[Deliberately absent](../README.md#status).

## To evaluate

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

Because `.rodata.hot` (< 64 kB), `.rodata.cold`, `.hot`, and zero-work startup guards keep
untriggered code and strings off resident pages, each opt-in feature below adds 0 kB to
default-run peak RSS when unconfigured (using `chat.coldBytes` and cold/early guards):

- **Session resume and fork (`--resume <id|last>`, `--fork <id>`).** Replay prior messages
  from the existing session log store into `msgs` when requested, without changing default
  one-shot startup.
- **Lifecycle hooks (`pre_tool`, `post_tool`, `on_edit`, `on_stop`).** Run user-configured
  shell commands (formatters, linters, or policy gates) from `config.toml` around tool
  calls or edits, guarded on `hooks.len != 0`.
- **Scoped subagents via self-exec.** Spawn a sandboxed child `microagent` (~0.5 MB RSS,
  ~130 us startup) with a capped turn/token budget and isolated context that returns to
  0 kB on exit.
- **Lightweight LSP diagnostics (reusing stdio JSON-RPC).** Reuse the bounded stdio
  JSON-RPC framing from `src/mcp.zig` behind an opt-in `[lsp]` config to query
  `zls`, `pyright`, `rust-analyzer`, or `tsserver` for compiler/type errors right after
  edits, at 0 kB RSS when unconfigured.
- **Multimodal image attachments (`--image <path>`).** Base64-encode local PNG, JPEG, or
  WebP files into OpenAI `image_url` content parts for UI and visual debugging, guarded
  on `images.len != 0` so text-only runs pay 0 kB.
- **Opt-in built-in `fetch` tool.** Reuse the existing zero-libc HTTPS/TLS/decompression
  client in `std.http.Client` and `src/net.zig` with SSRF/loopback guards and byte caps
  so runs can read web documentation without an external MCP server.
- **Symbol outline and repo-map mode.** Extract compact file and symbol signatures via
  existing `ast-grep` / `rg` for lower exploration input-token spend.
- **All-features-on benchmark, scale sweep (10 to 10B), and hotpath fixing.** Benchmark
  with every opt-in feature enabled simultaneously (sandbox, skills, MCP, OTEL, hooks,
  LSP, `--output-schema`, `--output-file`, parallel read-only tools, session log,
  compaction) across 10x scale sweeps and optimize any hotpaths exposed with Callgrind
  flamegraphs.
