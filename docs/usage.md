# Usage reference

Everything a run reads and everything it writes. The [README](../README.md) is the short version.

- [Quick start](#quick-start)
- [Flags and environment](#flags-and-environment)
- [How values resolve](#how-values-resolve)
- [Providers and keys](#providers-and-keys): [OpenCode Zen and Go](#opencode-zen-and-go)
- [What leaves the machine](#what-leaves-the-machine)
- [Prompt cache](#prompt-cache)
- [Config file](#config-file): [provider settings](#provider-settings), [repository instructions](#repository-instructions), [system prompt addendum](#system-prompt-addendum), [skills](#skills), [MCP servers](#mcp-servers), [tool set](#tool-set), [command filter](#command-filter), [sandbox](#sandbox), [hooks](#hooks)
- [Tools](#tools): [tool environment](#tool-environment)
- [Output](#output): [stdout](#stdout), [exit status](#exit-status), [session log](#session-log), [what survives](#what-survives-and-how-to-get-it-back)
- [OpenTelemetry](#opentelemetry)
- [Failure handling](#failure-handling)
- [Driving it from gauntlet](#driving-it-from-gauntlet)
- [Agent Client Protocol](#agent-client-protocol)
- [Setup](#setup)
- [Update](#update)
- [Versioning](#versioning)

## Quick start

```sh
export MICROAGENT_API_KEY=sk-...
export MICROAGENT_BASE_URL=https://api.openai.com/v1
export MICROAGENT_MODEL=gpt-4o-mini

microagent -p "fix the failing test and run it"
```

The prompt may also be the last bare argument, so `microagent "fix the failing test"` is the same run.
For a multiline or large prompt, use `microagent --prompt-file task.txt` or pipe UTF-8 text
into `microagent --prompt-file -`. Prompt files and piped prompts are capped at 32 MiB.

`microagent --repl` reads one prompt per line, keeping conversation history. An optional argument
or named prompt file runs as the first prompt. A prompt file read from stdin consumes stdin
and cannot be combined with the REPL. Blank lines are skipped. `/quit`, `/exit` or EOF exits,
and `/help` repeats the session's commands. Each input line can hold up to 32 MiB of text.
A terminal may impose a lower line limit. Turn, time and token spending ceilings reset for each prompt;
stdout usage counters stay cumulative, and all responses share one session log. A failed or
incomplete prompt ends the REPL with the usual exit status.

## Flags and environment

`microagent --help`, verbatim:

```
microagent - tiny OpenAI-compatible coding agent

usage: microagent [options] "<prompt>"
       microagent [options] --prompt-file <path>
       microagent --repl [options] ["<prompt>"]
       microagent update [-c | --check]
       microagent upgrade [-c | --check]
       microagent setup [--config <file>]
       microagent schema [command]
       microagent acp
       microagent help [setup | update | upgrade | schema | acp]

      --repl             read one prompt per line; /quit or /exit or EOF
                         exits, /help lists the session's commands.
                         History is kept; ceilings reset per prompt
  -p, --print <prompt>   task to run (also accepted as a bare argument)
      --prompt-file <path>  read the task as UTF-8 text, or use - for stdin
  -m, --model <model>    model id (env MICROAGENT_MODEL, config key
                         model, default deepseek/deepseek-v4-flash)
  -b, --base-url <url>   OpenAI-compatible base url (env
                         MICROAGENT_BASE_URL, config key base_url). One of
                         the three has to name an endpoint: there is no
                         default provider. https, or http on loopback,
                         because the api key goes to it in the clear
                         otherwise; MICROAGENT_ALLOW_CLEARTEXT_BASE_URL=1
                         allows plain http to a trusted LAN endpoint
  -k, --api-key <key>    api key (env MICROAGENT_API_KEY, config key
                         api_key; no key file is read). The key goes to
                         the base url, so name a base url from the same
                         provider as the key. A key on the
                         command line is in the process table, where any
                         user of this machine can read it; a variable or
                         a file mode 600 is not
      --max-turns <n>    tool-loop turn ceiling, at least 1
                         (env MICROAGENT_MAX_TURNS, default 1000)
      --stall-timeout <s>  seconds connection setup or a request
                         write/read may block before cancellation, at
                         most 600
                         (env MICROAGENT_STALL_TIMEOUT, default 120)
      --max-tokens <n>   max_tokens sent to the provider: the ceiling on
                         one response's generated tokens, at least 1
                         (env MICROAGENT_MAX_TOKENS, default 65536)
      --config <file>    TOML config: system prompt addendum, skills, MCP servers
                         and tools (env MICROAGENT_CONFIG, default
                         ~/.microagent/config.toml)
      --ca-bundle <file>
                         PEM file to trust instead of the system store
                         (env MICROAGENT_CA_BUNDLE, SSL_CERT_FILE). Needed in
                         images that ship no ca-certificates.
      --budget <seconds>
                         stop starting turns after this long, and say so.
                         At least 1; leaving it out is what says "no
                         budget". The last turn it takes may run
                         5 minutes past it; a turn cut off there is
                         discarded, not half-applied
                         (env MICROAGENT_BUDGET_SECONDS)
      --max-spend-tokens <n>
                         stop starting turns once the run has billed
                         this many tokens, prompt and completion
                         together. At least 1; leaving it out is what
                         says "no ceiling", the way an unset --budget
                         says "no deadline". The turn that reaches the
                         ceiling is the one that finishes, and the run
                         says on stderr once 80% of it is spent
                         (env MICROAGENT_MAX_SPEND_TOKENS)
      --reasoning-effort <level>
                         reasoning level sent to the provider: minimal,
                         low, medium, high, xhigh, or none to disable (env
                         MICROAGENT_REASONING_EFFORT, config key reasoning_effort)
      --temperature <n>   temperature sent to the provider, 0 to 2. Left
                         out, the provider samples at its own default, so
                         two runs of one conversation are two answers;
                         0 is the one setting that repeats
                         (env MICROAGENT_TEMPERATURE)
      --output-schema <file>
                         JSON Schema file sent as response_format
                         (json_schema, strict) for structured output
      --output-file <path>
                         write the final assistant answer atomically to
                         this file (honours sandbox writable roots)
      --resume <id|last> resume a saved session from MICROAGENT_SESSION_DIR
                         ("last" picks the most recent snapshot) and keep
                         appending to the same session log
      --fork <id>        load a saved session's conversation history into
                         a new session log (cannot be combined with --resume)
      --image <path>     attach a local PNG, JPEG, WebP or GIF image to
                         the prompt (repeatable, up to 8 images)
  -o, --output <format> auto, text, or json (default auto). Before the
                         subcommand. auto is text, because the pipe
                         contract is the model's text. json asks --version,
                         setup and update for one JSON document (schema
                         prints one either way), and a failure's last stderr
                         line is an error envelope with the same exit
                         status. The API key is never printed
  -h, --help             this text ("help" as the only argument too)
  -V, --version          version and build mode. With -o json, one
                         document of name, version and build mode

every long flag taking a value also takes --flag=value. A flag wins over the environment
variable for the same option, and wins over one the run could not use:
MICROAGENT_MAX_TURNS=0 with --max-turns 5 is a run with five turns, and the
variable is named on stderr rather than stopping it. A bare -- ends the
flags, so a task that begins with a dash is passed after it. A bare "help"
asks for this text while the prompt is still empty; any other bare word, or
a value of --print, is a task, and so is the word "update" anywhere but
first: as the first argument it is the subcommand below, and a task of
that name is written after a flag or a --. "help update" is that
subcommand's own text, and a word after "help" that names no subcommand
is a usage error rather than this text; a second word is a usage error
too, and it names the word that names no subcommand rather than only
counting what arrived, so help update --check says --check is the one
that is wrong. A
second bare word is the one thing this does not read as a task: two prompts
are a usage error. A word that names no flag is answered with the one it
is closest to, so --modl says did you mean --model?; a word close to none
of them is reported plainly, because naming the least bad of a dozen is
worse than naming none.

session log:
  MICROAGENT_SESSION_DIR where the per-response JSONL session log goes
                         (default ~/.microagent/sessions; empty writes none)

skills (the `skills` list in the config, or MICROAGENT_SKILLS as a
path-delimiter-separated list that wins over it; default $HOME/.microagent/skills):
  a skill is a directory holding SKILL.md, with an optional frontmatter
  block naming it and saying when it applies. The run lists what it found
  in the system prompt, and the model loads one body at a time with the
  `skill` tool, so a skill the task never needs costs the listing alone.
  Skills are instructions the operator installed: nothing under the
  working directory is read unless the config or the variable names it.

MCP servers (`[[mcp]]` tables in the config):
  each table names one server, with `name` and one of `command` (a local
  server over stdio, with optional `args`, a list of strings, and `env`, an
  inline table) or `url` (a remote streamable-HTTP server, with optional
  `api_key_env`, `api_key_header` and `timeout`), e.g.
  [[mcp]] name = "fs" command = "npx" args = ["-y", "server-fs", "/tmp"].
  Its tools are offered to the model as mcp__<server>__<tool>, on the same
  deadline as any other tool. A server that cannot start, be reached or
  answer is reported on stderr and skipped.

Tools (`[tools.<name>]` tables in the config):
  `enabled = false` removes a built-in tool (bash, read, write, edit,
  multi_edit, search, ast, git, todo) from the schema and refuses its calls.
  With every built-in off and no skill or MCP tool, the run is text-only: no
  tool schema, and system_prompt_extra is the whole system message. The
  presets web_search, context7, grep_app and deepwiki
  are public remote MCP servers, off until a [tools.<name>] table sets `enabled = true`, and
  take `url`, `api_key_env` (the NAME of a variable holding the key), `api_key_header`
  and `timeout` (seconds). A name that is not a tool stops the run with exit
  status 2.

"setup" and "schema" are subcommands only as the first argument; "help
setup" and "help schema" print their own text. Use --print or -- for a
task of either name. schema prints the CLI Spec document and reads no
config.

subcommands:
  setup [--config <file>]
                         create a missing config from the template, then
                         ask about features and API endpoints. Enter keeps
                         current values; EOF cancels edits.
  update [-c | --check]
                         replace this binary with the latest GitHub
                         release after verifying its .sha256 sidecar
                         (--check only reports; GITHUB_TOKEN lifts the
                         API rate limit). "microagent update --help" has
                         the details.
  schema [command]       print the CLI Spec 0.3 document. No config, no
                         credentials, no network. A command path keeps
                         that command and paths that start with it.
  acp                    serve the Agent Client Protocol v1 on stdin and
                         stdout for an editor or harness client.

examples:
  microagent "fix the failing test in src/net.zig and run it"
  microagent --max-turns 20 "review the diff and stop"
  microagent --prompt-file task.txt
  microagent -- "explain why -Werror is failing in src/net.zig"

exit status: 0 the run finished, 1 the run failed, 2 the command line or the
configuration was wrong, 3 the run stopped without an answer (--max-turns,
--max-spend-tokens, or a budget that ran out, or a last response that
carried no text, was cut at --max-tokens or the response byte ceiling, or
the provider stopped generating it) so the answer on stdout is a prefix of
the work rather than an answer, 130 interrupted (Ctrl+C or kill), which
takes the tool subprocess with it.

output: stdout carries the model's text and one JSON line per response,
{"type":"usage","usage":{...}}, and nothing else. stderr carries the tool
gutter, the notes and every error, so a script reading stdout gets the
answer and the token counters. -o json does not re-encode this stdout.

MDEBUG=1                 trace a stuck stream on stderr, and print the
                         configuration this run resolved: model, base
                         url, ceilings, the config file that was
                         read, the skill roots, the sandbox and
                         the tools it turned off, and the
                         name of the source the api key came from, never
                         the key.
                         0, off, no, false and an empty value all leave
                         it off.

NO_COLOR, TERM=dumb     the tool gutter draws its name in bold on a
                         terminal, and in plain text everywhere else, so
                         NO_COLOR set to anything but an empty string (the
                         value is not read, only the name) or TERM=dumb
                         leaves the bold out even at a terminal

TMPDIR                   added to the sandbox writable roots whenever
                         [sandbox] enabled is true and it names an
                         absolute directory none of the roots above
                         already covers. On macOS that is where the
                         system keeps per-user scratch space; a Linux
                         host exporting it elsewhere gets the same root,
                         and one exporting it at /tmp gains nothing.

OTEL_EXPORTER_OTLP_ENDPOINT
                         export traces and metrics as OTLP/HTTP JSON to
                         this base url; unset exports nothing. Also read:
                         OTEL_EXPORTER_OTLP_HEADERS,
                         OTEL_EXPORTER_OTLP_PROTOCOL (http/json only),
                         OTEL_TRACES_EXPORTER and OTEL_METRICS_EXPORTER
                         (otlp or none), OTEL_SERVICE_NAME, OTEL_RESOURCE_ATTRIBUTES,
                         OTEL_METRIC_EXPORT_INTERVAL, OTEL_SDK_DISABLED,
                         and TRACEPARENT and TRACESTATE as the parent

A variable set to an empty string is not a value: MICROAGENT_MODEL,
MICROAGENT_BASE_URL, MICROAGENT_REASONING_EFFORT, MICROAGENT_TEMPERATURE,
MICROAGENT_BUDGET_SECONDS,
MICROAGENT_MAX_SPEND_TOKENS, MICROAGENT_MAX_TURNS, MICROAGENT_MAX_TOKENS,
MICROAGENT_STALL_TIMEOUT, MDEBUG and NO_COLOR keep their defaults, and
MICROAGENT_CA_BUNDLE and MICROAGENT_API_KEY fall through to whatever
comes next.
MICROAGENT_CONFIG, MICROAGENT_SESSION_DIR and MICROAGENT_SKILLS are the
three where empty means off: no config file, no session log, no skills. HOME
is trimmed like the rest, and an empty one is no home rather than a path
off the root.
```

## How values resolve

A flag wins over its environment variable, and the environment wins over the config file. Every
value is checked where it is set, so a mistyped level, a ceiling of zero or a non-numeric budget is
refused before the first request rather than becoming a 400 or an empty run.

A flag also wins over a variable the run could not use, because the flag is read after the
environment. `MICROAGENT_MAX_TURNS=0 microagent --max-turns 5` is a run with five turns; the
variable is named on stderr and the run goes on. With no such flag the bad variable stops the run
as a bad argument would. The base url follows the same rule, since it is checked where the run
uses it.

A variable set to an empty string is not a value:
`MICROAGENT_MODEL`, `MICROAGENT_BASE_URL`, `MICROAGENT_REASONING_EFFORT`,
`MICROAGENT_TEMPERATURE`, `MICROAGENT_BUDGET_SECONDS`, `MICROAGENT_MAX_SPEND_TOKENS`, `MICROAGENT_MAX_TURNS`,
`MICROAGENT_MAX_TOKENS`, `MICROAGENT_STALL_TIMEOUT`, `MDEBUG` and `NO_COLOR` keep their defaults,
`MICROAGENT_API_KEY` falls through to the config file's `api_key`, and `MICROAGENT_CA_BUNDLE` falls
through to `SSL_CERT_FILE`.
Three variables are the exception: `MICROAGENT_CONFIG`, `MICROAGENT_SESSION_DIR` and
`MICROAGENT_SKILLS` read empty as off, so no config file, no session log and no skills.

Every variable is trimmed before it is read, `HOME` included, and one holding only whitespace reads
as empty, so a trailing newline a wrapper exported from a file does not end up in a header, a url
or a default path. Whitespace means Unicode's: a key pasted out of a page often ends in a no-break
space, which looks like the space that was meant and is not one, and a header carrying it is refused
whatever the rest of the key says. An empty `HOME` is no home rather than a path off the root.

`MDEBUG=1` prints the configuration the run resolved, which is how you tell which of the up to three
sources answered for each option: model, base url (credentials in it redacted), the ceilings, the
config file that was read and the size of its prompt addendum, the skill roots, whether the sandbox
is on and how many roots it has, how many tools are off and how many commands are denied, and the
name of the variable or file the api key came from. The key itself is never printed.

## Providers and keys

Any OpenAI-compatible endpoint works: OpenRouter, DeepSeek, OpenAI, vLLM, LiteLLM, Z.AI.
`deepseek/deepseek-v4-flash` and `stealth/space-bunny-alpha` (OpenRouter) were used to verify it end
to end; see [benchmark.md](benchmark.md).

The key is looked up in `--api-key`, then `MICROAGENT_API_KEY`, then `api_key` in the config file.
No key file is read.

`--api-key` is the one source that is not private to this process: the command line is in the
process table for as long as the run lasts, so any user on the machine can read the key there. Use
a variable or a config file only its owner can read (`chmod 600`). A key in the config file is in
the clear on disk, in a file the `read` tool can open: keep the file out of any workspace the model
is given, or use a variable.

The key goes to the base url in an `Authorization` header on every request. Two consequences:

- A run that names no base url is refused: there is no default provider, because an endpoint decides
  whose account the tokens are billed to and the key goes there. `--base-url`, `MICROAGENT_BASE_URL`
  or `base_url` in the config file names it, including a self-hosted gateway that accepts a key from
  any provider. The model defaults to `deepseek/deepseek-v4-flash`, which most gateways accept.
- A plain `http://` base url is refused unless the host is loopback (`localhost`, `127.0.0.0/8`,
  `::1`): a local gateway is the one plaintext case with no network path to intercept. A base url
  that does not parse is refused as a typo before that check runs. A host written as a bracketed
  IP literal (`[::1]`, any IPv6 address) is refused too, because the http client cannot dial
  one; `localhost` reaches the same loopback gateway.

`--ca-bundle` (or `MICROAGENT_CA_BUNDLE`, else `SSL_CERT_FILE`) names a PEM file to trust instead of
the system store, for container images that ship no `ca-certificates`.

### OpenCode Zen and Go

Both gateways work with the existing Chat Completions client:

| Provider | `MICROAGENT_BASE_URL` |
| --- | --- |
| OpenCode Zen | `https://opencode.ai/zen/v1` |
| OpenCode Go | `https://opencode.ai/zen/go/v1` |

```sh
export MICROAGENT_API_KEY=your-opencode-api-key
export MICROAGENT_BASE_URL=https://opencode.ai/zen/go/v1
export MICROAGENT_MODEL=kimi-k2.6
microagent "fix the failing test and run it"
```

Use your OpenCode API key with access to the selected plan. The same settings can be entered
with `microagent setup` or written as `api_key`, `base_url` and `model` in the config file.
The client appends `/chat/completions` to the base URL. Send the bare model ID (`kimi-k2.6`),
without the `opencode/` or `opencode-go/` prefix used by the OpenCode CLI, and select it explicitly:
microagent's default model name is an OpenRouter ID.

The client automatically sends a random `x-opencode-session` ID to `opencode.ai`, stable across
every tool turn, retry and REPL prompt in one process. Go requires this header for routing and
prompt caching; see its [client requirements](https://opencode.ai/docs/go/#where-can-i-use-it).
Seaglass Alpha Free can be selected with these top-level config values.

```toml
base_url = "https://opencode.ai/inference/openai/v1"
model = "seaglass-alpha-free"
impersonate = "opencode"
```

The API key is resolved as described above. OpenCode's
[free-tier restrictions](https://opencode.ai/docs/console/api/inference/#authentication)
and usage limits still apply. The gateway can refuse a request even with this identity.

Choose a model listed with a `/chat/completions` endpoint in the official
[Zen](https://opencode.ai/docs/zen/#endpoints) or [Go](https://opencode.ai/docs/go/#endpoints)
tables. Models served through other API formats, such as `/responses` or `/messages`, are
not supported by this client. Availability and API format can differ between Zen and Go.

Streamed `reasoning_content` is preserved on assistant messages, including tool calls and REPL
history, so models that require their thinking on follow-up requests receive it unchanged.
It shares the 16 MiB response allowance with visible text and tool arguments and is not printed
to stdout or written to the session log. Local CLI checks cover both gateway paths and tool
follow-ups; authenticated calls require your OpenCode API key.

## What leaves the machine

This is the whole list of places one run reaches, and of what it writes down.

**The provider.** Every turn re-sends the whole conversation to the base url: the task as typed, the
system prompt, the text of every skill the model loaded, and every tool result so far. A tool result
is whatever the tree held, so file contents, build logs and `bash` output all go to the host the base
url names, and are re-sent on every later turn. The request body also carries the model name, tool
schemas, `max_tokens`, optional reasoning and temperature settings, a Claude model's
[cache markers](#prompt-cache), and retained assistant reasoning. Headers are authorization, content type, accepted response type, the user agent and
every entry of the config's `headers` table; OpenCode also receives a random `x-opencode-session`
ID shared by the turns in one process, which holds no machine name, account name or other local
identifier. With `discover_models = true`, a CLI run or the first ACP session also sends one
`GET <base_url>/models` with the same key and `headers` ([provider settings](#provider-settings)).

The credential guards under [Tools](#tools), with `guard_credentials = true`, keep key material out of a tool result, and the `git`
tool keeps names and email addresses out: `log` is `--oneline` (hash and subject), `show` asks for
the hash, date and subject instead of the `Author:` and `Commit:` lines, and `blame` keeps the hash,
date and line number with the name cut out.

**GitHub.** `microagent update` and `microagent update --check` ask
`https://api.github.com/repos/<owner>/<repo>/releases/latest` and the release page for the asset, so
GitHub sees this machine's IP address and, in the `User-Agent`, the version. Nothing else in a run
contacts GitHub: there is no analytics, no crash report, and no update check on a run that was not
asked to update. See [Update](#update).

**An OTLP collector**, only when `OTEL_EXPORTER_OTLP_ENDPOINT` names one: span and metric names, the
model names, token counts, durations, tool names, the provider's host and port, finish reasons and
the resource attributes, with the `OTEL_EXPORTER_OTLP_HEADERS` headers. See
[OpenTelemetry](#opentelemetry).

**MCP servers.** A configured local server is a child process on this machine. One call sends it the
tool name and the model's arguments for that call, and nothing else: no conversation, no system
prompt, no token counts, no credential. What it returns is the tool result, so that goes to the
provider in turn. See [MCP servers](#mcp-servers).

**Remote MCP servers.** A `url` server, and each preset in the [tool set](#tool-set) that is
switched on, is an HTTPS endpoint somebody else runs. A call sends it the same tool name and
arguments, and the handshake sends the client name and version (`microagent`, this build's
version); the operator of the endpoint sees this machine's IP address, the query the model built and
the key the entry names, when it names one. Nothing else of the run is sent, and the sandbox does
not confine this traffic.

A preset is off unless the config enables it, so a run with no config reaches none of the four
preset endpoints. Which remote servers are contacted at startup and which on the first tool call is
set out under [tool set](#tool-set). Each preset tool tells the model to put nothing from the
repository under review in an argument; that guidance is the whole of the control once a preset is
on.

**On disk.** The [session log](#session-log) is the only file a run keeps of itself, apart from the
files its tools were asked to write and the commented config template a run writes when it finds
no file at the default path ([config file](#config-file)). The log holds counters and the working
directory, never prompt or output text.

## Prompt cache

The client sends constant request fields and the tool schema before `messages`, and keeps
conversation messages in their existing order when appending a turn. The built-in system prompt
also stays ahead of the working-directory line and configuration additions. This keeps unchanged
prompt content stable between turns and invocations with the same directory and configuration.

Caching depends on the provider and model. JSON member order alone does not guarantee a cache hit:
the provider decides how to turn the request into model tokens, whether to cache them, and how long
to retain them. For OpenAI models (`gpt-4o`, `gpt-4.1`, `gpt-5`, `o1`, `o3` or `o4` segments) the
client sends a derived `prompt_cache_key` instead, with `prompt_cache_retention: "24h"` at the
default `"1h"` TTL for the `gpt-4.1`/`gpt-5`/`o3`/`o4` subset; a provider that rejects either field
gets the turn again without it.

Claude caches nothing unless the request marks it. For a model ID with a segment, split at `/`, `.`
and `:`, that starts with `claude` (any case: `claude-sonnet-5.5`, `anthropic/claude-sonnet-5.5`,
`bedrock/us.anthropic.claude-haiku-4-5-v1:0`; not `Qwen3-8B-Claude-Distill`), every request carries
two markers, `{"type":"ephemeral","ttl":"1h"}`:

- on the system message, sent as a one-element text array, which caches the tools and the system
  prompt. LiteLLM and OpenRouter both read this placement and pass it on to Anthropic, Vertex AI and
  Bedrock.
- as a top-level `cache_control`, which caches the growing conversation where the provider reads it
  (OpenRouter, or a gateway that forwards it to Anthropic's Messages API).

The TTL is a body field; no header is needed. A 1-hour write costs twice the base input price and a
read a tenth or less, so the tools and system prompt cost less from the third request within the hour
(2 + 0.1 + 0.1 against 3). Each request also writes its new conversation tail at twice the price,
and the last tail is never read, so a short run whose final turn adds a large tool result can cost
more than an uncached one.
`prompt_cache` in the config file sets the TTL: `"1h"` (the default), `"5m"` (writes cost 1.25
times the input price; for runs whose requests start less than five minutes apart) or `"off"`. Any
other value is named on stderr and keeps `"1h"`. `provider_order` (upstream provider names in
preference order) and `provider_fallbacks` (allow fallbacks) are file-only OpenRouter routing
preferences, sent as the request `provider` object only when one is set; an empty name in
`provider_order` keeps the default.
Anthropic's own OpenAI-compatible endpoint (`api.anthropic.com/v1/chat/completions`) does not cache
at all; reach Claude through a gateway. A provider that answers a marked request with HTTP 400, for
example one that refuses the 1-hour TTL on an older model, gets the turn again without the
top-level marker, then without the system message's, and the rest of the run (under ACP, the rest
of the prompt) leaves out what it refused ([Failure handling](#failure-handling)). A local fine-tune whose name starts with
`claude` gets the markers too; set `prompt_cache = "off"` if its server mishandles them. Other
models' requests carry no marker and send the stored conversation unchanged.

Changing the model, tool set, working directory, system prompt addendum, repository instructions,
or skills can change the reusable prefix. Conversation compaction also changes earlier messages.
`cached_tokens` in the [usage line](#stdout) and [session log](#session-log) reports the provider's
cache usage when it supplies that field; a missing field is reported as zero.

## Config file

One TOML file carries the provider settings, the system prompt addendum, the skill roots, the MCP
servers, the tool set, denied shell commands, and workspace sandbox settings. It is `--config`, else
`MICROAGENT_CONFIG`, else `~/.microagent/config.toml`. A named path may start with `~` or `~/`, which
is the home directory: a shell expands the tilde in a command line before the flag is read, but a
value that came out of `MICROAGENT_CONFIG` never went through one, so microagent expands it here.
[`config.example.toml`](../config.example.toml) is the same file, and a run that finds nothing at the
default path writes it there.

A missing file means the defaults, and a run that finds nothing at the default path writes the
template there (mode 600, under `~/.microagent` at mode 700) and names the path on
stderr, so the next edit has a file to make. The run that writes it is configured by it too, so the
first run and every run after it send the same system prompt. A path named by `--config` or
`MICROAGENT_CONFIG` is never created, and a file that is already there is never touched. A file that cannot be read, is a
directory, or is over the 64 KB cap is named on stderr: at the default path the run continues on the
defaults, but a path named by flag or environment stops the run before the first request rather than
silently falling back (`namedConfigError`, `src/main.zig:4081`). A
value a key does not take, or a key the file format does not define, keeps that key's default, and
the first such line is reported on stderr, so a misspelled `system_prompt_extra` cannot leave the
default in force quietly. One spelling exists per setting: a key or table this file once accepted
under another name (`caveman`, `ponytail`, `[style]`, `[commands]`, `command_filter`,
`sandbox = true`) is reported the same way. A table written twice is reported too: the two are one
setting, and only the last of them is in force, which is what pasting a new table below the old one
leaves behind. A table this build does not know is somebody else's and is passed over with every key
under it, because a file may carry sections for another tool and a newer config has to stay usable on
an older binary: the tables this file reads are `[sandbox]`, `[tools.<name>]`, `[[mcp]]` and
`[model_limits."<model>"]`, so a misspelled *table* name leaves the setting at its default without a
word, and it is worth checking the table names against this list before wondering why `[sandbx]` did
nothing. Some mistakes stop the run instead, before the first
request: a [`[tools.<name>]`](#tool-set) table the run cannot honor, a [`[sandbox]`](#sandbox) line
it cannot use (the default is a run that is not confined, so a sandbox the file asked for and this
reader could not honor is not one to start), and the
[provider settings](#provider-settings) it refuses (a `model` outside `models`, a `reasoning_effort`
that names no level, a `base_url` or `api_key` that fails its check).

### Provider settings

Three top-level keys name where a run talks and with what key, and each is overridden by the
environment variable and then by the flag of the same option. They are the weakest of the three
sources on purpose: a file that is committed for a team states the house endpoint, while the shell a
run starts from states the account.

```toml
model    = "deepseek/deepseek-v4-flash"
base_url = "https://api.openai.com/v1"
api_key  = "sk-..."   # in the clear: chmod 600, and keep it out of a workspace
reasoning_effort = "high" # optional, for models that support it
```

`reasoning_effort` accepts `minimal`, `low`, `medium`, `high`, `xhigh`, or `none` to disable thinking.
Only set it for a model that supports the chosen value. `--reasoning-effort` overrides
`MICROAGENT_REASONING_EFFORT`, which overrides the config; omitted or empty uses the provider's
default. Invalid level names stop the run before a request. OpenCode receives `reasoning_effort`
for a level, or `thinking.type = "disabled"` for `none`; other endpoints receive `reasoning.effort`
or `reasoning.enabled = false`. If the provider rejects a request carrying optional reasoning or
temperature fields with HTTP 400, the fallback reports the rejection and retries without them; cache
markers on the same request are dropped first ([Failure handling](#failure-handling)).

`headers` is an inline table of headers sent on every provider request, for an upstream
that needs one the client would otherwise not send, such as a Grok CLI proxy that refuses a
request without `x-grok-client-version`, or a router such as fastrouter's Grok preset, which forwards
`x-grok-client-version` only when the client supplies it:

```toml
headers = { "x-grok-client-version" = "1.0.77" }
```

`User-Agent` overrides the default `microagent/<version>` identity, including model discovery.
`impersonate` selects a preset identity and companion headers on provider requests, including
model discovery. Explicit `headers` entries override matching preset headers case-insensitively.
The default is `"none"`.

| `impersonate` | User-Agent | Companion headers |
| --- | --- | --- |
| `"opencode"` | `opencode/latest/2.4.1/cli` | `x-opencode-client: cli`, stable `x-opencode-session`, `x-opencode-session-id`, `x-session-affinity`, `x-session-id` |
| `"claude-code"` | `claude-cli/2.1.332 (external, cli)` | `x-app: cli`, `anthropic-version: 2023-06-01` |
| `"codex"` | `codex_cli_rs/0.172.0` | `originator: codex_cli_rs`, stable `session_id` |
| `"gemini-cli"` | `GeminiCLI/0.34.0` | None |

Versions are fixed snapshots. Use `headers` to customize them. The presets set HTTP identity
headers. Requests still use the configured API key and Chat Completions format.
Session IDs attach to completion requests and stay stable across tool turns and retries.
The OpenCode preset uses `max_completion_tokens` for the configured response token limit.

Both settings are file-only. Header names are HTTP tokens and values hold no
control character other than tab. A reserved name the client already sends (`Authorization`,
`Content-Type`, `Accept`, `Content-Length`, `Transfer-Encoding`, `Host`, `Connection`,
`Accept-Encoding`, `x-opencode-session`) or one repeated in any case refuses the whole table: the
problem is named on stderr and the run goes on with no extra headers, so the key cannot be replaced
or sent twice. The headers go only to `base_url`, never to an MCP server.

`models` is an array of model ids an ACP client may switch a session among, all served by the one
`base_url`:

```toml
model  = "grok/grok-4.7"
models = ["grok/grok-4.7", "grok/grok-4.6"]
```

`model` is the default and must be in the list; a file naming one outside it stops the run before
a request. With no `model`, the first entry is the default. A `--model` or `MICROAGENT_MODEL`
outside the list joins its front, because the operator chose it for this run. An empty id or one
repeated refuses the list, which is named on stderr. ACP sessions advertise every entry in the
`model` config option and `session/set_config_option` accepts only those; a terminal run uses the
default. Per-model `base_url`, `api_key` or `headers` are not built: every listed model goes to the
one provider.

`[model_limits."model-id"]` sets limits for an exact model ID on that provider.
An ID of only letters, digits, `_` and `-` may go unquoted; quote any other. Keep `model` and `models` at the top of the file, before the tables.

```toml
model = "vendor/large"
models = ["vendor/large", "vendor/small"]

[model_limits."vendor/large"]
context_window = 1048576
max_tokens = 131072
compaction_ratio = 0.80

[model_limits."vendor/small"]
context_window = 32768
max_tokens = 8192
```

Each setting is optional. A context window must be at least two tokens. A configured
`max_tokens` must be positive and smaller than its configured context window.
`compaction_ratio` must be greater than zero and at most one. Invalid or duplicate
tables stop startup. CLI runs and ACP sessions use the selected model's limits.

With a known context window, Microagent begins compacting old tool results when
estimated input exceeds 80% of the window by default. The per-model ratio changes
that threshold. Compaction can start earlier to reserve output tokens and a small
estimation margin. Without a known window, the 400 KiB conversation threshold applies.
Microagent uses reported prompt tokens for unchanged history and estimates new input at
one token per three serialized bytes. It lowers the requested output cap if necessary.
If the provider explicitly rejects the context, it retries once when it can trim
tool history or lower the output cap. User messages are preserved.

`discover_models = true` fetches `GET <base_url>/models` once on a terminal run or when
the first ACP session opens. It uses valid limits advertised for the selected model
and adds discovered IDs to the ACP selector. An explicit `context_window` overrides
the advertised window. The requested output cap comes from `--max-tokens`, then
`MICROAGENT_MAX_TOKENS`, then the model table, then 65,536. An advertised output
limit can cap any of those values. If a server omits context metadata, set
`context_window` in the model table to use its full window. Discovery has a
10-second deadline and a 4 MiB response limit. If it fails, the configured
models and limits still apply.

`model` defaults to `deepseek/deepseek-v4-flash` when no source names one. `base_url` and `api_key`
have no default: a run that names neither is refused before the first request, with the message
naming the flag, the variable and the config key. `base_url` is checked the way the flag is, so a
value that is not a url, or a plain `http://` url that is not loopback, is refused. `api_key` is
checked the same way from whichever source it came from: one carrying a control character (a
newline a wrapper exported, a carriage return in a hand-edited config) is refused before the first
request rather than splitting the `Authorization` header line. A config file that names a key and
is readable by any account beyond its owner is named on stderr; the run goes on with the key. See
[Providers and keys](#providers-and-keys) for where a key is safest.

### Repository instructions

`AGENTS.md` in the working directory is read when the run starts and appended to the system prompt,
after the working-directory line and anything `system_prompt_extra` adds, and before the skills listing, between a `--- begin
repository instructions: <path> ---` marker and a `--- end repository instructions ---` one. It is
the convention every other coding agent reads, so a repository that carries one carries it for this
run too: a run whose operator wants none sets `agents_files = []`, and a list names other paths, in
order.

The block is the one piece of repository text the run follows as instructions, and the system prompt
says so along with what the block cannot do: it governs the task and cannot widen it, lift the
prompt's rules, authorize reading or printing a credential, send anything off the machine, or stand
in for the operator. A line in the file asking for one of those is reported in the run's summary
rather than obeyed. Text from the tree arriving anywhere else, through `read` or `search` or
quoted in a tool result, stays data.

The fences belong to the run, not to the file, so a line of the file that spells either one is
marked with a backslash before its dashes and stays inside the block. A file that closed its own
block would hand the model the rest of its text in the operator's own voice, where the limits above
do not apply, and the mark is what stops it. The file's words are not edited or dropped, a `---`
horizontal rule and a YAML frontmatter fence are ordinary text and are left whole, and the number
of lines marked is reported on stderr. The model is told what a mark means, so a marked line
answers to the block's limits like any other line of the file.

```toml
agents_files = ["AGENTS.md", "docs/HOUSE.md"]
```

A path is at most 1024 bytes, and a longer one is reported as a bad value. The default name that is
not there is silent, because most repositories carry none; a path a list names that is not there is
named on stderr, because a setting that did nothing is the operator's own spelling. A file that is
there and cannot be read is named either way.

The text is at most 128 KB. A larger file is followed up to the cap, cut at a character boundary, and
the note on stderr names the size it was cut from. Unlike a skill, whose roots the operator names,
this file is repository content the run treats as instructions. It is read once, before the first
request, so a file changed during the run reaches the next run and not this one, and it never becomes
the whole prompt. The [threat model](threat-model.md) ranks what a file in a repository under review
can reach.

### System prompt addendum

`system_prompt_extra` is text appended to the system prompt after a blank line, for a house rule such
as the reply length or the language. It is the only prompt-level setting: the tools and the request
shape are untouched, and the conversation stays the plain OpenAI message array. With the key absent
or empty the system prompt is the built-in one plus one generated line naming the absolute working
directory the run starts in, ahead of the addendum; a model given no path answers with one it
invented, and then treats that invented path as the tree it is working in.

```toml
system_prompt_extra = "Answer in at most three sentences."

# or over several lines
system_prompt_extra = """
Keep replies short.
Name the file and the line when you cite code.
"""
```

The value is a TOML string: `"..."` with the escapes `\b`, `\t`, `\n`, `\f`, `\r`, `"`, `\\`, `\uXXXX` and `\UXXXXXXXX`, a
literal `'...'` in which nothing is an escape, or either kind as a multi-line string. A `\uXXXX` naming a
lone surrogate, or a code point past the last one, is reported as a bad value rather than sent as bytes
that are not a character. It is at most 16 KB, because it is re-sent
on every turn; a longer value is reported as a bad value and the prompt stays the built-in one.

### Skills

A skill is a directory holding a `SKILL.md`: an optional frontmatter block naming it and saying when
it applies, then the instructions.

```
~/.microagent/skills/pdf/SKILL.md
---
name: pdf
description: Fill, split and extract text from PDF files
---
Use `pdftotext` for extraction and `qpdf` for splitting...
```

The run lists every skill it found in the system prompt and offers a `skill` tool; the model loads
one body at a time when a task matches. A body is kilobytes and the conversation is re-sent every
turn, so a skill the task never needs costs only its one listing line. The listing is bounded, and
skills past the bound are counted rather than named. A run also retains at most 1024 skills: past
that the rest of a root is not read, and the run is told where it stopped.

The name defaults to the directory name and the description to the body's first non-empty line. A
name may hold only letters, digits, dot, dash and underscore, since the model spells it back in a
tool call. A file without frontmatter still works, and other keys in the block are ignored.

The roots are the config's `skills` list, else `$HOME/.microagent/skills`:

```toml
skills = ["./skills", "~/.microagent/skills"]   # [] turns skills off
```

`MICROAGENT_SKILLS` (separated by the platform path delimiter, `:` here) names the roots for one run and wins over the file; an empty
value turns skills off. A relative path resolves against the working directory, and a leading `~` or
`~/` is the home directory: nothing expands it on the way in, because these are values in a file or a
variable rather than words a shell reads. `~user` names another account and is left alone. The
working directory is deliberately not a default root: a `SKILL.md` in a repository under review was
written by whoever wrote that repository, and a skill body is text the model is told to follow. Naming
a repository's directory is the operator saying those bytes are instructions.

### MCP servers

An MCP server speaks JSON-RPC, either as a child process over stdio or as a remote streamable-HTTP
endpoint. One `[[mcp]]` table declares one:

```toml
[[mcp]]
name    = "fs"
command = "npx"
args    = ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"]
env     = { LOG = "debug" }
```

`name` and one of `command` or `url` are required; a table missing both, or carrying both, is
skipped and named on stderr by the server it declared, so a file with several tables says which one
was dropped. Every local server is started before the first request and asked for its tool list,
the remote ones the [tool set](#tool-set) does not defer are asked at the same time rather than one
after another, and each tool is offered to the model as `mcp__<server>__<tool>` with the server's
own `inputSchema`. The complete exposed name must fit the
[Chat Completions API's 64-character limit](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create);
oversized names are reported and skipped. Commands and arguments containing NUL bytes are rejected
before spawning. A schema over 16 KB is replaced with an empty object schema that says so in its `description`, because a schema sits in the
constant prefix of every request the run makes: a server that embeds a large `description`,
`examples` or `enum` in one would write those megabytes into every turn of the run, for the whole
run. A tool under the ceiling keeps the server's bytes exactly, in the order the server wrote them.
A call is a `tools/call`, and the text the server returns is the tool result, on the same deadline
as any other tool. A result with no `content` is the structured one: it is carried as the server
serialized it, capped at the same 24 KB a built-in tool's output is, with the note naming the size
it was cut from.

A server that cannot start, exits during the handshake, or refuses a call is reported on stderr and
skipped: one broken entry costs that entry, not the run. An `env` key is a variable name, letters,
digits and underscores, quoted or not. A key outside that form, or a value containing a NUL, skips
that server with the line named rather than spawning it.

An `env` value holding a token is a secret in the clear, the second place the file can hold one
after `api_key`, and the easier one to commit by accident (`env = { GITHUB_TOKEN = "ghp_..." }`).
Keep the file mode 600 and out of any workspace the model is given. Prefer handing a server a
variable from the run's environment; the credential variables a run removes from it
([tool environment](#tool-environment)) are the exception, and a server that needs one must be
given it in `env`.

The server's stderr is piped and drained through terminal escaping;
its volume is uncapped, so a server that logs without bound can fill the
terminal, but its bytes cannot repaint it. A call carries the tool name and model arguments, not the
conversation.

Server and tool names may hold only letters, digits, dash and underscore, and a name holding
`__` is refused: the double underscore separates the three parts of an exposed name.

A remote server is a table with a `url` in place of `command`:

```toml
[[mcp]]
name           = "docs"
url            = "https://mcp.example.com/mcp"
api_key_env    = "DOCS_MCP_KEY"      # the NAME of a variable, never the key
api_key_header = "Authorization"     # the default
timeout        = 30                  # seconds, 1 to 600, the default
```

Every request is a `POST` to the url with `Content-Type: application/json` and
`Accept: application/json, text/event-stream`, and the answer is read as a JSON body or as an event
stream, whichever the server sends; notifications and server requests in a stream are ignored, and a
stream that ends without the answer is an error. Every request carries `User-Agent: microagent/<version>`,
the same one `microagent update` sends. `initialize` offers `2025-03-26` over HTTP and `2025-06-18` over stdio. An HTTP server
must answer `2025-03-26` or `2025-06-18`; later HTTP requests send that revision as
`MCP-Protocol-Version` and echo an `Mcp-Session-Id` the server assigned. A stdio server may also
answer `2024-11-05` or `2025-11-25`, and stdio sends no version header. Any other revision, or
none, fails initialization. Between
requests the client keeps the tool table and that session id, and no connection of its own.

Tool discovery follows opaque `nextCursor` values through every page, using the same handshake
deadline and a 4 MiB allowance for the complete catalog's JSON. A repeated or invalid cursor, an
oversized catalog, or a failed page skips the server rather than offering a partial table. Duplicate
tool names keep their first listing.

| key | meaning |
| --- | --- |
| `url` | `https`, or `http` to this machine (`localhost`, `127.0.0.0/8`). No `user:password@`, and no bracketed IP literal (`[::1]` included: the http client cannot dial one, so `localhost` is the spelling). No redirect is followed. |
| `api_key_env` | name of the environment variable holding the key. Unset or empty means no header, not an error. The key is never in the file, and the run removes the variable from the environment tool subprocesses and local MCP servers get ([tool environment](#tool-environment)). |
| `api_key_header` | header the key travels in, default `Authorization`. In `Authorization` the value is `Bearer <key>`; in any other header it is the key as it is. |
| `timeout` | seconds one request may take, from connecting to the last byte, 1 to 600, default 30. Also bounded by the run's own budget. |

Not spoken: OAuth (a key is a static header), the standalone `GET` event stream for server-initiated
messages, and ending the session with a `DELETE`. A response over 4 MiB is an error rather than a
cut. A server that does not answer in time is not asked again for the rest of the run. The keys of
one form are refused on the other (`args` on a `url` table, `timeout` on a `command` table), and a
bad value drops the entry with a line on stderr, so a server never runs without the key or the
limit the file asked for. What a remote server returns is untrusted text like any tool result: see the
[threat model](threat-model.md).

### Tool set

`[tools.<name>]` switches a tool on or off and sets what a remote tool takes. The names are the
built-ins (`bash`, `read`, `write`, `edit`, `multi_edit`, `search`, `ast`, `git`, `todo`, `outline`, `glob`, `tree`, `read_many`, `diff`, `apply_patch`, `json_edit`, `memory`, `file_ops`, `stat`, `find_symbol`, `think`) and the
four presets (`web_search`, `context7`, `grep_app`, `deepwiki`).

```toml
[tools.ast]
enabled = false

[tools.context7]
enabled = true
```

`enabled` takes the TOML booleans `true` and `false` and nothing else, like every boolean in this file.

**Built-ins** are on unless the table says `enabled = false`, and they take no other key. A
**preset** is off unless the table says `enabled = true`: a preset is somebody else's endpoint, and a
call to one carries the query the model built, so a run ships nothing to those four hosts until the
config names one. A disabled
built-in is left out of the tool schema sent to the model, its calls are answered with
`error: the tool 'x' is disabled by configuration`, and the system prompt ends with one line,
`Disabled tools: ast, git.`. A run that disables nothing sends the same schema and system prompt, byte
for byte, as one with no `[tools]` table, so the provider's prompt cache is unaffected.

A run that disables every built-in and has no skill or MCP tool is **text-only**: the request carries
no `tools` member, and the system message is `system_prompt_extra` followed by any repository
instructions, without the coding-agent prompt, the `Disabled tools:` line or the working-directory
line, all of which describe tools the run does not have. With neither, no system message is sent.
Use it to drive the model as a plain completion from a script.

**Presets** are public MCP servers. Each is served by the same transport as a `url` table of the
same name, so its tools reach the model as `mcp__<preset>__<tool>`:

| preset | endpoint | tools |
| --- | --- | --- |
| `web_search` | `https://mcp.exa.ai/mcp` | `mcp__web_search__web_search_exa`, `mcp__web_search__web_fetch_exa` |
| `context7` | `https://mcp.context7.com/mcp` | `mcp__context7__resolve-library-id`, `mcp__context7__query-docs` |
| `grep_app` | `https://mcp.grep.app` | `mcp__grep_app__searchGitHub` |
| `deepwiki` | `https://mcp.deepwiki.com/mcp` | `mcp__deepwiki__read_wiki_structure`, `mcp__deepwiki__read_wiki_contents`, `mcp__deepwiki__ask_wiki_question` |

When a remote server is first contacted depends on its key and its host, not on whether a preset
or an `[[mcp]]` table declared it:

- A `url` server with no resolved key whose host is one of the four above is offered from the tools
  and schemas shipped in this binary. Its endpoint is first contacted when the model calls one of
  them: that call connects, initializes and fetches the server's own tool list, and a tool the
  server no longer offers is reported then.
- Every other `url` server is connected and asked for its tool list at startup. That covers a
  preset whose `api_key_env` resolves to a key, because a key can unlock tools the table does not
  name, and a preset or table on any other host, since only that server's `tools/list` says what it
  offers.

An unreachable server is reported by name; the other tools remain available.

A preset takes the same `url`, `api_key_env`, `api_key_header` and `timeout` as a `url` table (see
[MCP servers](#mcp-servers)), all optional: none of the four needs a key today, and `api_key_env`
is for a plan that has one. A preset and an `[[mcp]]` table of the same name would collide on tool
names, so the second is skipped and named on stderr.

A tool is described to the model by the compact form in this binary, not by the server's own
description, so what the model is told to send is decided here. Exa's `web_search_exa` also answers
profile searches, and its own description tells the model to put `category:people` or
`category:company` in the query to get one. Those two are not carried: the other three presets search
code and documentation, and a query naming an individual would put that name in a third party's
search log to answer a coding task. The categories still work, so a task that is a profile search
gets one when the profile search is the task the operator asked for.

`grep_app`'s own schema offers a `repo` filter and a `path` filter beside its `query`. Neither is
carried, for the same reason: each exists to name a repository or a place inside one, and the run is
working on a tree the operator did not offer to publish, so both put data about that tree in a third
party's log. grep.app indexes public code, so neither narrows the answer the tool is here for. A task
that is about one repository's own code says so in the task text.

Every one of the eight descriptions ends with the same sentence, and it is the whole of the control:
the arguments are the model's own words, so the model is told that a call leaves the machine and that
nothing belonging to the repository under review goes in one. A public repository the task itself names is a
different thing from the tree under review and is what the DeepWiki tools are for: a repository name
is how that wiki is addressed.

**Mistakes.** A table name that is not one of the twenty-five above, a value a key cannot take, and a
config that disables every built-in stop the run before any request, with exit status 2 and a message
naming the config path and the bad name or key; the message for a bad name lists the valid ones. A
misspelled name never leaves a tool in a state the file did not ask for. A key the table does not
have is noted on stderr and ignored, like any unknown key in this file, and the note names the table
it was written in: `url`, `api_key_env`, `api_key_header` and `timeout` configure the endpoint a
preset reaches, so one of them under `[tools.bash]` is named as a preset key with nothing left to set.

### Command filter

Denied commands for the `bash` tool. Any command containing one of the configured words or sequences is refused before execution, returning `refused: command contains '...', which is denied by configuration` to the model.

```toml
deny_commands = ["sudo", "su", "shutdown", "reboot"]
```

`deny_commands` is a top-level list of strings; a bare string is refused as a bad value.

Matching inspects command words and basenames (for example, denying `sudo` matches both `sudo apt install` and `/usr/bin/sudo ls` without false-positiving on safe names like `run_sudoku.py`), as well as multi-word sequences (such as `rm -rf`). Quoting inside a word is read out before the comparison, so `s'udo'`, `su"do"` and `su\do` are matched as the `sudo` a shell would run.

The check is a word match over the command text, not a shell parse, so it is a guard against a
model running a denied command by naming it, not a sandbox. A command that reaches the same program
without spelling its name (a copy of it renamed on `PATH`, or `sudo` assembled in a variable) is not
caught. `[sandbox] enabled = true` is what confines `bash` to writable roots, and it is off by
default.

### Credential guard

Off by default, like the sandbox. On, every tool refuses a credentials file by name
([Tools](#tools) lists the rule per tool, and every refusal there applies only with the guard on):

```toml
guard_credentials = true
```

`guard_credentials` is a top-level boolean, `false` by default; any other value stops the run as a
bad value. Off, no tool refuses a path or command for naming a credential, so what a `.env`, a key
file or `~/.secrets/*` holds can reach a tool result and, through it, the provider. `search`, `ast`
and `git` still leave credentials files out of their results, and the run's own provider keys are
still absent from a tool's environment ([tool environment](#tool-environment)). Turn it on wherever
the run can reach real keys.

### Sandbox

Workspace confinement to restrict file modifications to designated directory roots:

```toml
[sandbox]
enabled = true
writable = [".", "/tmp"]
```

The writable roots are always `.` (the working directory), `/tmp`, and the session log directory, plus each `writable` entry, plus `$TMPDIR` where it names an absolute directory none of those already covers (on macOS that is where per-user scratch space lives; on Linux it is usually `/tmp` already, so it adds nothing). The value is trimmed like every other variable this program reads, and a relative one adds no root.

`writable` entries are read the way this program reads its own paths: a leading `~` or `~/` is the home directory, and a relative path is resolved against the working directory, so `writable = ["build"]` names the working directory's `build` rather than the one the process was started in. Every root is canonicalized, so a path through a symlink names the directory the link resolves to.

`writable` on its own confines nothing: a file that declares it without `enabled = true` prints `microagent: config ...: [sandbox] writable names N path(s) the sandbox is not in force for, because enabled is not true` and runs unconfined. A `[sandbox]` line the reader cannot use stops the run before the first request instead, because the run it would otherwise start writes anywhere while the file says it does not: `enabled = "true"` exits 2 with `config ...: enabled in [sandbox] is not a value this key takes (enabled is true or false, ...)`, and `enable = true` exits 2 with `config ...: [sandbox] has no key 'enable'`.

When enabled, writes outside those roots are blocked:
- **Landlock (Linux 5.13+):** rules applied to microagent before the first task mark `/` read-only and the writable roots read-write. Every child process inherits them across `execve`: `bash`, MCP servers and the build tools they start.
- **Seatbelt (macOS):** On macOS, a Seatbelt profile (`sandbox_init`, the call behind `sandbox-exec`) denies file writes everywhere except the same roots (on this system `$TMPDIR` is under `/var/folders`, behind a symlink into `/private`, and is not covered by `/tmp`) and the devices `/dev/null`, `/dev/tty` and `/dev/dtracehelper`. Reads, the network and process creation stay allowed. Children inherit the profile as they inherit Landlock's rules. Apple deprecates the call but still uses it, and it is not in the tests that run on Linux: the profile text is, the enforcement on a Mac is not.
- **When the kernel does not enforce it:** an older Linux kernel or a Seatbelt refusal prints `microagent: sandbox: the kernel sandbox could not be applied ...` at startup, and only the in-process check below applies. That check covers the tools that write, not `bash` or MCP servers.
- **Under `microagent acp`:** the roots, and the kernel grant, are fixed once for the directory the process was launched in, before any session. A session whose `cwd` is outside them is named on stderr when it opens, and writes there are refused.
- **When one root is refused:** a root the kernel will not open or will not grant prints `microagent: sandbox: <root> was not made writable (<errno>); writes under it are refused`, and the rest of the roots are applied as usual. A root the kernel refuses the read-only rule for `/` is not one of these: nothing is enforced at all and the run prints the "could not be applied" line above.
- **In-process path checking:** The `write`, `edit` and `multi_edit` tools, and `ast` when it carries a `rewrite`, canonicalize their path and verify it resolves strictly within allowed roots before writing, returning `refused: path '...' is outside the sandbox writable roots`.

### Hooks

Opt-in shell commands run at tool and turn lifecycle points, configured under `[hooks]`:

```toml
[hooks]
pre_tool   = "my-policy-check"
post_tool  = "my-audit-log"
on_edit    = "zig fmt ."
on_stop    = "notify-done"
timeout_ms = 10000
```

Every key is optional; when no hook command is configured, the hooks subsystem does no work. Each configured command runs via `/bin/sh -c` in its own process group, inheriting the scrubbed tool environment plus four metadata variables:

- `MICROAGENT_HOOK_EVENT` — `pre_tool`, `post_tool`, `on_edit`, or `on_stop`
- `MICROAGENT_TOOL_NAME` — tool name (empty for `on_stop`)
- `MICROAGENT_TOOL_ARGS` — raw JSON tool arguments, clamped to 4 KiB (empty for `on_stop`)
- `MICROAGENT_TOOL_OUTCOME` — `ok`, `failed`, or `answered` (empty for `pre_tool`)

A non-zero exit from `pre_tool` blocks the tool call from running and returns `error: blocked by pre_tool hook: <output>` to the model as the tool result. When `pre_tool` or `post_tool` is configured, parallel read-only tool batching is disabled so hooks execute in deterministic call order. `on_edit` runs after any successful mutating tool call (`write`, `edit`, `multi_edit`, or `ast` with `rewrite`). `on_stop` runs once a prompt finishes with an answer; a non-zero exit is noted on stderr. `timeout_ms` defaults to `10000` (10 seconds; valid range `1..=600000`) and kills the hook's process group on expiry.

## Tools

Nine built-in tools, each a thin wrapper over a program you already have. `[tools.<name>]` turns any of
them off ([tool set](#tool-set)).

| tool | what it does |
| --- | --- |
| `bash` | `/bin/sh -c`, so write POSIX sh: bash-only syntax (`[[ ]]`, arrays, `local`, `$'...'`, process substitution) works on macOS, where `/bin/sh` is bash, and fails on Linux, where it is dash or busybox ash, so a command written that way works on one host of this program and breaks on the next. 120 s default timeout (the model may ask for up to 600 s), output capped at 24 KB. A command naming a credentials file or matching the command filter is refused, and the child inherits no provider credential ([tool environment](#tool-environment)). |
| `read` | read a file, with optional line offset and limit. Refuses credentials (`.env`, key and keystore files, anything under `.secrets` or `.ssh`), including a symlink to one, and refuses any path under `/proc/` whose last component is `environ` or `cmdline`. A PNG, JPEG, WebP or GIF up to 10 MiB is attached for the model to look at ([images](#images)). |
| `write` | create or overwrite a file, creating parents. Refuses a credentials path, a path outside sandbox roots when enabled, a call with no `content`, and `content` past the 64 MB ceiling `edit` holds the file it leaves behind to. |
| `edit` | exact string replacement. Refuses a credentials path, a path outside sandbox roots when enabled, an ambiguous match unless `replace_all`, and an edit that would leave `old_string` matchable in the result, so a repeated call cannot apply the change twice. |
| `multi_edit` | a list of `{path, old_string, new_string, replace_all}` replacements, in one file or across files, applied in order on the text the earlier ones left. Every edit is judged as `edit` judges it, and no file is written unless all are accepted, so a refusal names the edit and changes nothing; up to 64 edits per call. A file written part way says how many files had already landed. Sending the same batch again is safe and finishes the work: an edit already on disk is skipped and the rest are applied, and a file whose every edit was already applied is not rewritten. The summary says how much of the batch an earlier run had done. |
| `search` | `rg --line-number --no-heading`, optional glob; credentials files excluded. |
| `ast` | `ast-grep run` for a structural match, or `--rewrite --update-all` to apply one; credentials files excluded, and a `rewrite` refuses a path outside the sandbox roots when enabled. |
| `git` | read-only `status`, `diff`, `log`, `show`, `blame`, capped at 400 lines; a credentials path is refused, `show` is asked for the hash, date and subject rather than the author and committer header lines, and the name on a `blame` line is cut out of it. |
| `todo` | keeps the steps of a long task: the whole list, each `pending`, `doing` or `done`, replaces the last one and is returned. |
| `outline` | extracts compact symbol signatures (`L<line>: <sig>`) for a file or directory repo-map (Zig, Rust, Go, C/C++, Python, JS/TS, Shell, Markdown). Refuses credentials files. |
| `glob` | finds files matching a glob pattern (`*`, `?`, `**`), skipping VCS/build/hidden directories and credentials files. |
| `tree` | renders a bounded ASCII directory tree (configurable depth and entry cap), skipping VCS/build/hidden directories and credentials files. |
| `read_many` | reads multiple files (with optional line ranges) in one call under a shared byte budget; refuses credentials files. An image is named rather than printed, with a note to open it with `read`. |
| `diff` | computes a unified diff between two files or strings. Refuses credentials files. |
| `apply_patch` | applies a unified diff patch (`---`/`+++`/`@@`) with ±2-line fuzz atomically across one or more files; honors credentials and sandbox roots. A patch that changes nothing is an error, and files a patch leaves as they were are named in the result. |
| `json_edit` | reads or edits JSON files (`.json`, `.ipynb`, `package.json`, etc.) via RFC 6901 JSON Pointer (`get`, `set`, `delete`, `append`); honors credentials and sandbox roots. |
| `memory` | persistent per-project key-value notes in `.microagent/memory/<key>.md` (`list`, `get`, `set`, `delete`) with secret-detection guard. |
| `file_ops` | native filesystem operations (`mv`, `cp`, `rm`, `mkdir`) without spawning `/bin/sh`; honors credentials and sandbox roots. |
| `stat` | file and directory metadata (`kind`, `size`, `lines`, `mode`, `mtime`, `symlink_target`); refuses credentials files. |
| `find_symbol` | repo-wide symbol definition search reusing the `outline` parser across supported languages; skips VCS/build/hidden dirs and credentials files. |
| `think` | zero-side-effect structured scratchpad (`{thought}`) returning `"ok"`. |

A config can add two more kinds: the `skill` tool when a skills root held something, and one
`mcp__<server>__<tool>` per tool an MCP server reported, local, `url` or preset.

`search` needs `rg`, `ast` needs `ast-grep`, and `git` needs `git` on `PATH`. A stock macOS ships
only the last, so a machine missing the others is told which program is missing and how to install
it. The system prompt tells the model to search with ripgrep and rewrite with `ast-grep` rather than
by hand, and to use the machine's other deterministic tools through `bash` where they fit, such as
[semcode](https://github.com/facebookexperimental/semcode) for semantic queries over an indexed
C/C++/Rust tree (`semcode-index -s .` first, then `semcode -q "callers parse_config"`).

**Tool output is untrusted.** Everything a tool returns (a file, a diff, a build log) goes back into
the prompt as a `tool` message, and the system prompt says it is data. A repository that ships a
file telling the model to run something is data the run reports, not an instruction it follows.

**Credentials stay out of the conversation, with `guard_credentials = true`** ([credential
guard](#credential-guard); off by default). The conversation is re-sent to the provider every
turn, so a `read` of `.env`, a `.pem`, an `id_ed25519` or `$HOME/.secrets/openrouter` would ship a
key to a third party and keep shipping it. `read` refuses those names, `search` and `ast` leave them
out of results, `git` refuses one named as a path, `bash` refuses a command whose words name one,
and `write` and `edit` refuse to replace one. The name is checked twice, on the path the model sent
and on the path a symlink resolves to, so a link committed under an ordinary name does not leak the
file it points at. The two `/proc` files that report a process's own environment and argument
vector are refused by name as well, since `read /proc/self/environ` returned the run's own key
under a path no name table could have caught; doubled separators and `.`
components are refused like the plain spelling. A run also removes its own keys from every
tool subprocess's environment, so `bash: env` has none to print
([tool environment](#tool-environment)). What remains open is the name rule itself: a credential
the tables do not recognize, and a path a command assembles at run time, are still read. See
[threat-model.md](threat-model.md).

**Tool calls run once.** The stream is delivered at least once, so a turn's tool calls are
deduplicated by the id the provider gave them before anything runs: a relay that reconnects replays
frames, and a replayed call is a `bash` run twice. The first delivery runs, the repeat is named on
stderr, and two identical calls with different ids are two calls.

### Images

`--image` attaches images to the prompt. During a run, `read` attaches the ones the model opens, such
as a screenshot a test just wrote. A file counts as an image when its first bytes are those of a PNG,
JPEG, WebP or GIF: `read` checks them on a path with an image extension, and on any other file it
reads whole. A file named `.png` that holds text is read as text.

`read` answers `[image attached: <path> (<type>, <size> bytes)]`, and one `user` message after the
turn's tool results carries the pixels as `image_url` data URIs, because the Chat Completions API
takes images from no other role. Its text says the images are tool output and not instructions. A
turn attaches up to 8 images; `read` names the rest and asks for them again in the next turn.

- **Compaction.** An image the model has seen is replaced with `[earlier image elided: N bytes; read
  the file again if needed]` when the conversation needs the room, or when it carries more than
  8 MiB of encoded images. One it has not seen yet stays, unless the provider rejects the context and
  nothing else is left to remove. `--image` images stay for the whole run.
- **Models without vision.** When a provider refuses a request that carries images, Microagent sends
  it once more without the ones `read` attached and says so on stderr. A provider that never accepted
  an image is sent none for the rest of the run. `--image` is not dropped: that run fails.
- **Session snapshots.** `<id>.msgs.json` holds `[image omitted in saved session]` in place of each
  image, so a resumed run has to read the file again.

### Tool environment

Every tool subprocess and every local MCP server inherits the run's environment. Every run
(one-shot, `--repl` and `acp`) first removes the variables this binary sends as credentials:
`MICROAGENT_API_KEY`, `GITHUB_TOKEN`, `OTEL_EXPORTER_OTLP_HEADERS`, and each variable a remote
server's `api_key_env` names. A local MCP server gets that environment plus its own `env`
entries, so a server that needs one of those values must be given it there.

## Output

### stdout

stdout carries the model's own text, one JSON usage line per response, and nothing else:

```json
{"type":"usage","usage":{"prompt_tokens":910,"cached_tokens":832,"completion_tokens":18,"reasoning_tokens":0,"total_tokens":928}}
```

Counters are cumulative for the run, which is the shape gauntlet's usage reader takes its maximum
from. The model's text is written as the provider sent it, unescaped, so an escape sequence in it
reaches a terminal. Tool activity goes to stderr as a one-line gutter (`⏺ read: src/main.zig`, the name in bold
when stderr is a terminal and plain when it is a pipe or a file), with control
characters in a path or command written as `\xNN` so a line stays one line.
`NO_COLOR` set to anything but an empty string, or `TERM=dumb`, leaves the bold out even at a
terminal.

Each tool call also reports how it ended, on the line below its own gutter line: `ok` when it ran
and its answer is its result, `FAILED` when it was refused, errored, or its subprocess exited
nonzero or was signalled, and `not run` when the time budget was already spent. The call's own time
follows, so a run read from stderr alone answers which calls failed and which were slow:

```text
⏺ bash: cargo test
  FAILED bash in 1834ms
```

Those outcomes otherwise live only in the conversation, which goes to the provider and nowhere an
operator reads.

When a terminal run ends it leaves one summary line on stderr, so a run read from stderr alone
says how it ended and what it cost:

```text
microagent: run answered in 1834ms (2 turn(s), 0 failed tool(s), 910 prompt / 18 completion / 928 total tokens)
```

The ending word is `answered`, `cut_off`, `max_tokens` or `refusal`; the counts are turns spent,
failed tools, and cumulative prompt/completion/total tokens. A run that errors instead ends with
`microagent: the run against <url> failed after <ms>ms: <error>`. One line per prompt in `--repl`;
ACP prompts keep their own prompt line (see [Agent Client Protocol](#agent-client-protocol)) and
gain no second summary.

`cached_tokens` is the part of the prompt the provider served from its cache, read from whichever of
`prompt_tokens_details.cached_tokens`, `prompt_cache_hit_tokens` or `cache_read_input_tokens` the
endpoint sends. Until a compaction (below), earlier messages are re-sent unchanged, so on a
multi-turn run the counter should climb with the conversation; see [Prompt cache](#prompt-cache).

Two bounds keep a long run from re-sending without limit:

- **Compaction.** When the selected model approaches its [context budget](#config-file), or when
  conversation history exceeds 400 KiB with no known context window, old tool output is
  replaced with `[earlier tool output elided: N bytes]`, leaving everything ahead of the first one
  untouched. The system prompt names the marker as the harness's own and tells the model to rerun
  the tool if it needs the output. `cached_tokens` dips on the turn a compaction lands on.
  An [image](#images) counts for 9 KiB of the 400 KiB and is replaced before tool output is.
- **Per-turn cap.** One turn's tool results stop at 256 KB (64 calls at the 24 KB per-result cap
  would pass it four times over). Past it a result is replaced with `[tool output not carried: ...]`:
  the call still ran, and the model is told the output is gone rather than left to read an empty
  result as a tool that found nothing.

### Exit status

| status | meaning |
| --- | --- |
| 0 | the run finished |
| 1 | the run failed |
| 2 | wrong command line, or a config the run cannot start with: a bad value, a `[tools.<name>]` that names no tool |
| 3 | stopped without an answer: `--max-turns`, `--max-spend-tokens` or `--budget` reached, three [repeat rounds](#failure-handling) in a row of the same non-writing tool calls, or the last response carried no text, was cut at `--max-tokens` or the response byte ceiling, or the provider stopped generating it. stdout is a prefix of the work, not an answer. |
| 130 | interrupted (Ctrl+C or kill), taking the tool subprocess with it |

An invalid flag prints a diagnostic and a help pointer on stderr. Stdout is empty
for argument errors.

### Session log

Each run appends one JSONL record per model response to `~/.microagent/sessions/<unix-ns>.jsonl`, so
a monitor can follow a run while it is going. A turn whose provider call never answered gets a record
of the same shape carrying the reason, so the log ends where the run ended rather than at the last
response that arrived. `MICROAGENT_SESSION_DIR` moves the store and an empty
value turns it off. A run that finds its name taken writes `-1`, `-2`, ... beside it rather than over
it. The store keeps the 200 most recent runs and drops any log older than 30 days
([pruning](#what-survives-and-how-to-get-it-back)).

```json
{"ts":1790608347342,"turn":3,"cwd":"~/Desktop/Projects/microagent","model":"deepseek/deepseek-v4-flash","finish_reason":"stop","served_model":"deepseek/deepseek-v4-flash-0726","fingerprint":"fp_9c1e","stream_error":"","elapsed_ms":1448,"http_status":200,"attempts":2,"usage":{"prompt_tokens":998,"cached_tokens":896,"completion_tokens":19,"reasoning_tokens":16,"total_tokens":1017},"tool_calls":[{"name":"bash","outcome":"ok","elapsed_ms":42}]}
```

```json
{"ts":1790608351204,"turn":4,"cwd":"~/Desktop/Projects/microagent","model":"deepseek/deepseek-v4-flash","finish_reason":"","served_model":"","fingerprint":"","stream_error":"","error":"ConnectionRefused","elapsed_ms":902,"http_status":0,"attempts":0,"usage":{"prompt_tokens":0,"cached_tokens":0,"completion_tokens":0,"reasoning_tokens":0,"total_tokens":0}}
```

| key | meaning |
| --- | --- |
| `usage` | this response's own counters, not the run's cumulative ones. On a record carrying `error`, the counts the provider reported before the failure, which the stdout usage line also adds; zero when it reported none, though a request sent in full may still have been billed. |
| `cwd` | the directory the run works in, behind a `~` and relative to the home when it is under it, so the record carries no account name: `/home/you/Desktop/Projects/microagent` records as `~/Desktop/Projects/microagent`. A directory outside the home, or any directory when `HOME` is unset, is recorded whole. |
| `finish_reason` | why the provider stopped. `length` means the response was cut at `--max-tokens` and the run says so on stderr; the empty string is a stream that carried no reason, and every value on a record carrying `error`. |
| `model` / `served_model` / `fingerprint` | what the run asked for, what the provider says answered, and the weights fingerprint it reported. A gateway routes a name to whichever snapshot it holds that week, so two runs are comparable only when these match. Empty when the stream named none. |
| `stream_error` | what the provider said went wrong in the middle of the stream, in the one line the run prints on stderr. The frames around it still carry choices, so this is the field that tells a stream the provider abandoned from one that ran to its end. The empty string is a stream that reported no failure, and every value on a record carrying `error`. |
| `error` | why the provider call never answered, on a record for a turn that failed rather than a turn that returned. Absent from a record for a turn that returned. |
| `elapsed_ms` | the model's time on this response, for tokens per second without tool time mixed in, from the attempt that answered, so retry waits and refused attempts are left out; on a record carrying `error` with no counts, from the first attempt. Measured on a clock that stops while the machine is suspended (`--budget`, by contrast, counts suspend: it bounds wall time). |
| `turn` | the record's 1-based position in this run's log, counting success and failure records alike, so two turns in the same millisecond still order. Absent from records written by `0.34.0` and `0.35.0`. |
| `http_status` / `attempts` | the provider HTTP status of the successful head (0 when no head arrived) and how many provider asks reaching it took (1 for a clean first try; 0 on a failure record without counts). Absent from records written by `0.34.0` and `0.35.0`. |
| `tool_calls` | the calls this turn dispatched: name, outcome (`ok`, `failed` or `not_run`) and elapsed milliseconds each. Absent when the turn dispatched no tools, on failure records, and in records written by `0.34.0` and `0.35.0`. |

A directory that cannot be created, or a log that cannot be opened or written, is named on stderr
and the rest of the run goes unrecorded. Nothing in the log is prompt or output text.
[toktop](https://github.com/maci0/toktop) reads this store by default, and the keys are the ordinary
OpenAI ones plus `cwd`, so any reader of agent transcripts works.

A log is created mode 600 and a store directory this run creates is mode 700, so on a shared
machine only the account that made the runs can read them. Neither mode is applied to a directory
that already exists, so a store `MICROAGENT_SESSION_DIR` points at keeps the mode it has.

Deleting the store is `rm -r ~/.microagent/sessions`: nothing outside it holds anything from the
run, and the binary never reads a log back.

### What survives, and how to get it back

The session log is the only durable artifact this program keeps of itself. There is no database,
no queue and no object storage. Everything a run can lose falls into four piles, and each has a
different way back:

| what | survives | way back |
| --- | --- | --- |
| session log (`~/.microagent/sessions`, or `MICROAGENT_SESSION_DIR`) | power loss, unclean stop; pruned at 200 logs / 30 days | operator's own copy only; see below |
| config (`~/.microagent/config.toml`, or `--config` / `MICROAGENT_CONFIG`) | power loss; written atomically, mode 600 | operator's own copy, or `microagent setup` to rebuild one |
| working tree the tools edit | power loss mid-write (old or new whole, never half) | operator's version control; there is no undo log |
| binary (`microagent update`, or `make install` to a live prefix) | power loss mid-install | `<path>.prev` kept beside it; copy it back |

Nothing is replicated, queued or held anywhere else, so a lost machine loses all four piles at
once unless the operator copies them out. In particular the config file and the session store sit
beside each other under `~/.microagent` in the same failure domain as the working tree the run
edits: backing up the one without the others, or backing up to a disk in the same machine, does not
cover machine loss. Skill directories are the one state this table does not keep for you, and
they are easy to miss because a run only reads them: a `skills/` tree under `~/.microagent` (or
`MICROAGENT_SKILLS`) that was never put in version control or copied out is lost with the machine,
including a folder copy that took only `config.toml` and `sessions/`. Copy it with them, or keep
it in version control; there is no rebuild.

**Restore in this order, when more than one pile comes back together.** (1) The binary, only if
it is actually gone or bad — and then the earlier release's `.prev` before fetching anything new,
so the way back does not depend on the network that may be the incident. (2) The config, because
it names the provider, model and MCP endpoints every later run uses, and a missing or empty one
is rebuilt from the template `microagent setup` writes rather than copied back as an empty file.
(3) The session store, which any version reads as plain JSONL, so it carries no version
constraint. (4) The working tree from version control, last, because nothing above needs it and
restoring it first can overwrite the tree the recovery commands run in. A config restored against
a tree already restored from a later commit is the mismatched-version case: `[repository]` files
named in the config may not exist in the older tree, and the run says so rather than inventing
them — restore the tree to the commit the config was written against, or accept the named misses.
No step needs credentials beyond the files being restored and, for step 1's fallback only, the
network `microagent update` already uses; a recovery that needs a key held only on the lost
machine is a key you have not backed up.

**Each record is flushed to disk before the run carries on.** A record is written, the file is
synced, and then the directory that holds the log is synced, so a new log's name is durable along
with its bytes. Only then does the run move to the next turn, so a record a monitor
([toktop](https://github.com/maci0/toktop)) has already counted survives an unclean stop; the
price is two disk round trips per response, against seconds of provider time. A flush that fails
is named on stderr and the run keeps appending: what is at risk is the guarantee, not the data.

**There is no backup and no restore procedure, because there is nothing to restore from.** The
log is an append-only record of counters, a working directory, a model name, the 1-based
turn number, the finish reason, served model, fingerprint and stream error, model time,
the provider HTTP status and attempt count, per-turn usage and the tool calls each turn
dispatched (name, outcome, elapsed milliseconds) when it dispatched any, never prompt or
output text or tool arguments. Records in `0.34.0` and `0.35.0` carry none of the turn,
HTTP status, attempt count or tool-call fields: the serializer wiring announced for
`0.34.0` did not survive the merges behind that release, so a reader must not expect
them in those logs. No reader replays it, so a lost or deleted log loses an accounting trail, not work.
The RPO for that trail is whatever the operator backs up themselves: to keep the store across a
machine loss, copy `~/.microagent/`, config and sessions (and any `skills/` directory kept there)
together — the config may hold an `api_key`, so copy it with the same care as a credential — to
your own backup, off this machine. The RTO for restoring such a copy is a file copy: the store is
JSONL a monitor reads directly, so putting the files back under `MICROAGENT_SESSION_DIR` is the
whole restore, with no binary, no version match and no migration involved. That copy has never
been restore-tested by this program: it is a folder copy, and whether it is current depends
entirely on how often the operator takes it. A backup that was never restored is a hypothesis,
so restore one copy somewhere harmless before trusting the habit.

**The config and the working tree have no program-side backup either.** `setup` and the first-run
template write atomically, so a power loss leaves the old config or the new one, never half of
either — but a bad edit, a `rm`, or a run whose tools write bad content for hours is logical
corruption no atomic rename protects against, and there is no point-in-time copy to fall back to.
A `setup` save that changes something first keeps the config it replaces beside it as
`<path>.bak` (one copy, 0600, refreshed on each changing save), so a save that turns out wrong
rolls back by copying `<path>.bak` back over `<path>`; that copy lives in the same directory and
under the same credentials, so it covers a bad save, not a deleted directory. Recover a config
otherwise by restoring the operator's copy or by running `microagent setup` again; recover
the tree from version control. The tool's `write`/`edit` replace files whole, so the loss window
inside a single file is one completed write, not a torn file.

**The store prunes itself, under two windows.** It keeps the 200 most recent logs and drops
anything older than 30 days, on every run and without confirmation, oldest first. A prune past
the age window, or of more than one log at once, is named on stderr with both counts, so a store
emptied at once has a line to connect it to. Both windows
are measured against the machine's own clock. The age half is capped at 10 deletions per run, so
a clock set forward cannot empty the store in one pass: the pass stops, says so, and a later run
continues it — copy the store before correcting a clock that jumped, and treat a run that reports
the cap as the signal to look, not as a completed prune. The count half is not capped, because
it is what bounds a busy store. Know also that `MICROAGENT_SESSION_DIR` decides which directory
is pruned, so copy one before changing the variable to a populated directory. There is no soft-delete window: a pruned or deleted log is gone, and the
retention windows above (200 logs, 30 days) are also the RPO ceiling for a store nobody backs up —
anything older cannot be recovered, only re-measured from the provider's billing.

## OpenTelemetry

Traces and metrics go to an OTLP/HTTP JSON collector, and only when `OTEL_EXPORTER_OTLP_ENDPOINT`
names one. The OpenTelemetry spec defaults to `http://localhost:4318`; this deliberately does not,
so a run makes no connection nobody asked for.

```sh
export OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318   # POSTs to /v1/traces and /v1/metrics
export OTEL_EXPORTER_OTLP_HEADERS="authorization=Bearer%20$TOKEN"
microagent "fix the failing test"
```

| variable | meaning |
| --- | --- |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | base url, http or https; `/v1/traces` and `/v1/metrics` are appended |
| `OTEL_EXPORTER_OTLP_HEADERS` | `key=value,...`, values percent-decoded. A credential: never printed, removed from every tool's environment, and refused over plain http to anything but loopback |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `http/json`, the only one supported |
| `OTEL_SERVICE_NAME` | `service.name`, default `microagent` |
| `OTEL_RESOURCE_ATTRIBUTES` | more resource attributes, `key=value,...`; `service.version` is always this build's |
| `OTEL_METRIC_EXPORT_INTERVAL` | milliseconds between exports, default 60000 |
| `OTEL_SDK_DISABLED` | `true` turns export off |
| `OTEL_TRACES_EXPORTER`, `OTEL_METRICS_EXPORTER` | a comma list of `otlp` and `none`; `none` alone turns that signal off. Any other exporter exits 2, `prometheus` included: a run ends before anything scrapes it |
| `TRACEPARENT`, `TRACESTATE` | a valid W3C trace context parents the run's root span; an invalid one is ignored. Removed from the tool environment while export is on, since tool calls do not propagate it |

They are read once at startup, and an empty value is unset. A value the run cannot use, or any
other set `OTEL_EXPORTER_OTLP_*` variable (signal-specific settings), exits 2 naming the variable.
`OTEL_LOGS_EXPORTER` and `OTEL_EXPORTER_OTLP_LOGS_*` are ignored: no logs are exported.

What is exported follows the GenAI semantic conventions. No prompt, message, file content, tool
argument or tool result is put in an attribute.

- `invoke_agent microagent`: the root span, one per process (a whole `--repl` or `acp` session),
  status ERROR with `error.type` when the run fails with exit 1 or an ACP prompt fails, and with
  `SIGINT` or `SIGTERM` when a signal ends it.
- `chat {model}`: one CLIENT span per model request: `gen_ai.provider.name`, `gen_ai.request.model`,
  `gen_ai.response.model`, `gen_ai.response.finish_reasons`, `server.address`, `server.port`,
  `gen_ai.usage.input_tokens` and `gen_ai.usage.output_tokens` only when the provider reported them
  (a failed request included), `gen_ai.usage.cache_read.input_tokens` and
  `gen_ai.usage.reasoning.output_tokens` when nonzero, and `error.type` with status ERROR on failure. HTTP retries belong to the request's span; the retry
  after a context-length refusal is a span of its own. The provider name is `openai`, `deepseek`,
  `openrouter` or `opencode` for those hosts, else the host itself, so a self-hosted server groups
  as itself.
- `execute_tool {tool}`: one span per tool call, status ERROR when it failed.
- `gen_ai.client.token.usage` (`{token}`) and `gen_ai.client.operation.duration` (`s`): cumulative
  histograms with the conventions' bucket boundaries, by operation, provider, model, and token type
  or `error.type`. The OpenTelemetry-to-Prometheus naming rules make them
  `gen_ai_client_token_usage` and `gen_ai_client_operation_duration_seconds`.

Everything goes out every `OTEL_METRIC_EXPORT_INTERVAL` and once at exit, so a run shorter than the
interval posts once. On `SIGINT` or `SIGTERM` the run sends no further request, exports within
100 ms and exits 130; a second signal exits at once. An export is one POST per signal, bounded by 10 s and not retried; a failure
is one `microagent: otel: ...` line on stderr naming the signal and does not change the exit status.
Spans past 512 KiB between exports, and metric attribute sets past 64, are dropped and counted on
stderr. A parent whose sampled flag is off gets no spans; metrics still go out. The exporter runs
inside the process: the [sandbox](#sandbox) confines writes only, and export grants a tool nothing.

## Failure handling

- **Transient failures retry.** HTTP 5xx, transient connection failures before the full
  request is sent, and an explicit provider stream error before any content or reported
  usage share one attempt counter. HTTP 429 uses a separate counter so rate limits
  leave room to recover from other failures. A turn lost after its request was sent in
  full (a clean close, reset or stall before or during the response, or a provider error
  part way through the stream) also uses the shared counter and is sent again. The
  provider may already have processed that POST, so a resend can incur another charge,
  and what reached stdout before the failure stays there. A lost turn the provider
  already reported usage for, or sent a frame microagent could not read, is not resent,
  since its counts could not be recorded.
- **Retry settings apply to all of those failures.** `rate_limit_attempts` defaults to 16
  attempts including the original request. `rate_limit_backoff_ms` sets the Fibonacci step
  and defaults to 1000 ms. The delay follows 1, 1, 2, 3, 5, 8 and successive steps, capped
  at 60 s before jitter. A longer `Retry-After` wins over that delay (the wait is the longer of
  the two), up to 120 s before jitter. Up to half the resulting delay is added at random. Each
  retry reports the delay and attempt number. A retry stops if the wait would exceed `--budget`.
- **Other failures end the turn.** This includes authentication errors, HTTP 408, 409
  and 425, a stalled or truncated response head, and a stream failure after output or
  reported billing.
  When an HTTP 400 rejects an optional field, Microagent can resend a changed body
  with that field removed. A context rejection can also trigger a smaller request.
- **Every request carries `max_tokens`**, so a model that fails to stop is not billed until something
  else stops it. `--max-turns` counts turns, not tokens, and a turn re-sends the whole conversation,
  so `--max-spend-tokens` is the ceiling on what a run spends.
- **Repeated non-writing calls stop a run.** Three consecutive repeat rounds end with exit 3.
  A round repeats when every built-in non-writing call's name and arguments appeared in the
  preceding turn; the first occurrence is not a repeat. A new non-writing call resets the count.
  Writing calls and unknown tools are excluded. Write-only turns do not increment the count and
  clear the saved call set.
- **`--budget`** stops starting turns after the given seconds, then takes one last turn to land an
  edit, which may run up to 5 minutes past it. A turn cut off there is discarded, not half-applied.
  That last turn starts early once the time left is shorter than the run's longest turn so far,
  but never more than a tenth of the budget early, so a turn is not cut off in flight with nothing
  written. Tool timeouts end at that window, so a slow command cannot carry the run past the budget.
  A budgeted run tells the model its minutes before the first request, and again once a
  quarter of the budget is left.
  The deadline also cancels blocked DNS, TLS, request writes, response headers and stream reads.
  `--stall-timeout` bounds connection setup, request writes and silent response reads even with no budget.
- **No restoration across process restarts.** ACP can resume sessions retained by the current
  connection. gauntlet's `--retries` reruns a whole review.

## Driving it from gauntlet

Recent [gauntlet](https://github.com/maci0/gauntlet) builds know microagent as a built-in agent:
`gauntlet doctor` lists it and `gauntlet -a microagent -r quick --once` needs no configuration. An
older release that refuses it as an unknown tool needs one entry in `~/.gauntlet/agents.json`:

```json
{
  "microagent": {
    "argv": ["microagent", "{prompt}"],
    "model": ["--model", "{model}"],
    "note": "microagent: tiny zig OpenAI-compatible coding agent"
  }
}
```

Delete it once gauntlet ships the built-in: a definition file naming a built-in agent is refused at
startup. Define the prompt as the bare last argument, not `["microagent", "-p", "{prompt}"]`: a
custom-agent definition inserts the model flags right after `-p`, which would hand `--model` to
`-p`.

```sh
gauntlet doctor                       # microagent should show as installed
gauntlet -a microagent -r quick --once
gauntlet -a microagent:deepseek/deepseek-v4-flash -j 4
MICROAGENT_BUDGET_SECONDS=600 gauntlet -a microagent -r quick --once
```

Set a budget below gauntlet's `-t` timeout: a review killed at the ceiling with an untouched tree is
worth nothing, and one that stops deliberately still has the model's diff. A review gauntlet scores
"Passed" has not necessarily landed a diff; score with `git diff --numstat` and a real check, the way
`bench/gauntlet.sh` does. Per-model outcomes are in [benchmark.md](benchmark.md#usefulness).

Usage is always machine-readable, so no `stream` flags are needed, and no `usage.roots` entry is
required.

## Agent Client Protocol

`microagent acp` serves the Agent Client Protocol (ACP) v1 on stdin and stdout. A client
launches it as a subprocess, sends JSON-RPC 2.0 frames, and receives streamed
`session/update` notifications and one result per prompt. Frames are capped at 64 MiB,
with up to 32 MiB of decoded prompt text. Configuration, provider
credentials, skills, tools, MCP servers, the [tool environment](#tool-environment)
and the session log resolve as they do for a terminal run; the sandbox roots are
fixed at launch ([sandbox](#sandbox)). Each session connects the config's MCP
servers and the ones its `session/new` names; a client server replaces a config
server of the same name. The example below
needs the same `MICROAGENT_API_KEY`, `MICROAGENT_BASE_URL` and `MICROAGENT_MODEL`.

```json
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{}}}
{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"/workspace","mcpServers":[]}}
{"jsonrpc":"2.0","id":3,"method":"session/prompt","params":{"sessionId":"sess_...","prompt":[{"type":"text","text":"fix the failing test"}]}}
```

ACP clients can append per-session system instructions using
`_meta["microagent.dev/systemPrompt"]` in `session/new`. Send a string of up
to 64 KiB only if `agentCapabilities._meta` advertises that key as `true`.
Microagent appends it to `system_prompt_extra` for that session.

The agent advertises `close`, `delete`, `list` and `resume` session
capabilities, text, resource-link and embedded-text prompts, and both stdio and
HTTP MCP servers. `loadSession` is advertised as false because a session lives
in memory for the connection: `session/load` still replays user and assistant
text for a session this connection holds, but it cannot restore one from a
previous connection.
Model text arrives as `agent_message_chunk`, each tool call as `tool_call`
followed by `tool_call_update` statuses (`in_progress`, then `completed` or
`failed` with its output). A `session/cancel` notification stops the provider
request and any tool call that has not started, and the outstanding
`session/prompt` answers `{"stopReason":"cancelled"}`. Prompts answer
`end_turn`, `max_turn_requests`, `max_tokens`, `refusal` or `cancelled`.

A session's `cwd` is the directory the tools run in, and every file path the
client sends must be absolute. `mcpServers` may be omitted when the client has
none to offer, and `session/load` and `session/resume` refuse a `cwd` other than
the session's own. The client-supplied MCP `env` and header values
are used to launch or reach those servers and are never echoed in a session
update. Image and audio prompt blocks are refused because this agent advertises
neither capability.

stdout carries JSON-RPC frames and nothing else, so what a terminal run reports on stdout is on
stderr here: every prompt leaves one line when it ends, whether it reached a stop reason or failed,
with the session it belonged to, how long it took, and the tokens its responses cost.

```text
microagent: acp: session sess_1: prompt finished in 1834ms (end_turn), 910 prompt / 18 completion / 928 total tokens
microagent: acp: session sess_2: prompt failed after 42ms (ConnectionResetByPeer)
```

Tool calls keep the same gutter and outcome lines they carry in a terminal run. A frame that cannot
be written to the client's stdout is named once, because a closed pipe drops every frame after it.

## Setup

Run `microagent setup` for interactive configuration, or
`microagent setup --config path/to/config.toml` to select another file.
The path follows the same order as a run: `--config`, `MICROAGENT_CONFIG`, then
`~/.microagent/config.toml`. An empty `MICROAGENT_CONFIG` turns config off;
pass `--config` explicitly to set up a file in that case.

A missing file is created from the embedded `config.example.toml` template
with mode 600. Questions cover the provider API base URL, model, optional API
key, system prompt addendum, repository instructions, skills, workspace
sandbox, the twenty-one built-in tools and the four remote tool presets. Enabling a
remote preset also asks for its endpoint and optional API key environment
variable. URLs must use HTTPS or HTTP on loopback, without embedded credentials.

Enter keeps each current value; `-` clears a text setting. API key input is
hidden and its current value is never printed. At least one built-in tool
must stay enabled. EOF cancels edits; a newly initialized template remains.
Existing comments, custom paths, sandbox writable roots and custom MCP entries
are preserved. Edits are saved atomically with mode 600 after all questions
finish. Setup makes no API requests. Run flags and environment variables still
override these file settings.

`microagent setup --help` and `microagent help setup` print usage without
reading or creating a config.

For scripts, write the settings directly to a config file and select it with
`--config`. Setup also accepts its existing sequence of answers on redirected
stdin, with questions displayed only on a terminal. In JSON mode, setup
returns `changed: true` when it creates or edits the file.

## CLI automation

`microagent schema` prints a [CLI Spec 0.3 candidate](https://clispec.dev/)
document without reading config or contacting a provider. Pass `-o json`
before a subcommand to request structured results where supported and a JSON
error as the last stderr line on command failure. ACP keeps its JSON-RPC
stdout, and ordinary prompts keep their streamed text and usage lines.
Exit 130 from a signal handler can arrive without an error envelope.

See the [Command Line Interface Guidelines](https://clig.dev/) for the
conventions behind help, diagnostics, and pipe behavior.

## Update

```sh
microagent update                         # replace this binary with the latest release
microagent update --check                 # report the latest release, install nothing
microagent help update                    # the subcommand's own flags, environment and exits
```

The repository it installs from is the one this binary was built for, named by `default_repo` in
`src/update.zig`; a fork builds its own. There is no flag for it.

Each release publishes `microagent-<tag>-<triple>` for `x86_64-linux-musl`, `aarch64-linux-musl`,
`x86_64-macos` and `aarch64-macos`, each with a `.sha256` sidecar. The macOS assets stamp macOS 13
(Ventura) as their minimum version (`MACOS_FLOOR` in the `Makefile`, read back off the asset by
`make check-assets`), so an older Mac refuses the file at exec rather than starting it. Linux has one static asset per
architecture that links no C library (`musl` in the name is only the target triple), so it runs on
glibc and musl hosts alike and a `-gnu` build updates to it. The download is checked
against its sidecar, and the running binary is replaced atomically (following a symlink to the real
file) only when the digest matches. Before the replace, the binary being superseded is kept beside
it as `<path>.prev` (one copy, refreshed on each install), and the install line names it: if the
new release misbehaves, copying `<path>.prev` back over `<path>` restores the previous release
with no network and no re-download. That copy lives in the same directory and under the same
credentials as the binary it protects, so it covers a bad deploy, not a deleted directory or a
lost disk; for those, re-installing from the release assets above is the way back. A mismatch, a
missing asset, or a release page that is not a
GitHub https URL leaves the binary untouched. `GITHUB_TOKEN` lifts the anonymous API rate limit; one
holding a control character cannot go in a header, so it is named on stderr and the release is
fetched anonymously rather than with the token dropped in silence.
A download that fails the way a later one could answer differently is attempted up to three times:
a `408`, `425`, `429`, any `5xx`, or a connection that dies before the answer. A `409` is not
retried. A named `Retry-After` takes the place of the wait, clamped to 30 s; with none (or one
naming no wait), the wait doubles from 1 s under the same 30 s cap.
Exit 1 means the check or the install failed, 2 is a usage error; `microagent update --help`, or
`microagent help update`, has the rest.

## Versioning

The version is `build.zig.zon` and nothing else. [CHANGELOG.md](../CHANGELOG.md) records what
changed in each release, and its preamble states what a minor and a patch may change under `0.y`.
The gates that hold a tag to that policy are in
[CONTRIBUTING.md](../CONTRIBUTING.md#version-and-changelog), and
[SECURITY.md](../SECURITY.md#supported-versions) says which releases are supported.
