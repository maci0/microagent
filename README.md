<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo-dark.svg">
    <img src="docs/logo-light.svg" width="420" height="117" fetchpriority="high" decoding="async" alt="microagent">
  </picture>
</h1>

<p align="center">
  A coding agent in one static binary — <strong>~0.41 MB peak RSS</strong> (<strong>1.44 MB</strong> with every feature on), zero libc, built for unattended review loops and billion-scale throughput.
</p>

---

microagent takes a task, talks to any OpenAI-compatible model, and edits the tree in front of it
with twenty-one built-in tools (`bash`, `read`, `write`, `edit`, `multi_edit`, `search`, `ast`,
`git`, `todo`, `outline`, `glob`, `tree`, `read_many`, `diff`, `apply_patch`, `json_edit`,
`memory`, `file_ops`, `stat`, `find_symbol`, `think`) plus six opt-in tools (`fetch`, `subagent`,
`lsp`, `bg_process`, `http`, `ask_user`) — all with ultra-terse schemas to minimize prompt tokens.
It was written to be the agent a [gauntlet](https://github.com/maci0/gauntlet) review loop or a
[Harbor](https://github.com/laude-institute/harbor) benchmark container calls hundreds of times.

## Why

Agent CLIs are built for a person at a terminal: a TUI, a node or python runtime, an install step,
plugins, session state. None of that helps when a script calls the agent in a loop or drops it into
a container that has nothing installed. microagent is the other shape:

- **~0.41 MB peak memory (1.44 MB with every feature on).** On x86_64 Linux (`ReleaseSmall`, `v0.70.0`),
  peak resident memory is **424 kB** (0.41 MB) for a single streamed frame, **516 kB**
  for 5,000 frames, **900 kB** (0.88 MB) for 50,000 frames, **556 kB** (0.54 MB) for `--version`,
  and **1,472 kB** (1.44 MB) with every opt-in feature enabled simultaneously (Landlock sandbox,
  `AGENTS.md`, `SKILL.md`, live MCP server, OTLP OpenTelemetry, `[hooks]`, `fetch`, `subagent`,
  `bg_process`, `http`, `ask_user`, `[lsp]`, `--image`, `--output-schema`, `--output-file`,
  `deny_commands`, and session log via `bench/memory_all_features.py`) in a
  [loopback benchmark](docs/benchmark.md#memory-footprint).
- **Billion-scale linear throughput.** Parses **100 GB of SSE content frames** in **14.75 s**
  (**138.36 M frames/s**, **6.78 GB/s**) at a flat **1.64 MB** peak RSS, **100 GB of SSE tool-call
  frames** in **74.58 s** (**11.17 M frames/s**, **1.34 GB/s**) at **0.96 MB** RSS, compacts a
  **1.06 GB** (128,000-message) conversation in **16.5 ms** (64.2 GB/s), and runs all 28 tools
  concurrently across **280B aggregate bytes** in **29.46 s** (**9.50 GB/s** aggregate, **14.30 MB**
  combined RSS) ([billion-scale benchmarks](docs/benchmark.md#billion-scale-benchmarks)).
- **Nothing to install.** One Zig binary of about 1.2 MB with no runtime. On Linux it links no C
  library at all, so the one static file runs in any Linux container of its architecture.
- **Starts in microseconds.** The harness is under 1% of a turn; the model and the tools are the
  run. Kimi and opencode burn three quarters of a second of CPU just to print their version.
- **Script-shaped output.** stdout is the answer plus one JSON usage line per response. Everything
  else goes to stderr. Exit codes separate "finished", "failed", "bad invocation" and "stopped at a
  ceiling".
- **Bounded runs.** Default turn and response-token ceilings, optional spend and wall-clock
  limits, and no retry after the provider produces content. A stable prompt prefix supports caching.
- **Small on purpose.** No plugins, no TUI. Skills, MCP servers, and opt-in tools (`fetch`,
  `subagent`, `lsp`, `bg_process`, `http`, `ask_user`) are off by default with 0 kB RSS overhead.
  Four public remote tools (web search, library docs, GitHub code search, repository wikis) are off
  until a `[tools.<name>]` table enables one. Enabled without a key, a preset connects on first use,
  from schemas shipped in the binary ([tool set](docs/usage.md#tool-set) has the exact rule). A
  fresh config enables none.

## Benchmarks

![23 harnesses on DeepSeek-V4.1-Flash-1017, full FrontierHarness suite](docs/charts/frontier-harness-deepseek.svg)

On the full [FrontierHarness Eval v1.1.0](docs/benchmarks/frontier-harness-deepseek.md) suite (62
tasks x 4 attempts) with `deepseek-v4.1-flash-1017`, `microagent` passed **165/248 (66.5%)**, tied
8th of the 23 harnesses on the leaderboard for that model (leader: Codex CLI, 69.4%), counting
the best of the original run and reruns of its failed trials. It spent the least agent time per
pass (**35.3 min**, field 40 to 77) and the most output tokens, which put its cost at **$0.444
per pass**, about twice the field's typical $0.20 to $0.28. Most of the 83 failures are wrong
answers on tasks the field also rarely passes. Regenerable via
`python3 bench/gen_frontier_chart.py`.

![FrontierHarness Eval v1.1.0 10-harness comparison on Muse](docs/charts/frontier-harness-muse.svg)

On [FrontierHarness Eval v1.1.0](docs/benchmarks/frontier-harness-muse.md) (`meta/muse-ember-1.1:free`,
isolated Docker containers, default configs & tools), `microagent` passed **19/20 (95.0%)** across
all 24 evaluated tasks completing within the 10-minute runner cap (**19/24 = 79.2%** overall), with
an **87.8%** aggregate prompt-cache hit rate (**4,048,792** cached / **4,613,562** input tokens)
and a median passing task cost of **137.8k** input tokens and **108.5 s** agent time. Across the
**5-task × 10-harness (50-trial) head-to-head**, `microagent` ranked **#1 in input tokens**
(**600.0k** vs `codex` **717.5k**, `claude-code` **826.0k**, `kimi-code` **915.9k**, `pi` **1.35M**,
`mini-swe-agent` **1.40M**, `grok-build` **1.59M**) and **#1 in end-to-end wall time** (**720.8 s**
vs `opencode` **839.6 s**, `kimi-code` **847.9 s**, `claude-code` **1,775.7 s**, `codex` **1,827.8 s**).
Regenerable via `python3 bench/gen_frontier_chart.py`.

![Peak resident memory vs other coding agents and across microagent releases](docs/charts/memory-footprint.svg)

![Hot-path CPU speedups from v0.42.0 to v0.54.0](docs/charts/optimization-speedups.svg)

![Billion-scale SSE streaming, conversation compaction, and SIMD throughput](docs/charts/billion-scale.svg)

![CPU instruction flamegraph for 5,000-frame loopback run](docs/charts/flamegraph-loopback.svg)

| Workload (`ReleaseFast`, x86_64 Linux, Zig 0.17.1) | Scale | Time | Throughput | Peak RSS |
| --- | ---: | ---: | ---: | ---: |
| SSE content frames (`stream.applyFrame`) | 100 GB (2.04B frames) | 14.75 s | 138.36 M frames/s (6.78 GB/s) | 1.64 MB (flat) |
| SSE tool-argument frames (`stream.applyFrame`) | 100 GB (833M frames) | 74.58 s | 11.17 M frames/s (1.34 GB/s) | 0.96 MB (flat) |
| Conversation compaction (`ToolIndex.compact`) | 1.06 GB (128,000 msgs) | 16.45 ms | 64.19 GB/s | 1.04 GB (input) |
| SIMD terminal sanitization (`chat.terminalSafe`) | 1,000,000,000 bytes (1 GB) | 25 ms | 40.82 GB/s | O(1) |
| SIMD answer sanitization (`chat.terminalSafeAnswer`) | 1,000,000,000 bytes (1 GB) | 26 ms | 38.88 GB/s | O(1) |
| SIMD JSON escaping (`chat.writeJsonContent`) | 1,000,000,000 bytes (1 GB) | 39 ms | 25.90 GB/s | O(1) |

## What it looks like

A fresh build on this machine (x86_64 Linux, Zig 0.17.1):

```console
$ zig build -Doptimize=ReleaseSmall
$ make memory                                                 # loopback peak resident kB
    1 frames: 424 kB median, limit 1050 kB
 5000 frames: 516 kB median, limit 1200 kB
50000 frames: 900 kB median, limit 1600 kB
$ python3 bench/maxrss.py ./zig-out/bin/microagent --version  # peak resident kB
556
$ python3 bench/memory_all_features.py ./zig-out/bin/microagent
all-features (   1 frames): 1472 kB median (1.44 MB)
all-features (5000 frames): 1472 kB median (1.44 MB)
```

The release assets and `make` use `ReleaseSmall`, the release mode with the smallest footprint;
all three modes are compared in [docs/benchmark.md](docs/benchmark.md#memory-footprint), and
per-tool **1 → 100B** scale sweeps and individual SVG charts for all 28 tools live in
[docs/benchmarks/README.md](docs/benchmarks/README.md).

A run prints the model's answer to stdout and a usage line after each response; tool calls show on
stderr as a one-line gutter such as `⏺ read: src/main.zig`, with the tool name in bold when
stderr is a terminal and `NO_COLOR` is unset:

```json
{"type":"usage","usage":{"prompt_tokens":910,"cached_tokens":832,"completion_tokens":18,"reasoning_tokens":0,"total_tokens":928}}
```

On a 23-task stride sample of Terminal-Bench 2, same model and containers, microagent solved 11
against opencode's 7, and finished every trial where opencode hit 12 setup or timeout exceptions.
It also spent about 1.9x the input tokens. Details, caveats and error bars are in
[docs/benchmark.md](docs/benchmark.md).

## Install

Quickstart (detects OS/arch, downloads the latest release, verifies SHA-256, and installs to
`~/.local/bin`):

```sh
curl -fsSL https://raw.githubusercontent.com/maci0/microagent/main/install.sh | sh
```

Override the destination with `MICROAGENT_INSTALL_DIR` or pin a release with `MICROAGENT_VERSION`
(for example, `MICROAGENT_VERSION=0.73.1`).

Prebuilt binaries for `x86_64-linux-musl`, `aarch64-linux-musl`, `x86_64-macos` and `aarch64-macos`
are on the [releases page](https://github.com/maci0/microagent/releases), each with a `.sha256`
sidecar, the `LICENSE`, and an SPDX inventory (`microagent-$v.spdx.json`). The inventory lists the
assets with their digests, records that the binaries carry no third-party code and link no libc,
and names the Python packages pinned for the linters and the benchmark adapter, none of which ships
in a release. Each asset also carries a SLSA provenance attestation from the
release workflow, verifiable with `gh attestation verify`. Or download manually:

```sh
v=v0.73.1 t=x86_64-linux-musl
curl -fLO https://github.com/maci0/microagent/releases/download/$v/microagent-$v-$t
curl -fLO https://github.com/maci0/microagent/releases/download/$v/microagent-$v-$t.sha256
# GNU coreutils spells it sha256sum, macOS ships shasum; both read the same
# `<digest>  <name>` line. Which one a host has is probed, not read off its name.
if command -v sha256sum >/dev/null 2>&1; then sum=sha256sum; else sum="shasum -a 256"; fi
$sum -c microagent-$v-$t.sha256 && mkdir -p ~/.local/bin && install -m 755 microagent-$v-$t ~/.local/bin/microagent
```

`microagent update` replaces an installed binary with the latest release after checking its digest.
`microagent upgrade` is an alias for the same command.

Or build it. Zig is the only requirement, but an optimized build (either command
below) needs exactly 0.17.1, the compiler the release assets are built with, and
refuses any other:

```sh
zig build -Doptimize=ReleaseSmall     # zig-out/bin/microagent
make install                         # the binary, docs/microagent.1 and LICENSE into ~/.local
```

A packager stages the same three files with `make install PREFIX=/usr DESTDIR=$pkgdir`, which
writes `$pkgdir/usr/bin/microagent` mode 755, `$pkgdir/usr/share/man/man1/microagent.1` and
`$pkgdir/usr/share/licenses/microagent/LICENSE` mode 644, and nothing else. `BINDIR`, `MANDIR` and
`LICENSEDIR` move those three directories.

The binary links no library, but the `search`, `ast` and `git` tools exec `rg`, `ast-grep` and
`git`, so every install needs those three on `PATH`, and a package should depend on them.

## First run

`microagent setup` creates the config from the template and asks about the provider, built-in
tools, remote endpoints, repository instructions, skills and sandbox. Enter keeps current values.
Run it again to change settings, or pass `--config path/to/config.toml` for another file. Or skip
the file and use the environment:

```sh
export MICROAGENT_API_KEY=sk-...                        # any OpenAI-compatible provider's key
export MICROAGENT_BASE_URL=https://api.openai.com/v1   # no default: one source must name it
export MICROAGENT_MODEL=gpt-4o-mini                    # default deepseek/deepseek-v4-flash

microagent "fix the failing test and run it"
```

All three may also be written in the config file (`model`, `base_url`, `api_key`); a flag beats the
variable, which beats the file. There is no default provider and no key file. The file also takes
extra request headers for routers that need one (`headers`), and the list of models an ACP client
may switch among (`models`, `discover_models`); see [provider settings](docs/usage.md#provider-settings).

For OpenCode Zen, set `MICROAGENT_BASE_URL=https://opencode.ai/zen/v1`; for OpenCode Go,
use `https://opencode.ai/zen/go/v1`. Set `MICROAGENT_API_KEY` to your OpenCode API key and
`MICROAGENT_MODEL` to a Chat Completions model ID such as `kimi-k2.6`, without the
`opencode/` or `opencode-go/` prefix. [Provider setup and API limits](docs/usage.md#opencode-zen-and-go)
are in the usage reference.

For an interactive session, run `microagent --repl`. Enter one prompt per line;
conversation history carries over. Exit with `/quit` or Ctrl-D. The usual flags apply,
and turn, time and token spending ceilings reset for each prompt.

`microagent --help` lists every flag. `microagent schema` prints a CLI Spec 0.3 document and reads
no config. `-o json` asks `--version`, `setup` and `update` for one JSON document (`schema`
prints one either way); the model's stdout stays text. [docs/usage.md](docs/usage.md) is the full reference: flags and
environment variables, the config file, the tools and their credential guards, the stdout and
session-log formats, exit codes, retries, gauntlet and ACP clients, and self-update.

## OpenTelemetry

Export is off until an endpoint is named, unlike the spec's localhost default, so a run makes no
connection nobody asked for:

```sh
export OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318     # OTLP/HTTP JSON, the only protocol
export OTEL_EXPORTER_OTLP_HEADERS="authorization=Bearer%20$TOKEN"
TRACEPARENT=00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01 microagent "fix the test"
```

A run exports an `invoke_agent microagent` root span (parented by a valid `TRACEPARENT`), a
`chat {model}` span per model request and an `execute_tool {tool}` span per tool call, with GenAI
semantic-convention attributes, plus cumulative `gen_ai.client.token.usage` and
`gen_ai.client.operation.duration` histograms. Prompts, file contents, tool arguments and results
are never exported. `OTEL_SERVICE_NAME`, `OTEL_RESOURCE_ATTRIBUTES`, `OTEL_METRIC_EXPORT_INTERVAL`
and `OTEL_SDK_DISABLED` work as the spec says, `OTEL_TRACES_EXPORTER` and `OTEL_METRICS_EXPORTER` take
`otlp` or `none`, the logs settings are ignored, and any other `OTEL_EXPORTER_OTLP_*` variable exits 2. A collector that is down costs a line on stderr, never the run. Details are in
[docs/usage.md](docs/usage.md#opentelemetry).

## Status

Version 0.73.1. What works: the tool loop against OpenRouter, DeepSeek, OpenAI and any other
OpenAI-compatible endpoint; parallel read-only tool calls (`read`, `search`, `git`, `ast`,
`outline`, `fetch`, `lsp`, `skill`); symbol outline and repo-map (`outline`); opt-in SSRF-guarded
web fetch (`fetch = true`); multimodal image attachments (`--image <path>` and mid-session `read`
on PNG/JPEG/WebP/GIF files); structured output
(`--output-schema`) and atomic answer capture (`--output-file`); session resume and fork
(`--resume <id|last>`, `--fork <id>`); lifecycle hooks (`[hooks]`); opt-in scoped self-exec
subagents (`subagent = true`); opt-in lightweight stdio LSP diagnostics (`[lsp]`); nonblocking
kernel writeback (`fsync = false` default); event-driven idle waits (Linux `pipe2` OTLP self-pipe,
`Io.Event` waits, bounded spinlocks); an interactive session with `--repl`; repository
instructions read from `AGENTS.md`; skills; MCP servers over stdio and over HTTP; the Agent
Client Protocol (`microagent acp`) for editor and harness clients; the session log;
OpenTelemetry export; verified self-update; reproducible release builds for Linux and macOS.

Deliberately absent: a TUI and Windows builds. Future candidates are tracked in
[docs/todo.md](docs/todo.md). What the harness costs, and which optimizations were measured and
rejected, is in [docs/performance.md](docs/performance.md), with per-tool and all-28-tools
concurrent `1 -> 100B` sweeps in [docs/benchmarks/](docs/benchmarks/README.md).

Known limits: credential protection is off by default (`guard_credentials = true` turns it on), and
it is a filename rule, so a key file with an unrecognized name, or a path a command builds at run
time, is still readable. [docs/threat-model.md](docs/threat-model.md)
lists this and the other gaps, ranked.

## Documentation

| | |
| --- | --- |
| [docs/usage.md](docs/usage.md) | every flag, variable, config key, tool and output format |
| [docs/benchmark.md](docs/benchmark.md) | memory footprint, startup, token overhead, Terminal-Bench 4.0 and 2, Aider polyglot, DeepSWE, SWE-bench Verified, head to head with opencode |
| [docs/performance.md](docs/performance.md) | where the CPU goes, power and wakeup efficiency, what was optimized, what was measured and left alone |
| [docs/todo.md](docs/todo.md) | what is not built yet, and what would settle each item |
| [docs/threat-model.md](docs/threat-model.md) | entry points, trust boundaries, controls and open gaps |
| [integrations/harbor](integrations/harbor/README.md) | running microagent inside Harbor benchmark containers |
| [CONTRIBUTING.md](CONTRIBUTING.md) | repository layout, the `make check` gate, tests, releases |
| [CHANGELOG.md](CHANGELOG.md) | every change, by version |

## Development

```sh
make            # ReleaseSmall build, the smallest resident memory
make test       # the whole suite
make test FILTER="usage counters"  # one test, while you are mid-edit
make watch      # the suite again on every source change, until Ctrl-C
make check      # the local gate CI splits across jobs: changelog, docs, format, linters, Debug and ReleaseSafe tests, ReleaseSmall build and staged install
make help       # the main targets
```

## License

MIT, in [LICENSE](LICENSE).
