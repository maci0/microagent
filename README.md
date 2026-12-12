<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo-dark.svg">
    <img src="docs/logo-light.svg" width="420" height="117" fetchpriority="high" decoding="async" alt="microagent">
  </picture>
</h1>

<p align="center">
  A coding agent that runs in under 1 MB of memory: one static binary, built to run unattended in review loops and benchmarks.
</p>

---

microagent takes a task, talks to any OpenAI-compatible model, and edits the tree in front of it
with nine tools: `bash`, `read`, `write`, `edit`, `multi_edit`, `search`, `ast`, `git`, `todo`. It was written to be the
agent a [gauntlet](https://github.com/maci0/gauntlet) review loop or a
[Harbor](https://github.com/laude-institute/harbor) benchmark container calls hundreds of times.

## Why

Agent CLIs are built for a person at a terminal: a TUI, a node or python runtime, an install step,
plugins, session state. None of that helps when a script calls the agent in a loop or drops it into
a container that has nothing installed. microagent is the other shape:

- **A memory footprint you can ignore.** About 0.6 MB resident at start, 0.9 MB for the first
  response, 1.6 MB after 50,000 streamed frames. At `--version`, `grok` holds 25 MB,
  `codex` 28 MB, `claude` 37 MB, `opencode` 198 MB and `kimi` 326 MB. A hundred idle copies are
  60 MB of microagent and 2.5 GB of `grok`.
- **Nothing to install.** One Zig binary of about 0.9 MB with no runtime. On Linux it links no C
  library at all, so the one static file runs in any Linux container of its architecture.
- **Starts in microseconds.** The harness is under 1% of a turn; the model and the tools are the
  run. Kimi and opencode burn three quarters of a second of CPU just to print their version.
- **Script-shaped output.** stdout is the answer plus one JSON usage line per response. Everything
  else goes to stderr. Exit codes separate "finished", "failed", "bad invocation" and "stopped at a
  ceiling".
- **Bounded runs.** Default turn and response-token ceilings, optional spend and wall-clock
  limits, and no retry after the provider produces content. A stable prompt prefix supports caching.
- **Small on purpose.** No subagents, no plugins, no TUI. Skills and MCP servers are yours to add.
  Four public remote tools (web search, library docs, GitHub code search, repository wikis) are off
  until a `[tools.<name>]` table enables one. Enabled without a key, a preset connects on first use,
  from schemas shipped in the binary ([tool set](docs/usage.md#tool-set) has the exact rule). A
  fresh config enables none.

## What it looks like

A fresh build on this machine (x86_64 Linux, Zig 0.17.1):

```console
$ zig build -Doptimize=ReleaseSmall
$ python3 bench/maxrss.py ./zig-out/bin/microagent --version    # peak resident kB
612
$ hyperfine -N -w 5 -r 30 './zig-out/bin/microagent --version'
  Time (mean ± σ):     130.0 µs ±  64.5 µs    [User: 87.1 µs, System: 4.4 µs]
```

The release assets and `make` use `ReleaseSmall`, the release mode with the smallest footprint;
all three modes are compared in [docs/benchmark.md](docs/benchmark.md#memory-footprint).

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

Prebuilt binaries for `x86_64-linux-musl`, `aarch64-linux-musl`, `x86_64-macos` and `aarch64-macos`
are on the [releases page](https://github.com/maci0/microagent/releases), each with a `.sha256`
sidecar, the `LICENSE`, and an SPDX inventory (`microagent-$v.spdx.json`). The inventory lists the
assets with their digests, records that the binaries carry no third-party code and link no libc,
and names the Python packages pinned for the linters and the benchmark adapter, none of which ships
in a release. Each asset also carries a SLSA provenance attestation from the
release workflow, verifiable with `gh attestation verify`. Pick your machine's target:

```sh
v=v0.42.0 t=x86_64-linux-musl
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

Version 0.42.0. What works: the tool loop against OpenRouter, DeepSeek, OpenAI and any other
OpenAI-compatible endpoint; an interactive session with `--repl`; repository instructions read
from `AGENTS.md`; skills; MCP servers over stdio and over HTTP; the Agent Client Protocol
(`microagent acp`) for editor and harness clients; the session log; OpenTelemetry export;
verified self-update; reproducible release builds for Linux and macOS.

Deliberately absent: session restoration across process restarts, parallel tool calls, a TUI and
Windows builds. ACP can resume sessions retained by the current connection; gauntlet's `--retries`
reruns a whole review. Not built yet: subagents and language-server tools;
[docs/todo.md](docs/todo.md) says what would settle each. What the harness costs, and which
optimizations were measured and rejected, is in [docs/performance.md](docs/performance.md).

Known limits: credential protection is a filename rule, so a key file with an unrecognized name, or
a path a command builds at run time, is still readable. [docs/threat-model.md](docs/threat-model.md)
lists this and the other gaps, ranked.

## Documentation

| | |
| --- | --- |
| [docs/usage.md](docs/usage.md) | every flag, variable, config key, tool and output format |
| [docs/benchmark.md](docs/benchmark.md) | memory footprint, startup, token overhead, Terminal-Bench 4.0 and 2, Aider polyglot, DeepSWE, SWE-bench Verified, head to head with opencode |
| [docs/performance.md](docs/performance.md) | where the CPU goes, what was optimized, what was measured and left alone |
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
