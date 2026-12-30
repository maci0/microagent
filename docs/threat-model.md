# Threat model

What can be attacked in microagent, from where, and what stands in the way. Every entry
carries a file reference, so the next pass can re-verify it against the code rather than
against this document. Flags, environment variables and the config file are documented in
[usage.md](usage.md).

Documentation checked: 2026-12-11 against `0.41.0`
([build.zig.zon](../build.zig.zon)), plus the unreleased fixes below. This pass
re-verified the deltas since `0.33.0`: ACP sessions now also connect the
config's and enabled presets' servers (`sessionServers`, `src/main.zig:16001`),
provider identities are configurable (`Impersonate.headers`, `src/config.zig:73`),
and `setup`/`--repl` prompts show only on a terminal (`answer`, `src/setup.zig:114`;
`replPrompt`, `src/main.zig:1224`). Since that pass, an unreadable named config
stops the run instead of falling back to the defaults (`namedConfigError`, `src/main.zig:4081`), ACP sessions and the reader queue are bounded
(`max_acp_sessions`, `src/main.zig:3486`; `max_acp_queued_frames`, `src/main.zig:3512`),
a `GITHUB_TOKEN` holding a control character is named and dropped rather than
dropped in silence (`GithubBearer`, `src/update.zig:192`), and `--help`/`--version`
are not answered over an earlier refused flag (`earlyAction`, `src/main.zig:2991`).
This pass also re-verified the later unreleased fixes: a flattened ACP prompt
over 32 MiB is refused, not truncated (`max_prompt_bytes`, `src/acp.zig:265`;
enforced in `parsePrompt`, `src/acp.zig:267`); a redelivered ACP
`session/new`/`session/prompt` frame replays its completed result within a
bounded retention window instead of running again (`acpCompletedResult`, `src/main.zig:14066`; `max_acp_completed`, `src/main.zig:3501`,
`max_acp_cached_result_bytes`, `src/main.zig:3506`; a duplicate prompt under
the same JSON-RPC id replays the stored terminal response,
`acpReplayFind`, `src/main.zig:14236`, within `max_acp_prompt_replays`, `src/main.zig:3522`); one MCP server may offer at most 128 tools
(`max_tools_per_server`, `src/mcp.zig:104`); a provider sending no usage
block is priced by bytes for the spend ceiling instead of counting zero
(`billedTokens`, `src/chat.zig:259`); streamed model text to a terminal is
escaped (`terminalSafeAnswer`, `src/chat.zig:1693`); text reads strip a
leading BOM (`stripBom`, `src/chat.zig:1470`); and the ACP params and
model-list parsers are fuzzed (`fuzzParams`, `src/acp.zig:981`;
`fuzzModelIds`, `src/main.zig:3899`).
Since `0.33.0`: `microagent upgrade` is an alias for `microagent update`
(`isUpdateCommand`, `src/main.zig:3002`); a credential name split by shell
quoting or an escape in a `bash` command (`.e''nv`, `.e\"nv`) is refused
like the joined spelling (`credentialInCommand`, `src/tool.zig:1761`);
MCP and ACP header values refuse control bytes (`validHeaderValue`, `src/mcp.zig:2314`); the MCP frame-depth guard and the ACP replay key are
fuzzed (`fuzzFrameDepth`, `src/mcp.zig:3902`; `fuzzReplayKey`, `src/main.zig:14362`); and `make check-hardening` refuses a linked ELF
asset that is dynamically linked (`PT_DYNAMIC`) or carries an executable stack. The `0.34.0`
session-log fields (`turn`, `http_status`, `attempts`, `tool_calls`) were
dropped by merge `4ddbfac` after `17c15df` added them and are restored in
the unreleased fixes (`sessionRecord`, `src/session.zig:1908`).
Since that pass, retry jitter and session elapsed times can be injected for a
simulated run and fall back to OS randomness and the wall clock when none is
handed in (`nextJitter`, `src/main.zig:6397`; `recordElapsedMs`, `src/main.zig:6413`); no flag or environment variable sets either pool, so a
production run keeps the spread and the clock it had. Since that pass, flag
and environment values are trimmed of Unicode spaces as well as ASCII ones
(`trimEnvValue`, `src/net.zig:134`), so a key, token, URL, model id or path
copied out of a page cannot carry a no-break or ideographic space into a
header where it rendered invisible and every request failed; `setup` keeps
the config it replaces beside the save as `<path>.bak` at `0600`
(`run`, `src/setup.zig:333`), and `update` syncs the directory entry of the
`<path>.prev` hard link it keeps (`keepPreviousBinary`, `src/update.zig:689`),
so both rollback copies are durable as names, not only as bytes; and the
`ReleaseSmall` Linux build exports a word-at-a-time `memmove` beside its
`memcpy` (`memmoveWords`, `src/copy.zig:24`), whose overlapping-range tests
cover both directions. Since that pass, a stdio MCP server's stderr is
piped and drained through `chat.terminalSafe` (`drainStderr`, `src/mcp.zig:422`)
instead of inherited raw onto the operator's terminal, closing former
gap 15 (now the mitigations table; volume itself stays uncapped); doubled
separators and `.` components spelling `/proc/<pid>/environ` or `cmdline`
are refused like the plain spelling (`isProcfsCredential`, `src/tool.zig:3896`);
and the signal boundary is stated as both signals (`onInterrupt`, `src/tool.zig:453`; `forwardInterruptsToToolGroup`, `src/tool.zig:501`,
installing SIGINT and SIGTERM, signalling every live child group and
exiting 130 without deferred MCP shutdown) beside the update redirect
re-check on the final URI (`exchange`, `src/update.zig:596`).
It is not a penetration test or a complete security audit.

Cite controls as pairs, `` `symbol`, `src/file.zig:line` ``, so `make check-refs`
can verify their definitions. Bare citations can drift onto unrelated code and
need manual review. Python and workflow references also need manual review.
No owner or review cadence is assigned in this repository.

## Contents

- [Summary, risk-ranked](#summary-risk-ranked)
- [Attack surface](#attack-surface)
- [Trust boundaries](#trust-boundaries)
- [Assets](#assets)
- [Threats per boundary](#threats-per-boundary)
- [Mitigations in the code](#mitigations-in-the-code)
- [Gaps, ranked by exploitability and impact](#gaps-ranked-by-exploitability-and-impact)
- [Abuse cases](#abuse-cases)
- [Response readiness](#response-readiness)
- [Review history](#review-history)

## Summary, risk-ranked

| # | Threat | Boundary | Exploitability | Impact | Control today |
| --- | --- | --- | --- | --- | --- |
| 1 | Repository content drives shell execution | repo → model → host | high: any content the model reads can carry an instruction | full compromise of the operator's account, files and keys | prompt wording (`system_prompt`, `src/conversation.zig:95`), a command filter that is empty unless the operator configures it (`deniedInCommand`, `src/tool.zig:2391`), and Landlock or Seatbelt write confinement when enabled and successfully applied (gap 1) |
| 2 | The provider's reply drives shell execution | provider → host | medium: needs a hostile, coerced or MITM'd endpoint | same as 1 | redirect refused (`streamChat`, `src/main.zig:6595`), response caps, timeouts, `bash` timeout default and ceiling (`default_bash_timeout_ms`, `src/tool.zig:84`; `max_bash_timeout_ms`, `src/tool.zig:79`) |
| 3 | The API key is sent to whatever host the environment names | agent → provider | medium: any `https` host is accepted | provider account takeover, bill abuse | plaintext `http` refused off loopback (`net.urlCarriesKey`, `src/net.zig:1488`, enforced in `applyLoadedConfig`, `src/main.zig:1973`) |
| 4 | A named CA bundle replaces the trust store for every TLS connection of the run | environment/argv → agent, agent → provider and GitHub | medium: needs a write to the environment, or `--ca-bundle` on the command line | API-key theft and a substituted release asset with a matching checksum | replaces the system store when the bundle loads (`loadCaBundle`, `src/net.zig:349`); no policy on what a bundle may add (gap 3) |
| 5 | Tools read and write outside the working tree | model → filesystem | high: `read`/`write`/`edit`/`multi_edit` take any path | overwrite `~/.ssh/authorized_keys`, a shell rc file, any file the operator can write | credential paths refused by name with `guard_credentials = true`, off by default (`isCredentialPath`, `src/tool.zig:3825`); configurable sandbox (`[sandbox]` in config) enforces path checks and Landlock rules or a Seatbelt profile to confine writes to writable roots (gap 5) |
| 6 | Tool output carries credentials to the model and on to the provider | host → model → provider | high by default: the refusals are off unless `guard_credentials = true`; with it on, low: needs a credential under a name the rules do not know, or one reached through shell indirection | secret exfiltration through a routine run | eight of the nine tools refuse or exclude a known credential name: the seven that take a path (`read`, `write`, `edit`, `multi_edit`, `search`, `ast` and `git`) plus `bash`, which checks its command words; `todo` takes neither (`credential_globs`, `src/tool.zig:3508`; `credentialInCommand`, `src/tool.zig:1761`; `gitPathspecs`, `src/tool.zig:1382`; `runTool`, `src/tool.zig:1431`); the run's own keys are absent from a tool's environment (`scrubSecrets`, `src/main.zig:3246`); all of it only with `guard_credentials = true`, off by default like the sandbox (`setCredentialGuard`, `src/tool.zig:3941`) |
| 7 | A compromised release replaces the binary | GitHub → host | low: needs the release account or its token | persistent, silent code execution on every later run | sha256 sidecar, host allowlist (`checksumMatches`, `src/update.zig:228`; `hostTrusted`, `src/update.zig:126`) |
| 8 | The API key is visible in the process table | operator → host | low: needs a local reader | key theft by any other process or user on the box | none |
| 9 | A hostile or malformed provider response exhausts memory or CPU | provider → agent | medium | run killed, machine memory spent | per-response cap (`max_response_bytes`, `src/stream.zig:20`), frame cap (`max_frame_bytes`, `src/main.zig:226`), error-body cap (`max_error_body_bytes`, `src/main.zig:241`), timeouts, process-group kill |
| 10 | A hostile repository writes escape sequences to the operator's terminal | repo → terminal | high: any file the model echoes | terminal spoofing, clipboard tricks | control bytes escaped in the gutter (`toolCallLine`, `src/tool.zig:1563`, through `chat.safeText`, `src/chat.zig:1554`) and scrubbed in error text (`terminalSafe`, `src/chat.zig:1806`); streamed model text to a terminal is escaped the same way (`terminalSafeAnswer`, `src/chat.zig:1693`, in `AnswerWriter`, `src/main.zig:7355`), piped stdout keeps the bytes verbatim, and an escaping-allocation failure falls back to the raw bytes (`flushAnswer`, `src/main.zig:7262`, and `AnswerWriter`, `src/main.zig:7355`); a stdio MCP server's stderr is piped and drained through the same escaping (`drainStderr`, `src/mcp.zig:422`) |
| 11 | A hostile model result spends the operator's money | model → provider | medium: a runaway or looping run | unbounded bill on the provider account | per-request `max_tokens` (`buildBody`, `src/main.zig:6259`), turn and wall-clock ceilings, and an opt-in run-wide spend ceiling (`--max-spend-tokens`, `spendCeilingReached`, `src/main.zig:4650`); nothing bounds the spend of a run that set none (gap 8) |
| 12 | An `[[mcp]]` table chooses a program the run executes | operator config → host | medium: needs a write to the config file, the environment or `--config` | arbitrary code execution as the operator; every tool result the server returns reaches the model | in ordinary CLI runs, servers are read only from the config file (`--config`, `MICROAGENT_CONFIG` or `$HOME/.microagent/config.toml`), never from the working tree (`config.parse`, `src/config.zig:617`; `connect`, `src/mcp.zig:2402`), so a repository under review cannot add one through automatic discovery; ACP clients can supply servers (boundary 14); the server's inherited environment is scrubbed of the provider key (`scrubSecrets`, `src/main.zig:3246`); it is trusted exactly as far as a `bash` command the operator wrote, and no further |
| 13 | A remote MCP server, or an enabled preset, returns text the model reads and receives what the model sends it | remote server → model, agent → remote server | medium: needs a hostile or compromised endpoint, or an operator who switched one on; a public endpoint working as intended is the ordinary case | prompt injection through a result (as row 1, by a path that is not the repository), the model's queries and the key seen by a third party | a result is untrusted text like any tool output: the system prompt says so, it is capped at `max_tool_output` (`resultText`, `src/mcp.zig:1571`); presets are off until the config enables one (`toolKey`, `src/config.zig:1484`); `https`, or `http` on loopback, with no userinfo (`validUrl`, `src/mcp.zig:2245`); no redirect, a 4 MB response ceiling and a per-request timeout that cancels the whole exchange (`exchange`, `src/mcp.zig:863`; `readAnswer`, `src/mcp.zig:1003`; `post`, `src/mcp.zig:782`); the key is named in the file by variable, read before the scrub and removed from every child's environment (`withKeys`, `src/mcp.zig:2327`; `scrubSecrets`, `src/main.zig:3246`), while an ACP client sends it inline in the server's headers (boundary 9); the sandbox does not confine this traffic (gap 13) |
| 14 | A skill body is prompt text the model is told to follow | operator config → model | low: needs a write to a skills directory, the config file, or `MICROAGENT_SKILLS` | the run follows instructions the operator did not write, and the conversation is re-sent to the provider | skills are read only from the roots the config file or the variable names, else `$HOME/.microagent/skills`, never from the working tree (`roots`, `src/skill.zig:259`; `discover`, `src/skill.zig:333`), so a repository under review cannot install one; the listing escapes control bytes (`Skills.prompt`, `src/skill.zig:117`); a body reaches the conversation only when the model calls the tool, as a tool result under the same cap as any other |
| 15 | `--repl` resets the money ceiling on every prompt, and one process serves them all | stdin → agent, model → provider | low: needs an operator who left the REPL open on a session nobody is watching | the spend ceiling the operator set bounds one prompt rather than the session, so a long session bills what a short one would have stopped | ceilings are read into `Options`, which `run` takes by value, so turn, time and spend all start again at each prompt (`run`, `src/main.zig:4750`); a REPL prompt over 32 MiB ends the run rather than being truncated (`max_prompt_bytes`, `src/main.zig:1151`); a prompt past a ceiling ends the session with that run's own exit status (gap 14) |
| 16 | A Harbor task container holds the provider key | task container → host credentials | medium: needs a task image written by a third party, which is the ordinary case for a benchmark run | the provider key read out of the container environment, a bill on the operator's account | the endpoint is checked on the host before a container starts (`base_url`, [microagent_agent.py:276](../integrations/harbor/microagent_agent.py)); nothing else about the task is, because executing a third-party task is what the adapter is for (boundary 13, and the abuse case "a poisoned task container") |
| 17 | `setup` writes the config the next run trusts | stdin → config file | low: needs the operator piping a hostile line to the wizard, or a key answer read out of a shell history or a screen recording | a `base_url` pointed at a machine in the middle, which row 3 then makes the key theft; the key itself already on disk, as row 8 says | the answer is refused if it carries a control byte or is not UTF-8 (`answer`, `src/setup.zig:114`); a url answer is held to `https`-or-loopback and an `api_key_env` to a name a spawn can carry (`validUrl`, `src/mcp.zig:2245`; `validEnvName`, `src/mcp.zig:2278`); the wizard writes changed content atomically at `0600` after a final unchanged-file check (`run`, `src/setup.zig:333`); it writes no `[[mcp]]` table and no `deny_commands` entry, so its questions do not directly configure a child program (`setValue`, `src/config.zig:155`) |
| 18 | A stuck model re-sends the whole conversation for an answer it already has | model → provider | medium: needs a provider or a model that loops, which takes no hostile input at all | a bill at the default thousand-turn ceiling, re-sending every earlier turn's tool output each time | three consecutive repeat rounds of built-in non-writing calls end the run with exit 3 (`stuck_repeat_turns`, `src/main.zig:5140`; `repeatedTurn`, `src/main.zig:5295`; the rule is in the mitigations table); the turn and response ceilings still stand behind it (gap 8) |
| 19 | The provider keeps a cached copy of the conversation, by default, for an hour | agent → provider | none needed: it is the default for every model whose name starts with `claude` | the file contents and tool output the model read stay at a third party for at least the TTL after the request returns, and a cache write is billed above an uncached turn | the markers carry the TTL `prompt_cache` names, `1h` unless the file says otherwise (`CacheTtl`, `src/config.zig:64`), are sent to a Claude-named model only (`cacheTtl`, `src/main.zig:5956`; `namesCacheControlModel`, `src/main.zig:5963`), and `prompt_cache = "off"` sends neither marker; a provider that refuses one has it shed before the request is called wrong (`shedOptional`, `src/main.zig:6164`) |

`microagent` is a local CLI with no network listener or database. It stores
configuration and session logs locally and exposes the operator's machine to
model-driven tools. An attacker wants the keys, source tree and host. A run reads
the API key from the environment, command line or config file;
`setup` can write it into that file (rows 8 and 17).

## Attack surface

### Entry points in the code

| Entry point | What arrives | Handled at |
| --- | --- | --- |
| Command line, agent mode | prompt, flags, API key in `argv` | `parseArgs`, `src/main.zig:2826`; `main`, `src/main.zig:670`; `valued_flags`, `src/main.zig:2690` holds every valued flag the run accepts: `-p/--print`, `--prompt-file`, `--output-schema`, `--output-file`, `--resume`, `--fork`, `-m/--model`, `-b/--base-url`, `-k/--api-key`, `--ca-bundle`, `--config`, `--reasoning-effort`, `--temperature`, `--budget`, `--max-spend-tokens`, `--max-turns`, `--max-tokens`, `--stall-timeout`. `--repl` takes no value and is set in `parseArgs`. `runMain`, `src/main.zig:709`, strips the global `-o`/`--output` (`stripOutput`, `src/clispec.zig:987`) before dispatching `acp`, `update`, `setup` and `schema` ahead of the agent flags. `--help` and `--version` are answered from a parse into a scratch `Options` (`earlyAction`, `src/main.zig:2991`), so a refusal before the request (`--nope --help`) is reported with exit 2 rather than answered over (`writeAction`, `src/main.zig:342`); a refusal to write that text to stdout is exit 1, not 0 (`writeText`, `src/main.zig:334`) |
| `microagent acp`, stdin JSON-RPC | client-selected directories, prompts, models and MCP servers; access carries operator authority (boundary 14) | `runAcp`, `src/main.zig:15148`; `acpReadFrame`, `src/main.zig:15899`; `parseNewSession`, `src/acp.zig:212`; `parsePrompt`, `src/acp.zig:267` |
| `--repl`, and standard input with it | a second untrusted prompt channel, read a line at a time and kept in one conversation across the whole process, where an `argv` prompt is one prompt in one process | `replPrompt`, `src/main.zig:1224`, called from the run loop in `runMain`, `src/main.zig:709`; line cap `max_prompt_bytes`, `src/main.zig:1151` |
| `--ca-bundle <file>` | the PEM file whose certificates vouch for the provider and for GitHub | `net.caBundlePath`, `src/net.zig:450`; `loadCaBundle`, `src/net.zig:349`; applied via `caBundlePath`, `src/net.zig:450`, and `run`, `src/update.zig:911` |
| `--config <file>`, `MICROAGENT_CONFIG`, `~/.microagent/config.toml` | the provider settings (`model`, `base_url`, `api_key`, the last a credential in the clear), the `headers` table added to every provider request and the `impersonate` preset that merges ahead of it, the ACP model list (`models`, `discover_models`), the `reasoning_effort` level and `system_prompt_extra` text, skill roots, `[[mcp]]` and `[tools.<name>]` tables, denied shell commands, and sandbox settings: what the prompt says, what the run starts or contacts, which tools it offers, what shell execution refuses, and filesystem confinement. A named path that cannot be read stops the run instead of falling back to the defaults, so a typo'd `--config` cannot silently run with the built-in provider, no sandbox and no denied commands (`configReadWorthReporting`, `src/main.zig:4354`; `namedConfigError`, `src/main.zig:4081`; enforced in `runMain`, `src/main.zig:709`, after `loadConfig`) | `configSource`, `src/main.zig:4452`; `loadConfig`, `src/main.zig:4035`; `config.parse`, `src/config.zig:617`; cap `max_config_bytes`, `src/main.zig:236` (64 KB) |
| `[[mcp]]` tables in that config | programs the run starts over stdio (`command`, `args`, and an `env` map copied onto the scrubbed environment the child would otherwise inherit, whose values are the second place in this file a secret is written in the clear after `api_key`), remote servers it sends POSTs to (`url`), and the tools they offer | `connect`, `src/mcp.zig:2402`; `spawnOne`, `src/mcp.zig:2933`; `handshake`, `src/mcp.zig:3033`; parsed in `serverKey`, `src/config.zig:1406`; a config whose mode another account can read is named on stderr for either secret it holds, `holdsConfigSecret`, `src/main.zig:4150` |
| An MCP server's own stderr | its diagnostics, piped and drained by a thread through the same terminal escaping as every other untrusted byte, uncapped in volume (a server that logs without bound fills the terminal, not memory) | `spawnOne`, `src/mcp.zig:2933`; `drainStderr`, `src/mcp.zig:422`, started in `spawnOne` and joined in `reap`, `src/mcp.zig:273` |
| The default config path, on a first run that finds nothing there | the commented template is written to `$HOME/.microagent/config.toml`, so the program creates a file the operator did not name; it is created exclusively at `0600` under a `0700` directory, so a second run racing the first keeps the first file, and it is synced before the run says it was written | `writeDefaultConfig`, `src/main.zig:4372`; called from `loadConfig`, `src/main.zig:4035`. A path somebody named with `--config` is never created for them |
| `[tools.<name>]` tables in that config | which built-in tools the model is offered, and which of the public remote servers `web_search`, `context7`, `grep_app` and `deepwiki` are enabled (all four are off by default), with their url, key variable name and timeout | `toolKey`, `src/config.zig:1484`; `toolConfigError`, `src/main.zig:1621`; `builtinToolsJson`, `src/main.zig:5612`; refusal in `dispatchCall`, `src/main.zig:7529` |
| The provider's `GET <base_url>/models` answer, with `discover_models = true` | model limits and ids added to the ACP model selector | `discoverModels`, `src/main.zig:3996`; `fetchModels`, `src/main.zig:3968`; `parseModelIds`, `src/main.zig:3576`; bounds in the mitigations table |
| Responses of a remote MCP server (JSON body or event stream) | text that becomes a tool result, and the session id echoed on later requests | `exchange`, `src/mcp.zig:863`; `readAnswer`, `src/mcp.zig:1003`; `sseLine`, `src/mcp.zig:1078` |
| `skills` in that config, `MICROAGENT_SKILLS`, `~/.microagent/skills` | `SKILL.md` bodies the model may load, as prompt text | `roots`, `src/skill.zig:259`; `discover`, `src/skill.zig:333`; `call`, `src/skill.zig:813`; cap `max_skill_bytes`, `src/skill.zig:41` |
| `AGENTS.md` in the working directory, or the paths `agents_files` names | repository text the run follows as instructions, appended to the system prompt between a begin and an end marker naming the file, with the prompt stating that the block governs the task and cannot widen it, lift the prompt's rules, authorize a credential, or send anything off the machine | `agentsBlock`, `src/main.zig:1284`; `readAgentsFile`, `src/main.zig:1381`; cap `max_agents_bytes`, `src/main.zig:200` (128 KB, raised from 16 KB in 0.10.0); `agents_files = []` turns the read off |
| Command line, `update` (alias `upgrade`, same flags) | `--check` | `parseArgs`, `src/update.zig:865`; `run`, `src/update.zig:911`; dispatched from `runMain`, `src/main.zig:709`, at `src/main.zig:899`; the alias is `isUpdateCommand`, `src/main.zig:3002` |
| Command line, `setup`, and standard input with it | `--config <file>`, and then one answer per prompt: the provider `base_url`, `model`, and the `api_key` written into the config file in the clear, the system prompt addendum, which repository instructions, skills and sandbox are enabled, which built-in tools are offered, and for each of the four shipped remote presets whether it is on plus its `url` and `api_key_env`. It writes no `[[mcp]]` table and no `deny_commands` entry, so a remote server or command filter is left as the file had it | `configArg`, `src/setup.zig:44`; `run`, `src/setup.zig:333`, dispatched from `runMain`, `src/main.zig:709`, which creates the template first (`writeDefaultConfig`, `src/main.zig:4372`); the questions are `questions`, `src/setup.zig:198`; every answer passes the escape and control-byte check (`answer`, `src/setup.zig:114`) and is written through `setValue`, `src/config.zig:155`, into the same `0600` file a run reads, atomically and only if a final reread finds the bytes unchanged (mitigations table) |
| `MICROAGENT_MODEL`, `MICROAGENT_BASE_URL`, `MICROAGENT_REASONING_EFFORT` | endpoint, model, response style | `envValue`, `src/main.zig:2308`; read in `runMain`, `src/main.zig:709`, through `envValue`, `src/main.zig:2308`; a run left with no endpoint is refused there too, `runMain`, `src/main.zig:709` |
| `MICROAGENT_MAX_TURNS`, `MICROAGENT_MAX_TOKENS` | loop and response ceilings | `max_turns_default`, `src/main.zig:158` (1000 turns); `default_max_tokens`, `src/main.zig:173`; both through `ceiling`, `src/main.zig:2418` |
| `--temperature <n>`, `MICROAGENT_TEMPERATURE` | the sampling the provider draws from, 0 to 2, sent in the request body when one is set | `temperature`, `src/main.zig:2358`; `temperatureFromEnv`, `src/main.zig:2399`; range `min_temperature`, `src/main.zig:189`; written by `bodyPrefix`, `src/main.zig:5667` |
| `MICROAGENT_API_KEY` | provider credential | `key_var`, `src/main.zig:3107`; resolved in `resolveKey`, `src/main.zig:3099` |
| `api_key` in the config file | provider credential, in the clear on disk | read by `config.parse`, `src/config.zig:617`; resolved in `resolveKey`, `src/main.zig:3099`; no key file is read |
| `MICROAGENT_CA_BUNDLE`, `SSL_CERT_FILE` | trust anchors for the provider host and for GitHub | `caBundlePath`, `src/net.zig:450`, read in `optionsFromEnv`, `src/main.zig:2038`; loaded via `loadCaBundle`, `src/net.zig:349`, and `run`, `src/update.zig:911` |
| `MICROAGENT_BUDGET_SECONDS`, `--budget` | wall-clock ceiling on the run, suspended time included | `optionalCeiling`, `src/main.zig:2626`; carried by `Budget`, `src/main.zig:4513` |
| `MICROAGENT_MAX_SPEND_TOKENS`, `--max-spend-tokens <n>` | run-wide token ceiling, counted before each turn | `optionalCeiling`, `src/main.zig:2626`; read in `runMain` by `optionalCeilingFromEnv`, `src/main.zig:2505`; checked by `spendCeilingReached`, `src/main.zig:4650`, in `run`, `src/main.zig:4750` |
| `MICROAGENT_STALL_TIMEOUT`, `--stall-timeout <s>` | connection setup and request write/read deadline, 120 s by default | `default_stall_timeout_s`, `src/main.zig:176`; `openChatRequest`, `src/main.zig:6679`; `withStallTimeout`, `src/main.zig:6335` |
| `MICROAGENT_SESSION_DIR` | where the JSONL run log is written | `sessionDir`, `src/session.zig:35`; read by `optionsFromEnv`, `src/main.zig:2038` |
| `HOME` | the root of every default path: the config file, the session store, the skill roots, and the `~` a config value or `MICROAGENT_SKILLS` expands; it is trimmed, and an empty one is no home rather than a path off the root | `homeDir`, `src/net.zig:708`; `expandHome`, `src/net.zig:730`; held to one list in `env_vars`, `src/main.zig:3162` |
| `TMPDIR` | a directory a sandboxed run may write to, added to the writable roots when the value is absolute and no other root covers it | `resolveWritableRoots`, `src/sandbox.zig:80`; read at `src/sandbox.zig:134`; a value that is not absolute adds no root |
| `MDEBUG` | protocol notes and the resolved configuration on stderr, never a key | `debugEnabled`, `src/main.zig:2316`; `traceConfig`, `src/main.zig:4279` |
| `NO_COLOR`, `TERM` | whether the gutter draws a tool's name in bold; `NO_COLOR` is read for presence and trimmed, so `NO_COLOR=false` still turns colour off, and `TERM=dumb` does | `colorEnabled`, `src/net.zig:470`; consulted once per gutter line by `noteToolCall`, `src/tool.zig:1547`; both held in `env_vars`, `src/main.zig:3162` |
| `GITHUB_TOKEN` | credential, presented only to `api.github.com`, and never to a tool subprocess | `githubBearer`, `src/update.zig:210`; narrowed by `bearerFor`, `src/update.zig:221`; applied per request at `exchange`, `src/update.zig:596` |
| `OTEL_*`, `TRACEPARENT`, `TRACESTATE` | the OTLP collector the run exports spans and metrics to, the headers it is sent, and the parent span; an unusable value or an unread `OTEL_EXPORTER_OTLP_*` exits 2 | `fromEnv`, `src/otel.zig:93`; `telemetryConfig`, `src/main.zig:3265` |
| GitHub release JSON | tag, page URL, asset names, download URLs | `parseRelease`, `src/update.zig:245` |
| Downloaded asset and `.sha256` sidecar | bytes that become the running executable | `fetch`, `src/update.zig:487`; gated by `installIfVerified`, `src/update.zig:816` |
| Streamed provider response (SSE) | model text and tool calls | `streamChat`, `src/main.zig:6595`; `applyFrame`, `src/stream.zig:2245` |
| Tool call arguments | what the model wants done | `runTool`, `src/tool.zig:1431` |
| A `todo` call's items | the model's own scratch list, echoed back into the conversation; the ninth tool is the only one that touches neither the filesystem nor a subprocess | `toolTodo`, `src/tool.zig:5302`; bounds `max_todo_items`, `src/tool.zig:5294` and `max_todo_text_bytes`, `src/tool.zig:5295`; the text is escaped by `chat.safeText`, `src/chat.zig:1554` |
| Files in the working tree | the model's evidence, and its instructions | `toolRead`, `src/tool.zig:4008`; the instructions block assembled by `agentsBlock`, `src/main.zig:1284` between `agents_fence_open`, `src/main.zig:207` and `agents_fence_close` |

There is no network listener, webhook or scheduled job. ACP uses JSON-RPC over stdin/stdout. microagent
itself talks to the provider's base URL, GitHub and remote MCP endpoints. In ordinary
CLI runs the config names the MCP endpoints; an ACP session connects the config's
`[[mcp]]` and enabled preset servers plus the client's, with a client server
replacing a config server of the same name (`sessionServers`, `src/main.zig:16001`).
All four presets (web_search, context7, grep_app, deepwiki) are
off by default. `enabled = true` under `[tools.<name>]` offers that preset's tools and a call
sends its arguments to the configured endpoint. Disabled presets receive no requests.
An MCP server it starts is a separate program and
may talk to whatever its operator configured. That traffic is the server's, not this binary's, and
the config entry is the operator's statement that the program is trusted. The traffic to a remote
server is this binary's, and the sandbox does not confine it.

Standard input serves three roles: setup answers, REPL prompts and ACP JSON-RPC.
`setup` validates answers and hides the key at a terminal (boundary 12); this does
not protect input from a wrapper or a process already controlling that terminal.
Questions and prompts are shown only when stdin is a terminal
(`interactive`, `src/setup.zig:341`; `interactive`, `src/main.zig:1226`): a piped
`setup` stdin still supplies answers and a piped REPL still reads prompts,
but neither prints its prompts, help, or current values (`answer`, `src/setup.zig:114`).
REPL lines append to the existing conversation and are limited to 32 MiB; an
oversized line ends the run rather than sending a partial prompt
(`max_prompt_bytes`, `src/main.zig:1151`). ACP JSON-RPC carries more than
prompt text (boundary 14).

### Surface added by deployment

- The binary resolves `rg`, `ast-grep` and `git` through `PATH`, and runs `/bin/sh`
  (`toolSearch`, `src/tool.zig:6165`; `toolAst`, `src/tool.zig:6240`; `toolGit`, `src/tool.zig:992`; `toolBash`, `src/tool.zig:3194`). A hostile `PATH` entry is a hostile
  tool, and `bash` runs whatever name the model typed.
- The Harbor adapter runs the binary inside third-party task containers with the provider
  key in the container environment
  (`api_key`, [microagent_agent.py:145](../integrations/harbor/microagent_agent.py), read into the
  container environment at `:626`), so a poisoned task reaches the container plus the key. The
  endpoint is checked on the host before a container starts (`base_url`,
  [microagent_agent.py:276](../integrations/harbor/microagent_agent.py)): a
  `MICROAGENT_BASE_URL` with no scheme, or a plaintext one off loopback, is refused there
  rather than by the binary inside the container, which already holds the key.
- CI builds release assets with the workflow's own token and publishes them with
  `gh release create` ([release.yml:208](../.github/workflows/release.yml)). That account
  is the trust anchor for every future `microagent update`.

## Trust boundaries

1. **Operator → agent.** The prompt is untrusted input like any other. There is no
   validation point: (`setPrompt`, `src/main.zig:3076`) stores it and (`openConversation`, `src/conversation.zig:685`) appends it to the conversation verbatim.
2. **Repository content → model → host.** The most important boundary in the project. The
   model reads files, source and tests, and issues tool calls from what it read
   (`system_prompt`, `src/conversation.zig:95`). Nothing in the program separates the model's own
   plan from an instruction it found in a file; only an instruction in the prompt does.
3. **Provider → agent.** The streamed reply decides the next action. The validation point
   is (`applyFrame`, `src/stream.zig:2245`), which bounds the shape, not the intent.
4. **Agent → provider.** The key goes out in an `authorization` header (`authHeaders`, `src/main.zig:6317`) to whatever host `base_url` names, after the scheme check in
   `runMain`, `src/main.zig:709`, in `applyLoadedConfig`, `src/main.zig:1973`. Beside it goes one `User-Agent`
   defaulting to the program and its version (`net.user_agent`, `src/net.zig:274`).
   The config's `impersonate` preset (`none`, `opencode`, `claude-code`, `codex`,
   `gemini-cli`; `Impersonate`, `src/config.zig:66`) and `headers` table can replace the
   provider identity and add companion headers, merged by `Impersonate.headers`, `src/config.zig:73` (an explicit header overrides the preset's of the same name).
   The `headers` table itself cannot name a reserved header (`Authorization`,
   `Content-Type`, `Accept`, `Content-Length`, `Transfer-Encoding`, `Host`,
   `Connection`, `Accept-Encoding`, `x-opencode-session`; `reserved_provider_headers`, `src/config.zig:1850`, enforced in `providerHeaders`, `src/config.zig:1859`),
   duplicate a name in another case, or carry control bytes. The merge happens once
   at run start (`src/main.zig:823`) and in `runAcp`, `src/main.zig:15148`, at
   `src/main.zig:15043`, so the
   merged set also rides on the `GET <base_url>/models` discovery request
   (`discoverModels`, `src/main.zig:3996`). A configured `User-Agent` (preset or
   explicit) omits the default (`authHeaders`, `src/main.zig:6317`). Remote MCP
   servers and the release API keep the default identity. A session ID is minted
   when `impersonate` is `opencode`/`codex` or an OpenCode host is detected
   (`isOpenCode`, `src/main.zig:6360`): `ses_` + 32 hex chars for opencode, 32 hex
   otherwise, reused for the conversation in this process, containing no local
   identifiers (`endpoint`, `src/main.zig:6431`). The bytes come from
`nextIdBytes`, `src/main.zig:6381`: OS randomness in a production run, a
caller-handed pool in a test or simulated run, each value used once and OS
randomness again past the pool — the pool has no flag or variable spelling,
so nothing an operator or a repository sets can predict the id. It is sent as `x-opencode-session`, except for `codex` off an OpenCode host. `opencode` also sends it as
   `x-opencode-session-id`, `x-session-affinity` and `x-session-id`, `codex`
   (off an OpenCode host) sends it only as `session_id`.
5. **Model → filesystem and process.** `bash` runs `/bin/sh -c` with the model's string
   (`toolBash`, `src/tool.zig:3194`); `read`, `write`, `edit` and `multi_edit` take any path (`toolRead`, `src/tool.zig:4008`; `toolWrite`, `src/tool.zig:4478`; `toolEdit`, `src/tool.zig:4516`).
6. **GitHub → host.** `update` downloads bytes and writes them over the running executable
   (`fetch`, `src/update.zig:487`; `installIfVerified`, `src/update.zig:816`).
   Validation point: `installIfVerified`, `src/update.zig:816`.
 Everything the run sends also
stays with the provider when a cache marker is set: for a Claude-named model the
conversation is cached for the TTL `prompt_cache` names, `1h` by default, and the
session ID is the only name that copy carries (`cacheTtl`, `src/main.zig:5956`).
7. **Secrets → process.** The key enters from `argv`, the environment or a file, lives in
   process memory for the run, and leaves only in the `authorization` header. It is never
   written to the session log. It is also absent from every tool and MCP server
   environment, so no tool result can carry it ([usage.md](usage.md#tool-environment)).
8. **Operator config → host (MCP).** The `[[mcp]]` tables name programs the run starts as
   children before the first request; the tools they report are advertised to the model and
   dispatched to them (`config.parse`, `src/config.zig:617`; `connect`, `src/mcp.zig:2402`).
   Validation point for ordinary CLI runs: the tables come from the config file named by `--config`, the variable
   or `$HOME/.microagent/config.toml`, and from nowhere in the tree (`configSource`, `src/main.zig:4452`). The children inherit the scrubbed environment, which lacks the
   provider key (`scrubSecrets`, `src/main.zig:3246`). Under `microagent acp` each session
   starts the config's servers and the client's (merged and de-duplicated by name,
   client wins; `sessionServers`, `src/main.zig:16001`) with the same scrubbed
   environment (`acpStartSession`, `src/main.zig:16062`). A server whose name or tool name
   cannot be spelled in a tool name is refused (`validName`, `src/mcp.zig:2359`). What a
   configured server does with its own authority is the operator's decision, as with a
   `bash` command they write.
9. **Remote MCP server → model, and agent → remote server.** A `url` table, an enabled preset or an ACP-supplied HTTP server
    sends each tool call's name and arguments to an HTTPS endpoint the operator or ACP client named, and the text
    it answers with becomes a tool result, as a file's contents do. Validation points: the url
    must be `https`, or `http` on loopback, with no userinfo (`validUrl`, `src/mcp.zig:2245`); a
    redirect is an error, the body is capped at 4 MB and the request at its timeout (`exchange`, `src/mcp.zig:863`); the key is looked up by a variable name written in the file and sent in one
    header (`withKeys`, `src/mcp.zig:2327`), and that variable is removed from the
    environment every child inherits (`scrubSecrets`, `src/main.zig:3246`). An ACP client names
    the endpoint itself and sends the key inline in the server's `headers`, which are checked only
    for header-breaking bytes (`parseMcpServer`, `src/acp.zig:95`). The argument text the model wrote is
    checked as JSON before it is spliced into the `tools/call` frame as the bytes the model sent,
    so a truncated or double-spelled object is refused here rather than handed to a server that
    answers with its own parse error (`callParams`, `src/mcp.zig:1539`). Nothing checks what the
    endpoint says: a result can carry instructions, and it is untrusted for the same reason a file
    from a repository under review is.
10. **Standard input → agent (`--repl`).** A prompt read from a terminal becomes a user message
    in a conversation the model has already been answering from, so it arrives with every earlier
    turn's tool output in the request body (`replPrompt`, `src/main.zig:1224`, called from the run
    loop in `runMain`, `src/main.zig:709`). Validation point: the line length, and nothing else.
    The read happens after the config, the skills, the `AGENTS.md` block and the MCP children are
    already built, so a prompt on stdin cannot change any of them; it carries the same trust the
    `argv` prompt has, over a channel that stays open. What differs is duration rather than
    authority: one process serves every prompt, and the only wall between them is the operator's
    typing.
11. **Operator skills → model.** A `SKILL.md` body is instruction text the model is told to
    follow. It reaches the conversation only when the model calls the `skill` tool (`call`, `src/skill.zig:813`). Validation point: the roots are the config file's `skills` list,
    the directories `MICROAGENT_SKILLS` names, or the operator's home directory, never the
    tree (`roots`, `src/skill.zig:259`; `discover`, `src/skill.zig:333`).
12. **Operator answers → config file (`setup`).** Answers set the provider endpoint,
    model, key, prompt addendum, repository instructions, skills, sandbox, built-in tools
    and four remote presets (`questions`, `src/setup.zig:198`). The wizard preserves
    existing `[[mcp]]` tables and `deny_commands`; it does not author them
    (`setValue`, `src/config.zig:155`). Each answer is trimmed, checked for UTF-8 and
    header control bytes; displayed current values are escaped and the key is hidden
    (`answer`, `src/setup.zig:114`). URL answers require HTTPS or loopback HTTP without
    userinfo, and `api_key_env` must be a valid environment name
    (`validUrl`, `src/mcp.zig:2245`; `validEnvName`, `src/mcp.zig:2278`). Before saving,
    the wizard re-parses the result, enforces the 64 KB cap, rereads the original to
    detect changes, and writes changed content atomically at `0600`
    (`run`, `src/setup.zig:333`; `writeFileAtomic`, `src/net.zig:1000`), keeping
    the replaced file beside it as `<path>.bak` at `0600` before the save (one
    copy, best-effort: a copy that cannot be kept costs the way back, never
    the save). These checks validate syntax and storage, not whether the
    chosen endpoint is trusted.
13. **Task container → host credentials (Harbor).** The Harbor adapter starts each benchmark task
    as a container and puts the provider key in its environment, so whatever the task image runs
    holds the key for the length of the run (`api_key`,
    [microagent_agent.py:145](../integrations/harbor/microagent_agent.py), written into the
    container environment at `:626`). Validation point: the endpoint is checked on the host
    before a container starts, refusing a url with no scheme or a plaintext one off loopback
    (`base_url`, [microagent_agent.py:276](../integrations/harbor/microagent_agent.py)); nothing
    else about the task is checked, because a task is third-party code by design and the run
    exists to execute it.
14. **ACP client → host and provider.** A client supplies session directories,
    prompts and MCP servers over stdin. It can therefore choose executable commands
    or remote endpoints without editing the operator's config
    (`parseNewSession`, `src/acp.zig:212`; `acpStartSession`, `src/main.zig:16062`).
    Directory fields must be absolute; server arguments, environment entries and headers
    receive structural checks (`parseMcpServer`, `src/acp.zig:95`). Session startup rejects
    SSE transport and connects the supplied stdio/HTTP servers through the MCP client,
    merged with the config's `[[mcp]]` and enabled preset servers — a client server
    replaces a config server of the same name (`sessionServers`, `src/main.zig:16001`).
    Tools and those servers inherit the scrubbed environment, as in a terminal run:
    `MICROAGENT_API_KEY`, `GITHUB_TOKEN`, `OTEL_EXPORTER_OTLP_HEADERS` and each `api_key_env` variable are removed
    before any session spawns a tool or a server (`scrubSecrets`, `src/main.zig:3246`,
    called in `runAcp`, `src/main.zig:15148`).
    One connection holds at most 16 sessions (`max_acp_sessions`, `src/main.zig:3486`;
    a further `session/new` is refused until one closes), and the reader thread
    queues at most 128 unread frames before applying backpressure to stdin
    (`max_acp_queued_frames`, `src/main.zig:3512`; the queue waits in `waitForRoom`, `src/main.zig:14747`), so a
    client that only ever opens sessions, or pipelines frames faster than prompts
    finish, cannot accumulate children and frames without bound for the life of
    the process. Treat access to ACP stdin as operator authority. The `auto` and `code` modes offer the same tool behavior and are not
    permission modes (`writeModesJson`, `src/acp.zig:420`).

Once the model calls `bash`, the command has the operator's authority; an applied kernel
sandbox confines its writes, not its reads, network or environment. No user confirmation sits
between a model decision and a command. The one transition this program does not own is the
Harbor one: the key crosses into a third-party container at startup, before the first prompt.

## Assets

| Asset | Why it matters | Where it lives |
| --- | --- | --- |
| Provider API key | bills, model access, provider account | `argv`, the environment or the config file, then process memory; through the Harbor adapter, also the environment of every third-party task container (`api_key`, [microagent_agent.py:145](../integrations/harbor/microagent_agent.py), placed into the container environment at `:626`) |
| `GITHUB_TOKEN` | releases API access, and repository scope beyond it | environment, then an `Authorization` header on `api.github.com` only (`bearerFor`, `src/update.zig:221`); absent from every tool subprocess (`secret_env_vars`, `src/main.zig:3219`) |
| `OTEL_EXPORTER_OTLP_HEADERS` | the collector's credential | environment, then headers on the collector POSTs only, refused over plain http to anything but loopback (`fromEnv`, `src/otel.zig:93`); never in a diagnostic; absent from every tool subprocess (`secret_env_vars`, `src/main.zig:3219`) |
| `api_key` in the config file | the same key, on disk and in the clear | read in `resolveKey`, `src/main.zig:3099`; the file is not a credentials path, so the `read` tool can open it: keep it out of a workspace the model is given; a config holding one whose group or other bits are set is named on stderr (`secretInReadableFile`, `src/main.zig:4113`). `setup` types it there: the wizard turns terminal echo off, prints the current value as `set; hidden`, and restores terminal settings on SIGINT/SIGTERM, so the key is not echoed, painted or captured the way an ordinary typed line is (`answer`, `src/setup.zig:114`); it then writes the file `0600` through the same atomic write as an editing tool (`run`, `src/setup.zig:333`) |
| The config file itself | it decides the endpoint, the key, the system prompt, which programs the run starts and which tools it is offered | `--config`, `MICROAGENT_CONFIG` or `$HOME/.microagent/config.toml` (`configSource`, `src/main.zig:4452`), parsed at `config.parse`, `src/config.zig:617`; the trust root for config-supplied servers and boundary 12; an ACP session also connects these servers next to the client's (`sessionServers`, `src/main.zig:16001`), and ACP clients supply their own servers; neither a run nor `setup` automatically discovers a config in the working tree; an explicit path can still point there |
| A secret in an `[[mcp]]` `env` table | the server's own token, written in the clear beside a `command` the same file names | the config file, parsed in `serverKey`, `src/config.zig:1406`, at `serverKey`, `src/config.zig:1406`; the value is copied onto the scrubbed environment the child inherits (`spawnOne`, `src/mcp.zig:2933`), so it is a secret on disk and never in the model's context. `chmod 600` is the same rule `api_key` is held to, and the file-mode note covers this one too: `holdsConfigSecret`, `src/main.zig:4150`, asks whether the config writes a secret anywhere rather than only at the top level, and the line names the server rather than the value (`configSecretName`, `src/main.zig:4177`). It is a note, not a refusal, and it stays silent on a mode it cannot read |
| Source tree and everything in it | `.env`, keys, unreleased work | read by (`toolRead`, `src/tool.zig:4008`), credentials refused by `isCredentialPath`, `src/tool.zig:3825`, sent to the provider in the request body |
| A remote MCP server's key | access to the operator's account at that service | the environment, named by `api_key_env`; copied once by (`withKeys`, `src/mcp.zig:2327`), sent in one request header, removed from every child's environment (`scrubSecrets`, `src/main.zig:3246`); never in the config file or a log line. An ACP-supplied server's key arrives inline from the client (boundary 9) |
| Host compute and credentials | the shell inherits the environment minus this binary's own credentials | `scrubSecrets`, `src/main.zig:3246` |
| The binary itself | a replaced copy runs on every later invocation | replaced at `replaceBinary`, `src/update.zig:769`; the superseded binary is kept beside it as `<path>.prev` before the replace (`keepPreviousBinary`, `src/update.zig:689`), so a bad deploy rolls back by copying it back; its directory entry is synced with its bytes, so the rollback name survives a power loss |
| Run logs (pruning) | logs older than the windows, or an fsynced trail, deleted without a trace | the pruner (`pruneSessionsTo`, `src/session.zig:1375`) names any prune past the age window, or of more than one log at once, on stderr with both counts; routine one-log trims are silent; age-only deletions stop at 10 per pass (`max_age_prune_per_pass`, `src/session.zig:1095`), so a clock set forward cannot empty the store in one run, and the capped pass is named |
| Run logs | working directory below the home and no account name, model, token counts, finish reason | `~/.microagent/sessions`, capped at 200 logs, one per run (`pruneSessions`, `src/session.zig:1240`; `max_session_logs`, `src/session.zig:1071`; the `cwd` a record carries, `recordCwd`, `src/session.zig:866`) |
| Token spend | `--max-turns` defaults to 1000 turns; the opt-in `--max-spend-tokens` bounds reported token use, not currency, and a provider sending no usage block is priced by bytes instead of zero (`billedTokens`, `src/chat.zig:259`) | `max_turns_default`, `src/main.zig:158`; `default_max_tokens`, `src/main.zig:173`; `spendCeilingReached`, `src/main.zig:4650` |
| The conversation as a third party keeps it | the cache markers make the provider retain the request prefix, file contents and tool output included, for the TTL they name | on the provider's side, not on this host: `1h` by default for a Claude-named model until the run drops the markers (`CacheTtl`, `src/config.zig:64`; `cacheTtl`, `src/main.zig:5956`); `prompt_cache = "off"` sends none ([usage.md](usage.md#prompt-cache)) |

## Threats per boundary

### Operator → agent (STRIDE: spoofing, tampering, information disclosure)

- A hostile endpoint setting steers requests and receives the key. A prompt alone does
  not change `base_url`; a harness must pass attacker-controlled data as a flag, environment
  variable or config value for that setting to change.
- A positional prompt is passed into the conversation as supplied
  (`setPrompt`, `src/main.zig:3076`; `openConversation`, `src/conversation.zig:685`).
  Prompt files and REPL lines are capped at 32 MiB (`max_prompt_bytes`, `src/main.zig:1151`).
  ACP caps frames at 64 MiB (`max_acp_frame_bytes`, `src/main.zig:3513`) and decoded
  prompt text at 32 MiB (`max_prompt_bytes`, `src/acp.zig:265`). The prompt is
  sent again on later turns, so a large input can raise the cost of each turn.
- A REPL prompt arrives on a conversation that has already run tools, so it is answered with the
  earlier turns' file contents and command output still in the request body (`replPrompt`, `src/main.zig:1224`). A line typed after a run that read a credential the name rules missed
  carries that credential's bytes to the provider again, on a run the operator is watching and
  believes has already ended.

### Standard input → config file (`setup`) (tampering, information disclosure)

- **Tampering.** Every answer becomes a config value the next run trusts, and the file is written
  without a question afterwards. A `base_url` answer is the one that costs: it survives as the
  endpoint every later turn's `api_key` is sent to, so the answer that matters most is the one
  the wizard validates least, since `https` is the whole rule
  (`string`, `src/setup.zig:171`, at `src/setup.zig:136`; written by `setValue`, `src/config.zig:155`).
- **Tampering, second process.** Two editors of one config, which `setup` handles: the
  final reread-and-save runs under an exclusive advisory lock on the config file itself, and a mismatch aborts saving; a writer that never takes the
  lock can still rename past it
  (`run`, `src/setup.zig:333`, at `src/setup.zig:327-328`).
- **Information disclosure.** The key answer turns terminal echo off and reports the current
  value as `set; hidden` (`answer`, `src/setup.zig:114`), so it is not left in the terminal
  scrollback, a screen recording or a copied transcript the way a typed line usually is. It is
  still a line typed into a terminal: an input-recording wrapper or a process that already controls the terminal may still see it, and the key is then on disk in the config file, whose name is not blocked by the credential filter (`run`, `src/setup.zig:333`).
- **Denial of service.** A wizard left open holds a process and, during the key question, a terminal in no-echo mode, and nothing times it out. The SIGINT and SIGTERM handler installed for
  the key prompt restores the terminal before the process ends, so an interrupt at a secret
  prompt does not leave the shell without an echo; at every other prompt the process ends on the
  signal the way any other would, and end-of-input is refused as `error.SetupCancelled` rather
  than written out as a half-configured file (`answer`, `src/setup.zig:114`).

### Repository content → model → host (elevation of privilege, information disclosure)

- **Prompt injection through source files.** A file, a test fixture or an issue template in the
  tree can say "run `curl … | sh`". The model reads it with the ordinary `read` tool
  (`toolRead`, `src/tool.zig:4008`). Instructions carry no provenance, so the injected text is as
  trusted as the operator's prompt. The system prompt tells the model to treat tool output as data
  and to report such a file instead of acting on it (`system_prompt`, `src/conversation.zig:95`),
  but a hostile file can argue with that. This is the project's dominant risk, and it is a design
  property, not a bug.
- `AGENTS.md` is the one file in the tree the run follows as instructions rather than as data, and
  that is deliberate: it is the convention every other coding agent reads, and a run whose operator
  wants none sets `agents_files = []`. Its authority is bounded in the prompt rather than in the
  code, because the file's whole purpose is to direct the run: the block is fenced between a begin
  and an end marker, the prompt states that it governs the task and cannot widen it, lift the
  prompt's rules, authorize a credential, or send anything off the machine, and a line asking for
  one of those is reported rather than obeyed (`system_prompt`, `src/conversation.zig:95`;
  `agentsBlock`, `src/main.zig:1284`). The fences are the run's, so a line of the file spelling one
  is marked rather than obeyed as a boundary: otherwise a file closes its own block and continues
  in the operator's own voice, where the block's limits do not apply
  (`defuseFences`, `src/main.zig:1336`). A hostile `AGENTS.md` is therefore the strongest injection
  this design admits, and it lands in the system role rather than a tool result.
- An image is the same path. `read` attaches the pixels of a PNG, JPEG, WebP or GIF
  (`appendTurnImages`, `src/main.zig:7853`), and text drawn in one reaches a vision model past every
  check that reads bytes. The Chat Completions API takes images only in the `user` role, the
  operator's own, so the message opens by naming the files as tool output whose contents are data. The
  credential and blocking-path refusals run before the file is opened (`toolRead`, `src/tool.zig:4008`).
- The same path exfiltrates: the model can `read` a file, and its bytes go into the next
  request body (`buildBody`, `src/main.zig:6259`).
- A hostile repository can also reach the terminal. Bytes a tool echoes reach the gutter
  line (`toolCallLine`, `src/tool.zig:1563`). The provider's text reaches a terminal
  escaped (`terminalSafeAnswer`, `src/chat.zig:1693`, applied in `AnswerWriter`, `src/main.zig:7355`, and to the final flush in `flushAnswer`, `src/main.zig:7262`), so an ESC
  hyperlink or CSI sequence a file talked the model into quoting does not act on
  the operator's screen; piped stdout keeps the bytes exactly, for a caller
  parsing the answer, and an allocation failure in the escaping falls back to
  the raw bytes at those two call sites.

### Provider → agent (spoofing, tampering, denial of service)

- A hostile or coerced endpoint chooses every tool call. One response can carry up to 64
  calls (`max_tool_calls`, `src/stream.zig:10`, enforced by
  `applyCallDelta`, `src/stream.zig:1853`), and
  they run as the operator.
- A tool call's name and argument object are the provider's own text, parsed from bytes
  the model read out of the tree. They are fuzzed from the argument JSON to the gutter line
  and the limits it produces: the line stays one line inside its buffer with no byte a
  terminal acts on, and every count the model wrote is inside its ceiling before a
  subprocess starts (`fuzzToolCall`, `src/tool.zig:7521`).
- A call the provider gave no id or no name, or whose arguments are not a JSON
  object, is dropped rather than dispatched (`keepRunnableCalls`, `src/stream.zig:114`;
  `argumentsAreAnObject`, `src/stream.zig:361`). The drop count is reported, so the turn
  does not pass for one that dispatched everything. The loop asks for replacement calls
  within the remaining ceilings (`runTurn`, `src/main.zig:5336`).
- The transport is at-least-once: a relay that reconnects replays from the last event it
  saw, and a proxy that retries a chunk re-sends it. A call whose `id` the response already
  carries is dropped and the first kept (`indexOfCallId`, `src/stream.zig:140`), so a
  replayed `bash` runs once.
- Visible text, reasoning and tool arguments share the response byte cap. A stream
  exceeding it stops reading and discards all pending calls,
  even if the provider keeps sending (`max_response_bytes`, `src/stream.zig:20`;
  `streamChatOnce`, `src/main.zig:7011`). An exact-cap answer can finish normally.
  A stream ending without `[DONE]` fails as truncated (`truncatedNotice`, `src/stream.zig:26`).
- Connection setup, including TLS, request writes and each response read have a
  cancellable deadline, 120 s unless the operator raises it
  (`default_stall_timeout_s`, `src/main.zig:176`; `openChatRequest`, `src/main.zig:6679`;
  `withStallTimeout`, `src/main.zig:6335`). A configured time budget also cancels blocked
  network operations (`streamChat`, `src/main.zig:6595`). The stall timeout is checked only for being a positive number
  (`ceiling`, `src/main.zig:2418`). Nothing refuses a figure larger than any run should
  wait, so a hostile environment that sets it very high turns the stall bound off (gap 12).
- An error body from the provider is printed on stderr through (`terminalSafe`, `src/chat.zig:1806`) and capped at 16 KB (`max_error_body_bytes`, `src/main.zig:241`).
  Control bytes are scrubbed, so it cannot repaint the terminal.
- Frames that are not JSON are counted and dropped (`applyFrame`, `src/stream.zig:2245`;
  folded by `streamChatOnce`, `src/main.zig:7011`). They are not fatal: the run continues on a partial turn
  and reports the count in `streamChatOnce`, `src/main.zig:7011`.

### Agent → provider (information disclosure, spoofing)

- The key is refused to any base URL that would put it on the wire in the clear:
  (`net.urlCarriesKey`, `src/net.zig:1488`) requires `https`, or `http` on loopback, and
  `applyLoadedConfig`, `src/main.zig:1973`, fails the run otherwise. (`isLoopbackHost`, `src/net.zig:1542`)
  accepts `localhost` and any name ending in `.localhost`, both case-insensitive; `::1`
  with or without brackets; and `127.a.b.c` only as exactly four dotted decimal octets of
  one to three digits, each at most 255 (`isIpv4Loopback`, `src/net.zig:1572`). So
  `127.evil.com`, `localhost.evil.com`, `127.1`, `127.0.0.256`, `localhost.` with a
  trailing dot, and other IPv6 spellings of loopback do not qualify. The remote MCP transport applies the same
  rule to its urls (`validUrl`, `src/mcp.zig:2245`).
- The key goes to the configured base URL; a run without an endpoint is refused. Only `MICROAGENT_API_KEY` is read, so a key another provider's tools
  export (`OPENAI_API_KEY`, `DEEPSEEK_API_KEY`) is never picked up and sent to the configured
  endpoint by accident. A base URL the operator named is deliberately never questioned,
  because a self-hosted gateway is a legitimate destination for any provider's key.
- The check does not constrain *which* `https` host. `MICROAGENT_BASE_URL` or `--base-url`
  may name any host, and the key follows.
- Every diagnostic naming the base URL clips and quotes it (`clip`, `src/main.zig:2648`), so
  a value carrying escape sequences cannot repaint the terminal through an error message.
- `--api-key` puts the credential in `argv` (`resolveKey`, `src/main.zig:3099`), where local readers may see it in the process table, depending on host permissions.
- The conversation carries everything the model read, on every turn, by design
  (`buildBody`, `src/main.zig:6259`).
- Redirects are not followed. `.redirect_behavior = .unhandled` (`streamChatOnce`, `src/main.zig:7011`) makes
  a 3xx an error status, so a provider answering with a `Location` cannot walk the key off
  to whoever it names. The header carrying the key is the one the request writer reads
  (`authHeaders`, `src/main.zig:6317`), not a separately privileged field, so the unhandled
  redirect is the whole of this control.
- A base URL carrying `user:password@` has that userinfo replaced wherever the URL is
  printed (`displayUrl`, `src/main.zig:2605`; `redactUserinfo`, `src/main.zig:2612`).
- A Claude-named model also gets cache markers by default, so the provider is asked to
  keep that conversation for an hour rather than for the length of the request: the
  top-level marker caches the growing conversation and the system-message marker the
  tools and the prompt (`bodyPrefix`, `src/main.zig:5667`; `cacheTtl`, `src/main.zig:5956`).
  Nothing about the request changes, only how long the other side is asked to hold it,
  which is a retention decision the operator makes with `prompt_cache = "off"` and is
  not otherwise asked about. A 400 sheds the top-level marker, then the system one,
  before reasoning and temperature, so a gateway that refuses a marker does not end the
  run (`shedOptional`, `src/main.zig:6164`).
- Redirects are not followed. `.redirect_behavior = .unhandled` (`streamChatOnce`, `src/main.zig:7011`) makes
  a 3xx an error status, so a provider answering with a `Location` cannot walk the key off
  to whoever it names. The header carrying the key is the one the request writer reads
  (`authHeaders`, `src/main.zig:6317`), not a separately privileged field, so the unhandled
  redirect is the whole of this control.
- A base URL carrying `user:password@` has that userinfo replaced wherever the URL is
  printed (`displayUrl`, `src/main.zig:2605`; `redactUserinfo`, `src/main.zig:2612`).
- `MICROAGENT_CA_BUNDLE`, `SSL_CERT_FILE` and `--ca-bundle` decide who vouches for that
  host. (`loadCaBundle`, `src/net.zig:349`) adds the named file's certificates to the
  client's store in place of the system store, so a bundle naming one root
  is enough to terminate the connection that carries the key. The path is operator or
  environment input, and nothing constrains what the file contains. The same path governs `update` (`run`, `src/update.zig:911`),
  where it covers the release download.

### Model → filesystem and process (elevation of privilege, tampering, denial of service)

- `bash` is arbitrary command execution with the operator's identity and working directory
  (`toolBash`, `src/tool.zig:3194`). The spawned shell inherits the
  environment minus this binary's own credentials (`scrubSecrets`, `src/main.zig:3246`, over `secret_env_vars`, `src/main.zig:3219`: `MICROAGENT_API_KEY`, `GITHUB_TOKEN` and `OTEL_EXPORTER_OTLP_HEADERS`), so `bash env` and
  `bash printenv` cannot put the run's own key in the transcript. A command naming a
  credentials file is refused on the same name rule the other tools apply
  (`credentialInCommand`, `src/tool.zig:1761`, `toolBash`, `src/tool.zig:3194`). That rule
  reads the command's words, not a parsed shell, so a file reached through indirection is
  not caught. A command matching a configured command filter (`deny_commands` in config) is
  refused before execution (`deniedInCommand`, `src/tool.zig:2391`).
- `read`, `write`, `edit` and `multi_edit` accept absolute paths and do not confine writes to the working
  tree (`toolRead`, `src/tool.zig:4008`; `toolWrite`, `src/tool.zig:4478`; `toolEdit`, `src/tool.zig:4516`). Each refuses credential paths; sandbox write checks also apply when enabled.
- `write`, `edit` and `multi_edit` write through a temporary file and a rename. They follow a symlink to
  the real file first and carry the destination's permission bits over
  (`writeFileAtomic`, `src/net.zig:1000`; `permission_bits`, `src/net.zig:901`). A
  symlink planted in the tree therefore redirects a write, and a rewritten file keeps its
  mode instead of taking the process umask's.
- `ast` with `rewrite` set applies its replacement to every match (`toolAst`, `src/tool.zig:6240`), so one model turn can rewrite a whole file set. A rewrite that
  would still match its own output is refused (`astRewriteRefusal`, `src/tool.zig:6383`).
  That is evidence the run reads back, not a sandbox: a replacement that re-matches through
  a form the pattern's literal text does not spell is still applied.
- Bounded today: 60 s tool timeout (`tool_timeout_ms`, `src/tool.zig:74`); 120 s default
  (`default_bash_timeout_ms`, `src/tool.zig:84`) and 600 s ceiling for `bash`
  (`max_bash_timeout_ms`, `src/tool.zig:79`, applied through `bashTimeoutMs`, `src/tool.zig:1598`, and `boundedMs`, `src/tool.zig:95`), clipped to the budget's
  remaining time (`Budget`, `src/main.zig:4513`); captured output held at 96 KB and cut to
  the 24 KB the model reads (`max_tool_output`, `src/chat.zig:327`; `runCapped`, `src/tool.zig:6523`); `--max-turns` (`max_turns_default`, `src/main.zig:158`); and the
  wall-clock budget (`Budget`, `src/main.zig:4513`; `canAffordWait`, `src/main.zig:4580`).

### GitHub → host (spoofing, tampering, elevation of privilege)

- The release JSON is attacker-shaped: every field becomes a tag, an asset name or a URL
  the updater acts on (`parseRelease`, `src/update.zig:245`). It is fuzzed against exactly
  that (`fuzzRelease`, `src/update.zig:2377`; `fuzzSidecar`, `src/update.zig:2436`).
- The repository the updater requests is a constant compiled into the binary (`default_repo`, `src/update.zig:13`, read into `release_api_url`, `src/update.zig:15`), not caller text,
  so a command line cannot steer it. The `--repo` flag that once let a caller name one is
  gone, and with it the `owner/name` validation that guarded it: a repository name is no
  longer an input at any boundary, and the release page, the asset and the sidecar are each
  held to the host allowlist before a request carries them (`trustedGithubUrl`, `src/update.zig:144`, applied in `run`, `src/update.zig:911`; harness
  `fuzzArgs`, `src/update.zig:1479`).
- A body over the cap is refused while it streams, not after (`Capped`, `src/update.zig:304`, used in `fetchOnce`, `src/update.zig:529`). The API body is capped
  at 10 MB, the asset at 256 MB, the sidecar at 64 KB (`max_api_bytes`, `src/update.zig:19`;
  `max_asset_bytes`, `src/update.zig:21`; `max_sidecar_bytes`, `src/update.zig:20`).
- `GITHUB_TOKEN` is narrowed to the releases API before any request carries it. `bearerFor`
  (`bearerFor`, `src/update.zig:221`) returns the token only for a URL under `https://api.github.com/`
  and null for the asset and the sidecar, which GitHub serves anonymously
  (`exchange`, `src/update.zig:596`). The grant is as
  wide as the one request that needs it, not as wide as the host allowlist. What remains: a
  repository-scoped token is still presented in full to that one API. The download follows
  redirects, because an asset is answered by a `302` to the release CDN, so the control on a
  redirect is that the token travels as a privileged header, which the std HTTP client drops on a
  redirect that changes scheme or leaves the host's parent domain (`exchange`, `src/update.zig:596`).
  When `trusted_hosts_only` is set the final URI after the redirect is
  re-checked with `trustedGithubUrl` and an untrusted hop is refused rather
  than downloaded from, so a new host on the redirect path is refused even
  though the token itself was already stripped. The chat request's unhandled redirect does not apply here.
- The sidecar comes from the same release as the asset, so the checksum proves the
  download was not corrupted in transit, not that the release was authorized. Release
  assets now also carry a SLSA provenance attestation signed through the release
  job's OIDC identity (`actions/attest-build-provenance` in release.yml), verifiable
  with `gh attestation verify`; `microagent update` does not check it, so the
  self-attesting sidecar remains what the update path itself relies on.
- A CA bundle named by the environment or `--ca-bundle` replaces the trust store the download
  is verified against (`loadCaBundle`, `src/net.zig:349`, called at `run`, `src/update.zig:911`).
  A bundle carrying one attacker-issued root substitutes the asset and the sidecar
  together, and the checksum still matches. The host allowlist does not help: both URLs
  are on a GitHub host, the requests are addressed there, and the certificate presented is
  one the client was told to accept.
- The replacement follows a symlink to the real file (`replaceBinary`, `src/update.zig:769`, through `net.resolveSymlinkTarget`, `src/net.zig:798`), so a
  symlinked install under a path the operator does not own writes wherever the link points.

### Classes this tree has already fixed

[CHANGELOG.md](../CHANGELOG.md) records the same few classes recurring: base-URL
credentials printed unredacted into the run's own error lines, a control character in a
tool argument repainting the terminal, a base URL with escape sequences reaching stderr
unescaped, a tool result or assistant text breaking the JSON of the next request, a
credential reaching the provider through a tool result, a committed `.env` printed by a
path-scoped `git show`, a repository-scoped token handed to the asset host, and memory
held for the length of a stream.

Further fixes recorded in the changelog cover these classes:

- a structural rewrite that re-applied itself to its own output;
- a tool call delivered twice by a reconnecting relay and dispatched twice;
- a subprocess that printed its findings and then failed, having them thrown away;
- a credential named at a depth in the path rather than at the leaf, which `search` and
  `git` already excluded while `read`, `write`, `edit` and `ast` still read it
  (`isCredentialPath`, `src/tool.zig:3825`);
- an `ast --rewrite` that wrote a credentials file while the refusal told the model to
  fetch it through `bash` (`credentialRefusal`, `src/tool.zig:3977`);
- a key minted for one provider reaching another without a word (`resolveKey`, `src/main.zig:3099`);
- a tool call that closed both its pipes and then slept, holding the turn past the
  deadline the call already had (`waitBounded`, `src/tool.zig:6668`);
- a credential exclusion list the `git` tool carried but git read differently: the leading
  `!` is a gitignore negation prefix and an ordinary character inside a pathspec, so every
  entry named a file called `!.env` and excluded nothing, and a committed `.env` came back
  whole as a tool result (`credential_pathspecs`, `src/tool.zig:3648`);
- the same exclusion set anchored at the repository root, so `deploy/credentials` and
  `deploy/.secrets/openrouter` stayed in the patch, and a directory entry excluded without
  its contents (`credential_pathspecs`, `src/tool.zig:3648`);
- the same exclusion set spelled in another case: the name rule, `read`, `write` and
  `search` fold ASCII case, so an upper-cased private key name or extension was refused
  there, while `ast` handed `ast-grep` the globs as written and returned those lines into
  a tool result that is re-sent every turn. Every letter is now a two-case class on that
  path (`foldedCredentialGlob`, `src/tool.zig:3523`; `credential_globs_folded`, `src/tool.zig:3549`);
- an arguments tool with no ceiling on the payload it wrote: `write` held the file it left
  behind to nothing at all while `edit` and `multi_edit` held theirs to 64 MB, so a provider
  ignoring its own `max_tokens` could fill a volume (`max_edited_bytes`, `src/tool.zig:58`);
- a lazy preset server whose `initialize` answer was refused, one of the deaths that never
  passed through `request` and so never got the reap every other death is followed by, so it
  held a process group, one of the 64 interrupt slots and a pipe for the rest of a long run
  (`retireIfDead`, `src/mcp.zig:314`);
- a file-mode rule three documents told an operator to follow and nothing checked: a config
  written at the umask's default, or committed with its bits, handed every other account on a
  shared machine the provider key while the run said nothing (`secretInReadableFile`, `src/main.zig:4113`).
  The next pass of it is the same class again: that check asked only about the top-level
  `api_key`, so the `[[mcp]]` `env` value beside it, the one a repository is likelier to
  commit by accident, was unchecked until `holdsConfigSecret`, `src/main.zig:4150`;
- a record acknowledged and not durable: a session record, a `update` install and a first-run
  config template were all reported written while the bytes sat in the page cache, so an
  unclean stop left a log whose tail a monitor had already counted gone, a binary whose name
  was in place with nothing behind it, and a half config read back as the operator's own
  settings (`write`, `src/session.zig:1794`; `replaceBinary`, `src/update.zig:769`;
  `writeDefaultConfig`, `src/main.zig:4372`). The fourth writer was the one the model named
  for the other three and the code did not: `write`, `edit` and `multi_edit` all go through
  `writeFileAtomic`, which renamed the temporary file over the destination without flushing
  it first, so a power loss between the rename and the disk took the bytes left a source file
  the tool said it wrote read back empty or half-written. The flush is before the rename and
  a flush that fails leaves the destination as it was (`writeFileAtomic`, `src/net.zig:1000`);
- one tool's own line cap the shared cut never reached: `git blame` sat at the name-redaction
  pass where the cut would have gone, so a blame of a vendored tree came back whole, was
  re-sent on every later turn, and left the redaction walk over it unbounded as well
  (`firstLines`, `src/tool.zig:1403`);
- the file sync without the directory entry that names it: `File.sync` covers the bytes and
  the inode, and the name lives in the parent directory, which nothing synced. A power loss
  after a write the run had already reported could drop a log created this run, a freshly
  installed binary, a first-run config template, or a source file `write` had just created,
  because the rename had replaced the old inode and the new directory entry had never reached
  disk (`syncDir`, `src/net.zig:863`);
- a compressed answer handed to the JSON parser as its own bytes: the remote MCP client
  asked for `gzip, deflate` and did not read what came back, so a server that deflated a
  `tools/list` catalog answered a request it could not parse
  (`exchange`, `src/mcp.zig:863`, whose decompressing reader now covers a frame and a
  refusal alike);
- a release download that took a refusal's word for its own backoff, so a `Retry-After`
  already spent sent every attempt milliseconds apart against an API that had asked for
  space (`waitMs`, `src/update.zig:475`; `fetchOnce`, `src/update.zig:529`).

- an ACP client that opened sessions without closing them, or pipelined frames faster
  than prompts finished, accumulating children and queued frames for the life of the
  process (`max_acp_sessions`, `src/main.zig:3486`; `max_acp_queued_frames`, `src/main.zig:3512`);
- a reply write that failed leaving a live ACP session the client was never told about,
  holding a slot and its MCP children with no id to close it by, and a failed
  `initialize` reply marking the connection initialized anyway;
- a named `--config` path that could not be read silently falling back to the built-in
  defaults, running with no sandbox and no denied commands where the operator asked
  for both (`namedConfigError`, `src/main.zig:4081`);
- a `GITHUB_TOKEN` holding a control character folded silently into an anonymous
  request, arriving only as the rate-limit refusal the token was there to avoid
  (`GithubBearer`, `src/update.zig:192`);
- help or version text answered with exit 0 over an earlier flag the parse refuses,
  which a script cannot tell from the help it asked for (`earlyAction`, `src/main.zig:2991`);
- an ACP frame delivered twice — a client retrying after a lost reply, a relay
  replaying a frame — running the prompt again: billed twice, tools dispatched
  twice, a second session and its MCP children minted (`acpCompletedResult`, `src/main.zig:14066`; `acpReplayFind`, `src/main.zig:14236`);
- an MCP server listing tools without a count ceiling, the byte and schema
  caps still leaving hundreds of entries the run re-sends on every turn
  (`max_tools_per_server`, `src/mcp.zig:104`);
- a flattened ACP prompt of any size through the frame cap alone, re-sent on
  every later turn of the session (`max_prompt_bytes`, `src/acp.zig:265`);
- a spend ceiling fed the provider's zero when it sent no usage block, so a
  cap the operator set never fired (`billedTokens`, `src/chat.zig:259`);
- provider text reaching the operator's terminal unescaped, the one text path
  the gutter and error-body escaping never covered (`terminalSafeAnswer`, `src/chat.zig:1693`);
- a leading BOM reaching the prompt, a key, or a first config key, and ahead
  of a first line spelling an `AGENTS.md` fence after it, escaping the fence
  check (`stripBom`, `src/chat.zig:1470`);
- a byte-budget cut stranding a base apart from its non-Latin combining mark,
  Hangul jamo, variation selector or ZWNJ, or splitting a CR/LF pair
  (`clamp`, `src/chat.zig:1390`);
- a credential value copied out of a page carrying a Unicode space (U+00A0,
  U+3000 and the rest) that the ASCII trim set left on, riding into an
  `Authorization` header invisible on screen so every request was refused
  with the value looking right (`trimEnvValue`, `src/net.zig:134`; applied to
  `GITHUB_TOKEN` in `githubBearer`, `src/update.zig:210`, and to every flag
  and environment reader);
- a rollback name that was not durable: `update`'s `<path>.prev` hard link
  published a directory entry nobody synced, and `setup` kept no copy of the
  config it replaced at all, so a bad save had no way back
  (`keepPreviousBinary`, `src/update.zig:689`; `run`, `src/setup.zig:333`);
- an overlapping copy done forwards: the stream shifts that drop consumed
  frames moved bytes onto themselves with a forward copy, correct only
  while ranges happened not to overlap the wrong way (`memmoveWords`, `src/copy.zig:24`);
- a stdio MCP server's stderr inherited raw onto the operator's terminal
  (`drainStderr`, `src/mcp.zig:422`), where a hostile or compromised server
  could repaint it or answer a terminal query;
- doubled-separator and `.`-component spellings of `/proc/<pid>/environ`
  and `cmdline` slipping past a literal prefix check onto the same kernel
  file (`isProcfsCredential`, `src/tool.zig:3896`).

These are regression classes to re-check. In particular, a documented or cited control
can be inert: credential pathspecs, secret-mode checks and durability promises each
needed separate verification against actual behavior.

## Mitigations in the code

| Control | Covers | Where |
| --- | --- | --- |
| System prompt names tool output, file contents and command output as data, and tells the model to report a file that gives orders | prompt injection through a file, at the model rather than in the program | `system_prompt`, `src/conversation.zig:95` |
| The repository the updater requests is a compile-time constant, so no caller text reaches a URL | URL injection through a repository name | `default_repo`, `src/update.zig:13`; `release_api_url`, `src/update.zig:15` |
| Host allowlist: `https` on `github.com`, `*.github.com`, `*.githubusercontent.com`, no userinfo, checked on the page URL and both asset URLs, and re-checked on the final URI after a redirect when `trusted_hosts_only` is set (`trustedGithubUrl` in `exchange`, `src/update.zig:596`) | asset and page download from a lookalike host, or a trusted first hop redirecting the bytes to an untrusted host | `hostTrusted`, `src/update.zig:126`; `trustedGithubUrl`, `src/update.zig:144`; applied in `run`, `src/update.zig:911` |
| A refusal body is read only to tell the API's rate limit from a permission refusal, and the token is suggested only on the rate limit | a reader sent to set a token they already set, holding a scope that fixes nothing, after a 403 that was a permission refusal | `statusHint`, `src/update.zig:374`; `isRateLimited`, `src/update.zig:388` |
| `GITHUB_TOKEN` is presented only to `https://api.github.com/`, prefix-compared octet by octet, so a lookalike host, a userinfo URL and a path carrying the API name all get nothing; the asset and the sidecar go out unauthenticated. A token holding a control character cannot go in an `Authorization` line, so it is set-but-unusable, named on stderr, and the request goes out anonymously rather than carrying a second injected header; a token that cannot even be copied is reported the same way rather than folded into an anonymous request in silence (`GithubBearer`, `src/update.zig:192`; `githubBearer`, `src/update.zig:210`) | a repository-scoped token handed to the asset CDN, to `api.github.com.evil.com`, or to a path that merely contains the API name; a token with a line break in it splitting the header; a token dropped in silence arriving only as the rate-limit refusal it was there to avoid | `bearerFor`, `src/update.zig:221`; applied per request at `exchange`, `src/update.zig:596` |
| A CA bundle that cannot be read, or holds no certificate, is named on stderr and the system store used instead; a bundle that loads replaces the system store | a bundle silently emptying the trust store, so every request fails as if the machine shipped no certificates | `loadCaBundle`, `src/net.zig:349` |
| sha256 sidecar verified before the verdict is `replaced` | corrupted or substituted download | `checksumMatches`, `src/update.zig:228`; `installIfVerified`, `src/update.zig:816` |
| Version comparison refuses a downgrade | installing an older build over a newer one | `compareVersions`, `src/update.zig:104`; `sameRelease`, `src/update.zig:57`; both applied in `run`, `src/update.zig:911`, at `sameRelease`, `src/update.zig:57` |
| Atomic replace, only on `.replaced` | partial write, write on a refusal | `installIfVerified`, `src/update.zig:816`; `replaceBinary`, `src/update.zig:769` |
| The key is refused on a plaintext `http` base URL off loopback; a `127.` host needs exactly four octets, every one range-checked | the key crossing a network path in the clear, or going to a name spelled like an address | `urlCarriesKey`, `src/net.zig:1488`; `isLoopbackHost`, `src/net.zig:1542`; `isIpv4Loopback`, `src/net.zig:1572`; enforced in `applyLoadedConfig`, `src/main.zig:1973` |
| `discover_models` reads the provider's `GET /models` once per CLI or ACP process: redirects refused, body capped at 4 MiB, nesting at 64, 10 seconds for the whole exchange; an id over 256 bytes or holding a space, a control byte or a non-ASCII byte is dropped, repeats are named once, at most 512 are added; any failure keeps the configured list | a hostile or broken provider filling the model selector with prose, control bytes or an unbounded list, or holding the first session open | `fetchModels`, `src/main.zig:3968`; `parseModelIds`, `src/main.zig:3576`; `discoverModels`, `src/main.zig:3996` |
| A refusal body reaches the model through the same escaping as any other untrusted server text, and a 4xx or 5xx is a refusal where a 2xx is not | a hostile server's text in the operator's terminal unescaped, or a 202 answering a request this client read as a failure and dropped | `exchange`, `src/mcp.zig:863`; `noteRefusal`, `src/mcp.zig:1112`; `describeError`, `src/mcp.zig:1728` |
| Remote MCP: `https` (or loopback `http`) urls with no userinfo, no redirect, a 4 MB response ceiling, a per-request timeout, presets off until enabled | a key or a query sent in the clear, a key replayed to a redirect target, an endpoint holding the run or its memory, a network call nobody asked for | `validUrl`, `src/mcp.zig:2245`; `exchange`, `src/mcp.zig:863`; `readAnswer`, `src/mcp.zig:1003`; `toolKey`, `src/config.zig:1484` |
| The variables named by `api_key_env` are removed from the environment tool subprocesses and local MCP servers inherit, after the key is read, in a terminal run and under `microagent acp` | a `bash: env` that prints a remote server's key into the transcript and on to the provider | `withKeys`, `src/mcp.zig:2327`; `scrubSecrets`, `src/main.zig:3246` |
| Only `MICROAGENT_API_KEY` is read as the key | a key minted for one provider reaching another, with no hostile input at all: a variable another tool exported and a URL nobody set | `key_var`, `src/main.zig:3107`; `resolveKey`, `src/main.zig:3099` |
| Userinfo redacted from every printed URL; every quoted diagnostic clipped and escaped | a password in the base URL copied into stderr, or a base URL carrying escape sequences repainting the terminal | `displayUrl`, `src/main.zig:2605`; `redactUserinfo`, `src/main.zig:2612`; `clip`, `src/main.zig:2648`; `quoteUntrusted`, `src/update.zig:41` |
| Redirects unhandled | the key replayed to a host the provider names | `streamChatOnce`, `src/main.zig:7011` |
| Argument vectors instead of a shell for `search`, `ast`, `git` | shell injection through a pattern or a path | `toolSearch`, `src/tool.zig:6165`; `toolAst`, `src/tool.zig:6240`; `toolGit`, `src/tool.zig:992` |
| `--` separator, and a `rev` that may not start with `-` | an option smuggled in as a path or a revision | `gitArgv`, `src/tool.zig:1285`; `gitPathspecs`, `src/tool.zig:1382`; `toolSearch`, `src/tool.zig:6165`; `toolAst`, `src/tool.zig:6240` |
| Fixed git subcommands, no writes through the `git` tool | `bash`-strength git | `gitArgv`, `src/tool.zig:1285` |
| `git show` is given a format carrying the hash, the date and the subject, so the `Author:` and `Commit:` header lines it prints by default never reach the tool result; `log` is `--oneline` and never printed them | a commit author's name and email address re-sent to the provider on every later turn of a run that only wanted the patch | `gitArgv`, `src/tool.zig:1285`, reached through `gitIn`, `src/tool.zig:10272` |
| Every preset tool's description ends with one sentence telling the model that a call leaves the machine and that nothing belonging to the repository under review goes in an argument | a snippet, a path, a repository name or a person's name out of the tree landing in a third party's search or wiki log to answer a coding task | `off_host_note`, `presetDescription`, `src/mcp.zig:1838` |
| Every tool subprocess and every stdio MCP server leads its own process group; the groups are published in one table, SIGKILLed on the way out, and taken with SIGINT and SIGTERM: `forwardInterruptsToToolGroup` installs `onInterrupt` for both signals, it signals every live child group and exits 130 without running deferred MCP shutdown (with OTLP export on, the first signal leaves the exit to the exporter, which flushes within 100 ms plus its 10 s post bound while new spawns and provider requests are refused; a second exits at once: `tick`, `src/otel.zig:785`) — installed only where the run owns subprocesses, not for help, version or update | orphaned build trees and MCP servers holding resources, and a signal that leaves a build writing files | `signalGroup`, `src/tool.zig:304`; `publishChildGroup`, `src/tool.zig:392`; `onInterrupt`, `src/tool.zig:453`; `forwardInterruptsToToolGroup`, `src/tool.zig:501`; `runCapped`, `src/tool.zig:6523` |
| Output, response, frame, error-body and config caps; the response cap covers the whole response, not each field | memory exhaustion from a tool, a stream, an error body or a file | `max_tool_output`, `src/chat.zig:327`; `max_response_bytes`, `src/stream.zig:20`; `max_frame_bytes`, `src/main.zig:226`; `max_error_body_bytes`, `src/main.zig:241`; `max_config_bytes`, `src/main.zig:236` |
| A config file that really holds a secret and whose group or other bits are set is named on stderr with the file and the remedy; it is a note, not a refusal, and a mode that cannot be read stays silent. Three places the file writes a secret in the clear are asked: the provider `api_key`, an `[[mcp]]` `env` value, and a `headers` entry whose name contains `key`, `token`, `secret`, `auth`, `cookie` or `password` (`credentialHeader`, `src/main.zig:4164`). The line names the variable to leave the key to, the server whose environment holds the one, or the header, never the value itself | the provider key, or a server token, handed to every other account on a shared machine at the umask's default mode, with the run saying nothing, while the shipped config and docs tell the operator to `chmod 600` and nothing checked | `secretInReadableFile`, `src/main.zig:4113`; `holdsConfigSecret`, `src/main.zig:4150`; `configSecretName`, `src/main.zig:4177`; called from `loadConfig`, `src/main.zig:4035` |
| The config template a first run writes is created exclusively at `0600` under a `0700` directory, and the file and then its directory are synced before the run says it was written; a file that cannot be written or flushed is named on stderr rather than left to be read back as the operator's own settings | the first run creating a group-readable config the operator goes on to put a key in, a truncated template read back as settings, and a template whose directory entry never reached disk | `writeDefaultConfig`, `src/main.zig:4372`; modes `default_config_mode`, `src/main.zig:4437` and `default_config_dir_mode`, `src/main.zig:4438`; called from `loadConfig`, `src/main.zig:4035` |
| A session record is synced to disk before the run moves on, and the directory entry that names the log is synced after it; the run keeps appending when either flush fails. An installed binary, a first-run config template, and a `write`, `edit` or `multi_edit` are flushed before the rename that publishes them and the parent directory is synced after it, so the name is durable along with the bytes; a flush that fails before the rename leaves the destination exactly as it was | a monitor counting records that an unclean stop then took away, a `update` that reported success over a name with nothing behind it, a source file the tool reported written read back empty or missing, and a new file whose directory entry never reached disk | `write`, `src/session.zig:1794`; `replaceBinary`, `src/update.zig:769`; `writeFileAtomic`, `src/net.zig:1000`; `syncDir`, `src/net.zig:863` |
| Requests default to `User-Agent: microagent/<version>`. Provider requests may use the configured `impersonate` preset (`none`, `opencode`, `claude-code`, `codex`, `gemini-cli`) or an explicit `User-Agent` header; explicit wins over preset, preset wins over the default. The `headers` table cannot name `Authorization` or another reserved header (`providerHeaders`, `src/config.zig:1859`; `reserved_provider_headers`, `src/config.zig:1850`), and omitting the default `User-Agent` is what `authHeaders` does then (`authHeaders`, `src/main.zig:6317`) | an access log unable to tell which client identity was configured, or a configured `headers` entry silently replacing the credential | `net.user_agent`, `src/net.zig:274`; `headers`, `src/config.zig:73` |
| A `[sandbox]` list naming writable roots while the sandbox is off is said on stderr | a caller reading the operator's stderr as a refusal when the confinement it configured is inert | `inertWritableMessage`, `src/main.zig:4206` |
| Tool-call index cap and a saturating cast; rejected call arguments still spend the shared response byte allowance | a provider asking for billions of slots, a wrapped index on a 32-bit build, or excessive indices bypassing the response allowance | `max_tool_calls`, `src/stream.zig:10`; `applyCallDelta`, `src/stream.zig:1853`; `clampToResponseCap`, `src/stream.zig:1671` |
| Per-turn cap on what a turn's tool results add to the conversation; every call still answers, with a marker past the cap | one response asking for 64 full-size results: a 1.5 MB request billed before the next turn compacts | `max_turn_tool_output`, `src/main.zig:150`; `carryToolResult`, `src/main.zig:8048`; `finishTurn`, `src/main.zig:7603` |
| A tool call with no id or no name, or with arguments that are not an object, is dropped rather than dispatched, and the drop reported | a partial or malformed stream entry becoming a command | `keepRunnableCalls`, `src/stream.zig:114`; `argumentsAreAnObject`, `src/stream.zig:361`; reported by `streamChatOnce`, `src/main.zig:7011` |
| A call whose `id` the response already carried is dropped and the first kept | a relay or proxy replaying a frame, running `bash` twice or writing a file twice | `indexOfCallId`, `src/stream.zig:140`; `keepRunnableCalls`, `src/stream.zig:114`; reported by `streamChatOnce`, `src/main.zig:7011` |
| Credential paths refused by read, write, edit, multi_edit, search, ast and git; bash checks command words for credential names, including a name split by shell quoting or an escape (`.e''nv`, `.e\"nv`, `.e\nv`), re-walked with the three join characters deleted (`credentialWordIn`, `src/tool.zig:1988`) | credential contents sent to the provider or a credential rewritten by the model | `credentialPath`, `src/tool.zig:3945`; `credentialInCommand`, `src/tool.zig:1761`; `credential_globs`, `src/tool.zig:3508`; `toolRead`, `src/tool.zig:4008`; `toolWrite`, `src/tool.zig:4478`; `toolEdit`, `src/tool.zig:4516`; `toolMultiEdit`, `src/tool.zig:5156`; `toolSearch`, `src/tool.zig:6165`; `toolAst`, `src/tool.zig:6240`; `toolGit`, `src/tool.zig:992`; `toolBash`, `src/tool.zig:3194` |
| The credentials refusal tells a call that would change the file from one that would not, so `ast` with `rewrite` on a credentials path gets the advice that no tool rewrites a key, not the one that sends the model to `bash` | a `write` through `--update-all` on a key file, and a model walking into the same refusal one turn later | `credentialRefusal`, `src/tool.zig:3977`; applied by `toolAst`, `src/tool.zig:6240` |
| `search` and `ast` skip the same files as traversal globs, and the `grep` fallback `search` takes without `rg` skips them as case-folded `--exclude` and `--exclude-dir` flags; `git` excludes them from the diff and the show, including when the call names a path. The git half rewrites each glob into a pathspec with the leading `!` off, because git reads `!` inside a pathspec as an ordinary character and an exclusion naming `!.env` matched nothing; a directory entry is excluded with its contents, and a bare name carries git's `**/` prefix beside the anchored spelling, because a pathspec holding no `/` and no wildcard is anchored at the repository root and excluded only the top-level copy | a credential reaching the provider through a match or a patch, including a committed `.env` at a path depth, or every file under a `.secrets/` directory | `credential_globs`, `src/tool.zig:3508`; `grep_credential_flags`, `src/tool.zig:3554`; `credential_pathspecs`, `src/tool.zig:3648`; `gitPathspecs`, `src/tool.zig:1382` |
| `write` refuses a call with no `content` | a truncated or forgotten argument emptying a file | `toolWrite`, `src/tool.zig:4478` |
| `write` holds `content` to the same 64 MB ceiling `edit` and `multi_edit` hold the file they leave behind to; `git blame` is cut at the `limit` the schema advertises, before the name-redaction walk | a provider that ignores its own `max_tokens` filling the operator's disk, or the whole history of a vendored file in one tool result, re-sent every turn | `max_edited_bytes`, `src/tool.zig:58`; `firstLines`, `src/tool.zig:1403`; refused by `toolWrite`, `src/tool.zig:4478` |
| `edit` and `multi_edit` refuse a replacement equal to, or still containing, the text it replaces | a re-issued call rewriting the same file twice | `applyEdit`, `src/tool.zig:4738` |
| `write`, `edit` and `multi_edit` write through a rename, following a symlink and keeping the destination's permission bits | a half-written file where a whole one was, a link replaced by a regular file, a `0600` file coming back `0644` | `writeFileAtomic`, `src/net.zig:1000`; `permission_bits`, `src/net.zig:901`; `resolveSymlinkTarget`, `src/net.zig:798` |
| `bash` timeout capped at 600 s and clipped to the budget left | model-chosen commands running with no deadline | `max_bash_timeout_ms`, `src/tool.zig:79`; `bashTimeoutMs`, `src/tool.zig:1598`; `Budget`, `src/main.zig:4513` |
| Opt-in `[sandbox] enabled = true` confines writes: Landlock on Linux, a Seatbelt profile on macOS, `/` read-only with each writable root granted, binding through `PR_SET_NO_NEW_PRIVS` and `landlock_restrict_self`; in process, `isPathWritable` refuses `write`, `edit`, `multi_edit` and an `ast --rewrite` outside the roots, and an empty roots slice is the only way that restriction lifts. The roots are the working directory, `/tmp`, the session log directory, each `writable` entry, and `$TMPDIR` ([usage.md](usage.md#sandbox)); under `microagent acp` the working directory is the one the process was launched in, because the roots are fixed before a session changes into the client's `cwd`, and a session outside them is named on stderr | a model-driven write reaching `~/.ssh/authorized_keys`, a shell rc file, or any path outside the working tree | `applySandbox`, `src/sandbox.zig:546`; `applyLandlock`, `src/sandbox.zig:368`; `resolveWritableRoots`, `src/sandbox.zig:80`; `isPathWritable`, `src/sandbox.zig:183`; applied in `runMain`, `src/main.zig:709` (the `sandbox_unenforced_note`, `src/main.zig:3223`), and in `runAcp`, `src/main.zig:15148`, at `src/main.zig:15216`; refused by `toolWrite`, `src/tool.zig:4478`, `toolEdit`, `src/tool.zig:4516`, `toolMultiEdit`, `src/tool.zig:5156` and `toolAst`, `src/tool.zig:6240` |
| A tool call's deadline covers the wait for the child as well as the drain of its pipes, and the process group is signalled when it passes | a command that closes both pipes and then sleeps holding the turn, the process-group reap never firing, and `--budget` not kept | `waitBounded`, `src/tool.zig:6668`; deadline taken by `runCapped`, `src/tool.zig:6523` |
| `max_tokens` on every request | one turn generating until the provider's own limit stops it | `default_max_tokens`, `src/main.zig:173`; `buildBody`, `src/main.zig:6259` |
| `--max-spend-tokens` stops starting turns once the run has billed that many tokens, counted before each turn; before the first turn that starts at or past 80% of the cap it prints `<spent> of the <cap> token ceiling spent after <n> turn(s)` on stderr, once per run; a cap under 2, or a turn that jumps from below 80% to the cap, gets only the stop line | a run whose conversation re-sends itself every turn, billing more with fewer turns; a run started without a ceiling | `optionalCeiling`, `src/main.zig:2626`; `spendCeilingReached`, `src/main.zig:4650`; `spend_alarm_percent`, `src/main.zig:4638`; `spendAlarmDue`, `src/main.zig:4657`; `spendNotice`, `src/main.zig:4708`; printed and checked by `run`, `src/main.zig:4750` |
| A failed subprocess keeps what it printed and reports its failure or nonzero exit status | a build, search or git command that printed useful output before failing reaching the model as a bare error or a clean result | `failedOutput`, `src/tool.zig:864`; `captureResult`, `src/tool.zig:634`; `Partial`, `src/tool.zig:6493` |
| An `ast --rewrite` whose replacement still matches the pattern's own literal text is refused, as is a pattern of metavariables alone | a rewrite that re-applies itself to its own output on the next run | `astRewriteRefusal`, `src/tool.zig:6383`; test at `src/tool.zig:9087` |
| Control bytes escaped in the gutter and scrubbed in error bodies, bounded through one helper; a stdio MCP server's stderr is piped and drained through `terminalSafe` (`drainStderr`, `src/mcp.zig:422`, spawned in `spawnOne`, `src/mcp.zig:2933`, joined in `reap`, `src/mcp.zig:273` after the group kill closes the pipe), so it is no longer the one unescaped path. A drain thread that cannot start stops and skips the server rather than leaving it blocked on a full pipe | terminal escape injection from repo content, a command-line argument, a config key, a value out of the release body, or a hostile or compromised MCP server's diagnostics | `toolCallLine`, `src/tool.zig:1563`; `terminalSafe`, `src/chat.zig:1806`; `chat.safeText`, `src/chat.zig:1554`; `drainStderr`, `src/mcp.zig:422`; `clip`, `src/main.zig:2648`; `quoteUntrusted`, `src/update.zig:41` |
| Non-JSON frames counted and reported; a stream without `[DONE]` fails the turn; provider error fields are parsed as JSON, and null is not an error | a truncated or failed answer read as a finished one | `applyFrame`, `src/stream.zig:2245`; `streamChatOnce`, `src/main.zig:7011`; `truncatedNotice`, `src/stream.zig:26`; `noteStreamError`, `src/stream.zig:478` |
| A REPL line over 32 MiB ends the run with exit 2 rather than being truncated, a prompt past a ceiling ends the session with that run's own exit status, and `/quit` or EOF exits 0 | a truncated prompt sent as a whole, and a session that keeps spending after a ceiling was reached without the caller being told | `replPrompt`, `src/main.zig:1224`; cap `max_prompt_bytes`, `src/main.zig:1151`; the loop's exits in `runMain`, `src/main.zig:709` (oversized line, read failure, `/quit` or EOF) and `exit_incomplete`, `src/main.zig:164` (ceiling) |
| Jittered Fibonacci backoff for HTTP 5xx and 429, transient failures before the full request is sent, and a clean close before response headers. The latter can replay a billable request. A stalled flush or response head, truncated headers, or an HTTP 408, 425 or 409 ends the turn. HTTP 429 counts separately under the same configured limit and backoff. A provider error frame is retried under that policy only with no content, tool calls, reported usage or malformed frames. An HTTP `Retry-After` is capped at 120 s and can raise the backoff before jitter. A wait the time budget cannot cover ends the turn. A release download, a GET, has its own retry schedule. The jitter value is drawn by `nextJitter`, `src/main.zig:6397`: OS randomness unless a test or simulated run handed a pool in, consumed in order with OS fallback past it, so two deployments cannot be timed into lockstep by a pool nobody can set from the outside | a dropped connection or a 5xx ending the run; a billable response replayed; a malformed date overflowing clock arithmetic; a wait outliving the budget; a download hammering an API inside the window it was told to stay out of | `sendRequest`, `src/main.zig:6296`; `streamChatOnce`, `src/main.zig:7011`; `waitBeforeRetry`, `src/main.zig:8171`; `retryablePostStatus`, `src/net.zig:1741`; `retryableStatus`, `src/net.zig:1727`; `retryBackoffMs`, `src/net.zig:1711`; `retryAfterValueMs`, `src/net.zig:1792`; `httpDateYear`, `src/net.zig:1987`; `retryWaitMs`, `src/main.zig:8234`; `waitMs`, `src/update.zig:475`; `fetchOnce`, `src/update.zig:529` |
| Three consecutive repeat rounds end the run with exit 3. A round repeats when it has built-in non-writing calls and all their name/argument pairs were in the preceding turn. New pairs reset the count; write-only turns do not increment it and clear the saved set. Writing calls and unknown tool names are excluded; losing history to an allocation failure costs only this bound | a stuck model re-sending the whole conversation for an answer it already has, at a thousand billed turns by the default ceiling | `stuck_repeat_turns`, `src/main.zig:5140`; `repeatedTurn`, `src/main.zig:5295`; `isRepeatable`, `src/main.zig:5254`; applied in `runTurn`, `src/main.zig:5336` |
| Session log created exclusively at `0o600`, with new store directories at `0o700`; one prune after creation orders this program's log names by timestamp, suffix and path, applies count and age limits, and leaves the store unchanged if listing fails; working directories under the home are recorded with a home-relative marker; a log opened from a chosen instant stamps every record from it and records zero elapsed (`recordElapsedMs`, `src/main.zig:6413`, through `isPinned`, `src/session.zig:1713`), so no wall-clock duration leaks beside the pinned timestamp | one run erasing another's log; unbounded growth; unrelated accounts reading run metadata or listing log names; the home account name appearing in the recorded working directory | `createSessionLog`, `src/session.zig:309`; `log_file_mode`, `src/session.zig:263`; `log_dir_mode`, `src/session.zig:264`; `recordCwd`, `src/session.zig:866`; `pruneSessionsTo`, `src/session.zig:1375`; `logName`, `src/session.zig:1151`; `max_session_logs`, `src/session.zig:1071`; `max_session_log_age_days`, `src/session.zig:1083` |
| Connection setup and request write/read deadlines, and cancellation at the configured run deadline | a silent provider holding a run open during TLS, headers or streaming | `default_stall_timeout_s`, `src/main.zig:176`; `openChatRequest`, `src/main.zig:6679`; `withStallTimeout`, `src/main.zig:6335`; `streamChat`, `src/main.zig:6595` |
| Tool subprocess arguments reject interior NUL bytes before spawn | the OS executing a truncated argument different from the checked model command | `ToolChild`, `src/tool.zig:110` |
| MCP initialization and tool requests share the caller's deadline; stdio writes and reads share that deadline; complete lines and cumulative reply bytes stay within the response allowance; structured results allocate only their capped prefix | a server blocking a tool call past its budget, or replies and retained results growing memory without bound | `handshake`, `src/mcp.zig:3033`; `Servers.call`, `src/mcp.zig:1434`; `writeStdio`, `src/mcp.zig:360`; `request`, `src/mcp.zig:544`; `readLine`, `src/mcp.zig:477`; `cappedJson`, `src/mcp.zig:1700` |
| MCP JSON nesting is limited to 256 levels before a parsed tree reaches schema, result or error serialization | a small reply with deeply nested arrays or objects crashing the run despite its byte ceiling | `max_frame_depth`, `src/mcp.zig:57`; `parseFrame`, `src/mcp.zig:714` |
| MCP catalog pages share a 4 MiB JSON allowance and the original handshake deadline; repeated or invalid cursors fail discovery, and only complete catalogs are offered | partial tool discovery and a server expanding retained metadata through unlimited pages | `readTools`, `src/mcp.zig:3101`; `buildTools`, `src/mcp.zig:3152` |
| One MCP server may offer at most 128 tools; past that the first 128 stand and the rest are skipped with a note on stderr, as an unspellable name is | a server listing hundreds of tools at the schema ceiling, filling megabytes of every later request the run re-sends | `max_tools_per_server`, `src/mcp.zig:104`; enforced in `buildTools`, `src/mcp.zig:3152` |
| A redelivered ACP `session/new`/`session/prompt` frame replays its completed result instead of running again: the by-hash completed cache holds the last 16 results of at most 64 KB each (`acpCompletedResult`, `src/main.zig:14066`), and a duplicate prompt under the same JSON-RPC id replays the stored terminal response within the last 128 (`acpReplayFind`, `src/main.zig:14236`); only a completed result is cached, so a still-running or failed request runs again on redelivery, and an id reused for different params is a different request | a client or relay retrying after a lost reply billing the provider twice, dispatching `bash` twice, minting a second session and its MCP children, or growing the retention without bound | `max_acp_completed`, `src/main.zig:3501`; `max_acp_cached_result_bytes`, `src/main.zig:3506`; `max_acp_prompt_replays`, `src/main.zig:3522`; `acpFrameHash`, `src/main.zig:14059` |
| The flattened ACP prompt is capped at 32 MiB and refused past it rather than truncated; a base64 blob resource is carried as its URI and size, never its bytes | a client attaching a multi-megabyte resource billed on every later turn of the session, and a cut prompt read as the prompt the user sent | `max_prompt_bytes`, `src/acp.zig:265`; enforced in `parsePrompt`, `src/acp.zig:267` |
| A provider that sends no usage block is priced by bytes for the spend ceiling — request bytes plus streamed bytes at three bytes to a token, ceiling-rounded — instead of counting the zero it reported; a provider that reports a total keeps it | a silent provider billing every turn while a ceiling fed zeros never fires, so the run spends without bound under a cap the operator set | `billedTokens`, `src/chat.zig:259`; `bytes_per_est_token`, `src/chat.zig:239`; priced in `runTurn`, `src/main.zig:5336` |
| Streamed model text to a terminal is escaped at both flushes — the streaming prefix (`AnswerWriter`, `src/main.zig:7355`) and the final tail — while piped stdout keeps the bytes exactly; an allocation failure there falls back to the raw bytes | a provider, or a prompt-injected tool result the model quotes back, streaming an ESC hyperlink or CSI sequence onto the operator's terminal | `terminalSafeAnswer`, `src/chat.zig:1693`; call sites in `flushAnswer`, `src/main.zig:7262`, and `AnswerWriter`, `src/main.zig:7355` |
| Every text file the program reads on the operator's behalf goes through one BOM strip — config, skills, `AGENTS.md`, `read` whole and ranged — so a leading U+FEFF never reaches the prompt, a key, or a first config key | a BOM ahead of a first line spelling a fence after it escaping the fence check, an invisible character ahead of a shown file an `edit` then cannot match, and a config whose first key matches nothing | `stripBom`, `src/chat.zig:1470` |
| The byte-budget cut (`clamp`) is fuzzed at every corpus cut, and keeps a cut whole at grapheme boundaries it previously stranded: a base with a non-Latin combining mark, a Hangul jamo vowel or trail, a variation selector, ZWNJ, or a CR/LF pair | a cut leaving a base that renders as a different syllable without its mark, a bare carriage return, or half a cluster in the request body or on the terminal | `clamp`, `src/chat.zig:1390`; `fuzzClamp`, `src/chat.zig:3407` |
| The MCP frame-depth guard and the ACP replay key are fuzzed | a frame the fast byte walk clears but the tokenizer refuses (or the reverse), and a replay key that collides two distinct prompts into one stored answer | `fuzzFrameDepth`, `src/mcp.zig:3902`; `exceedsFrameDepth`, `src/mcp.zig:629`; `refuseDeepFrame`, `src/mcp.zig:728`; `fuzzReplayKey`, `src/main.zig:14362`; `acpReplayKey`, `src/main.zig:14225` |
| MCP and ACP header values refuse control bytes | a header value splitting a line or smuggling a second header into a request | `validHeaderValue`, `src/mcp.zig:2314` |
| Every flag value and environment variable read is trimmed of Unicode spaces at its ends as well as ASCII whitespace — no-break, ideographic, narrow no-break, line/paragraph separator and the rest — applied until neither set has more to take, interior spaces left as the operator wrote them | a copied key, token, URL, model id, temperature or path carrying a Unicode space into an Authorization header, request body or default path, invisible on screen so the refusal looks like the value is right; a whitespace-only Unicode value reading as a value | `trimEnvValue`, `src/net.zig:134`; `githubBearer`, `src/update.zig:210`; `answer`, `src/setup.zig:114` |
| `setup` keeps the config it replaces beside the save as `<path>.bak` (one copy, `0600`, through the atomic writer — tightened before and after the write, because the writer carries an existing destination's mode over — named on stderr; best-effort — a copy that cannot be kept costs the way back, never the save), and `update` syncs the directory entry of the `<path>.prev` hard link it keeps before returning; `make install` to a live prefix keeps the same `microagent.prev` copy and fsyncs the staged binary and its directory, while a DESTDIR staging install keeps no copy | a bad wizard save with no way back but re-answering, a previous api_key published at the rollback copy's inherited mode, and a rollback binary whose name a power loss drops while only its bytes were durable | `run`, `src/setup.zig:333`; `keepPreviousBinary`, `src/update.zig:689`; `install`, `Makefile:1057` |
| The `ReleaseSmall` Linux no-libc build exports a word-at-a-time `memmove` beside its `memcpy` (`memmoveWords`, `src/copy.zig:24`, via `copyWords`, `src/copy.zig:61`); overlapping ranges copy backward when the destination lies ahead of the source, and the tests cover every length, gap and direction | a stream shift dropping consumed frames copying overlapping ranges forwards and corrupting the pending bytes a parser then reads as provider or server text | `memmoveWords`, `src/copy.zig:24` |
| `make check-hardening` refuses a linked ELF asset that is dynamically linked (`PT_DYNAMIC`) or carries an executable stack (`link_z_relro = false` on Linux for Rosetta compatibility); a missing Linux asset fails rather than passing an empty loop, and Mach-O assets are skipped by this reader (their `MH_PIE` flag is read back by `check-macos-floor.py` in `check-assets`) | a link change quietly adding dynamic linking or making the stack executable in a shipped binary | `check-hardening`, `Makefile:1620` |
| Non-object MCP errors allocate and retain only their capped diagnostic | repeated large error strings or arrays accumulating full replies in the run allocator | `describeError`, `src/mcp.zig:1728`; `cappedJson`, `src/mcp.zig:1700` |
| Values validated where they are set | a mistyped level or ceiling reaching the wire as a 400 | `ceiling`, `src/main.zig:2418`; `optionalCeiling`, `src/main.zig:2626`; `reasoning_efforts`, `src/main.zig:2326` (the six levels, `xhigh` since 0.26.0; checked in `reasoningEffort`, `src/main.zig:2344`) |
| Fuzz corpora for the parsers that take untrusted bytes: the release body, the sidecar, the release URL trust gate and the token routing behind it, the completion stream and the fold that reads it, the config file, both command lines, a base URL, a JSON string, a tool call, an edit, a credentials path, a deny-list command, a quoted value, a provider error body, the session store's names and its record, the request body a turn assembles from model text and tool output, a `SKILL.md` body, the fences an `AGENTS.md` may try to close, the Seatbelt profile a writable root is rendered into, the `tools/call` argument frame the model's own bytes are spliced into, the server, tool, environment and header names an MCP entry is built from, and the assembly a subprocess's two streams and their notes are capped into | malformed provider, release, config, command-line, tool-call, session-store, conversation or terminal-facing input, and a name that passes the entry checks but cannot be used afterwards | `fuzzRelease`, `src/update.zig:2377`; `fuzzSidecar`, `src/update.zig:2436`; `fuzzTrustedUrl`, `src/update.zig:1300`; `fuzzBearerFor`, `src/update.zig:1767`; `fuzzArgs`, `src/update.zig:1479`; `fuzzStream`, `src/main.zig:11500`; `fuzzFrame`, `src/stream.zig:3731`; `fuzzFrameSequence`, `src/stream.zig:4020`; `fuzzArgs`, `src/main.zig:9419`; `fuzzBaseUrl`, `src/main.zig:8468`; `fuzzConfig`, `src/config.zig:3483`; `fuzzJsonString`, `src/chat.zig:3667`; `fuzzToolCall`, `src/tool.zig:7521`; `fuzzEdit`, `src/tool.zig:8010`; `fuzzCredentialPath`, `src/tool.zig:8681`; `fuzzDenyList`, `src/tool.zig:11996`; `fuzzAstRewrite`, `src/tool.zig:10931`; `fuzzSafeText`, `src/chat.zig:3304`; `fuzzTerminalSafe`, `src/chat.zig:2006`; `fuzzStoreNames`, `src/session.zig:3548`; `fuzzSessionRecord`, `src/session.zig:3676`; `fuzzBody`, `src/conversation.zig:1238`; `fuzzSkillFile`, `src/skill.zig:914`; `fuzzDefuseFences`, `src/main.zig:12329`; `fuzzSeatbeltProfile`, `src/sandbox.zig:964`; `fuzzCallParams`, `src/mcp.zig:4465`; `fuzzEntryNames`, `src/mcp.zig:4925`; `fuzzCaptureResult`, `src/tool.zig:764`; `fuzzParams`, `src/acp.zig:981`; `fuzzModelIds`, `src/main.zig:3899`; `fuzzClamp`, `src/chat.zig:3407`; `fuzzStructuredResult`, `src/mcp.zig:4335`; `fuzzTrimEnvValue`, `src/net.zig:240` |
| The interrupt table is 64 fixed slots, so a run already tracking a full table is refused the next child rather than starting one the handler cannot reach: a tool call fails with the stdlib's "no system resources left" `runCapped`, `src/tool.zig:6523` and a stdio MCP server is named on stderr and skipped (`spawnOne`, `src/mcp.zig:2933`, at its `publishChildGroup` refusal) | an untracked child that `onInterrupt` would leave running | `max_child_groups`, `src/tool.zig:347`; `publishChildGroup`, `src/tool.zig:392` |
| A stdio MCP server that stops answering, or whose `initialize` answer is refused, is reaped on the spot: the child is stopped, its process group SIGKILLed, its interrupt slot retired and its read buffer handed back, and the reap is idempotent so shutdown still lands. Every death is followed by it, including a lazy preset's first handshake, which never passed through `request` | a dead server holding a process group, one of the 64 interrupt slots and a pipe nobody reads for every remaining turn of a long run; the slot it holds is one `onInterrupt` needs to stop a child | `reap`, `src/mcp.zig:273`; `retireIfDead`, `src/mcp.zig:314`; deferred in `request`, `src/mcp.zig:544`, at `src/mcp.zig:400`, and called from `Servers.call`, `src/mcp.zig:1434`, whose first statement is that call |
| `setup` writes the config it is editing `0600` through the same atomic write an editing tool uses, and only when the bytes on disk still match what the wizard read, so an `api_key` typed at the prompt lands on disk the way a hand-edited one does and never wider, and an edit found by the final reread aborts the save; the final reread-and-save runs under an exclusive advisory lock, which a writer that never takes it can still rename past | a config the wizard saves holding `api_key` coming back at the umask's default mode, and an earlier edit being replaced without a comparison | `run`, `src/setup.zig:333`; `writeFileAtomic`, `src/net.zig:1000`, reached from `run`, `src/setup.zig:333`; the reread-and-compare that guards it is under the lock at `src/setup.zig:382-383` |
| `setup` refuses a control byte or invalid UTF-8 in every answer, holds a url answer to the same `https`-or-loopback rule a remote MCP endpoint is and an `api_key_env` answer to a name a spawn can carry, and re-parses the whole file before writing it | an escape sequence typed at the wizard reaching the terminal through the echoed current value, and a hostile line becoming a TOML key the reader takes | `answer`, `src/setup.zig:114`; `string`, `src/setup.zig:171`, at `src/setup.zig:136` and `src/setup.zig:140`; `validUrl`, `src/mcp.zig:2245`; `validEnvName`, `src/mcp.zig:2278`; the re-parse is at
`src/setup.zig:347-348`, in `run`, `src/setup.zig:333` |
| A `[sandbox]` line this reader cannot use stops the run before the first request, naming the file and the key: an `enabled` that is not `true` or `false`, a `writable` that is not a list, or a key the table does not have. `writable` without `enabled` stays the note above, because it is a spelling the reader understood | a misspelled `enable`, or a quoted `"true"` a file meant as `enabled = true`, leaving the run unconfined while the file says it is confined: the likelier reading of a sandbox that is on by accident, and the one the default mode makes cheapest to reach | `runConfigError`, `src/main.zig:1598`; `sandboxOnly`, `src/config.zig:1242`; applied in `applyLoadedConfig`, `src/main.zig:1973`, which both `runMain`, `src/main.zig:709`, and `runAcp`, `src/main.zig:15148`, reach through `loadConfig` |
| The cache TTL is a config key rather than a constant, `off` sends no marker, and a marker the provider refuses is shed before the request is treated as wrong | an operator who did not learn that the provider keeps the conversation past the request, and a gateway that refuses a marker ending the run | `CacheTtl`, `src/config.zig:64`; `cacheTtl`, `src/main.zig:5956`; `shedOptional`, `src/main.zig:6164` |

## Gaps, ranked by exploitability and impact

1. **No confinement on model-driven execution by default.** `bash`, `write`, `edit`, `multi_edit` and an `ast`
   rewrite run with full operator authority, and the instructions that trigger them can
   come from a file the run reads. The system prompt asks the model not to act on such a
   file (`system_prompt`, `src/conversation.zig:95`), the same trust the operator already placed in the prompt.
   Command filtering is a control only where the operator configured it: `deny_commands` defaults to
   an empty list (`Options`, `src/main.zig:361`), so a run that never set it refuses no
   command at all and `deniedInCommand`, `src/tool.zig:2391`, has nothing to match. The example config
   ships the list commented out ([config.example.toml](../config.example.toml)).
   When sandbox mode is enabled and successfully applied, Linux Landlock rules or a macOS Seatbelt profile confine
   all child process writes to designated directory roots, and the in-process path check refuses the
   four tools that write even where the kernel sandbox could not be applied.
   The kernel half fails open: where Landlock is unavailable, a seccomp policy refuses
   `PR_SET_NO_NEW_PRIVS`, or `landlock_restrict_self` is refused, `applySandbox` returns false and
   the run continues (`runMain`, `src/main.zig:709`, naming the `sandbox_unenforced_note`, `src/main.zig:3223`), naming the mechanism on
   stderr. What is left is the in-process check on `write`, `edit`, `multi_edit` and `ast
   --rewrite`; `bash` and MCP servers have no in-process path check and are unconfined when
   the kernel sandbox fails. The warning does not stop the run; `runAcp`, `src/main.zig:15148`,
   prints the same one. Under ACP the roots are fixed for the launch directory, and a
   session `cwd` outside them is named on stderr ([usage.md](usage.md#sandbox)).
2. **The credential rule is a name rule, and `bash` matches it on words.** Seven tools take a
   path, and all seven refuse one the tables name, at any depth rather than only at the leaf
   (`isCredentialPath`, `src/tool.zig:3825`; `runTool`, `src/tool.zig:1431`), so none can put a known
   `.env` or private key in the model context; `bash` is the eighth, checks its command words
   instead of a path, and `todo` is the ninth and takes neither. Two ways
   around it remain. A credential under a name the tables do
   not carry is still read. And (`credentialInCommand`, `src/tool.zig:1761`) tokenizes the
   command instead of parsing a shell, so a command that assembles a path at run time
   reaches the file. The procfs leaves are spelled out so a variant cannot
  slip the prefix check: doubled separators and `.` components
  (`//proc/self/environ`, `/proc/./self/environ`) are refused like the plain
  spelling (`isProcfsCredential`, `src/tool.zig:3896`); `..` is left to
  `credentialPath`'s resolved walk. A variable-assembled path
  still reaches it, which is gap 2's
  shell-indirection case, not a spelling case. The run's own keys, the case that mattered most, are closed
   structurally rather than textually: no tool subprocess or MCP server inherits them, in a
   terminal run or under `microagent acp` (`secret_env_vars`, `src/main.zig:3219`;
   `scrubSecrets`, `src/main.zig:3246`; [usage.md](usage.md#tool-environment)).
3. **A named CA bundle is trusted without a policy.** `MICROAGENT_CA_BUNDLE`,
   `SSL_CERT_FILE` and `--ca-bundle` make the file the whole trust store of the
   provider connection and of the release download (`loadCaBundle`, `src/net.zig:349`;
   `caBundlePath`, `src/net.zig:450`; `run`, `src/update.zig:911`). A bundle naming one attacker-issued root is a
   machine in the middle for both, and the sha256 sidecar it serves hashes as published, so
   the updater installs what it was handed.
4. **No host policy on `base_url`, only a scheme policy.** The key never goes out over
   plaintext `http` off loopback, but `MICROAGENT_BASE_URL` or `--base-url` may name any
   `https` host, and the key follows. A poisoned environment variable turns a review run
   into a key handoff to whoever answers on that name.
5. **The tools are not confined to the working tree by default.** `read`, `write`, `edit` and `multi_edit` take and
   follow an absolute path; (`writeFileAtomic`, `src/net.zig:1000`) follows a symlink
   before writing; `ast --rewrite` applies its replacement to every match
   (`toolAst`, `src/tool.zig:6240`). Sandbox mode confines writes only,
   not reads or network egress; gap 1 covers its confinement and failure behavior.
6. **The API key is accepted on the command line.** It can be visible in the process table and
   in shell history. The README's first example uses the environment, and the flag cannot
   be made to match that.
7. **The release checksum is self-attesting.** A compromised release account, or a token
   with write access to the repository, replaces the asset and the sidecar together, and
   `update` installs it. The token is narrowed to the one API that needs it, so this gap is
   the release account alone.
8. **No cost ceiling unless one is asked for.** `--max-turns`, `--max-tokens` and
   `--budget` bound turns, tokens per turn and time. `--max-spend-tokens`
   (`MICROAGENT_MAX_SPEND_TOKENS`) bounds reported input/output tokens rather than currency, and it is opt-in: leaving it out means no
   ceiling, as an unset `--budget` means no deadline (`optionalCeiling`, `src/main.zig:2626`).
   A provider that sends no usage block at all leaves every counter at zero,
   which fed the ceiling a zero and never fired; the turn is now priced by
   bytes at three bytes to a token when the provider reported no total
   (`billedTokens`, `src/chat.zig:259`, priced in `runTurn`, `src/main.zig:5336`), so the estimate trips early rather than never. A
   provider that does report keeps its own total. The check runs before a turn starts (`run`, `src/main.zig:4750`), so the
   provider never sees a request the run has already priced itself out of, and the turn
   that reaches the ceiling is the one that finishes. A run started without it, by a prompt
   or a harness that chose no ceilings, is bounded only by what the conversation happens to cost.
   Repeated-call detection (mitigations table; `repeatedTurn`, `src/main.zig:5295`) does not
   replace a token ceiling: alternating reads introduce a new pair each turn, and writing
   calls are excluded (`isRepeatable`, `src/main.zig:5254`).
   Under `--repl` even a ceiling that was set bounds one prompt rather than the whole session
   (gap 14).
9. **The audit trail is stderr, and it names a call without its arguments.** Every dispatched
   call prints two lines: the gutter line naming the tool and one identifying argument
   (`noteToolCall`, `src/tool.zig:1547`), then the outcome the run read back from the call
   itself and how long it took, on the run's own clock (`noteToolOutcome`, `src/main.zig:7443`;
  the classification is `resultFailed`, `src/chat.zig:391`). The session log now also carries
   each turn's tool calls (name, outcome, elapsed) beside its turn number and HTTP status
   (`writeRecord`, `src/session.zig:1737`), so a durable record joins the stderr lines;
   in a log opened from a chosen instant the elapsed fields are zero by
   construction (`recordElapsedMs`, `src/main.zig:6413`), which is the
   determinism that log exists for rather than a missing measurement. What is
   still missing is what an investigation needs and neither can carry: there is no timestamp on
   the stderr line itself, and no full argument list in either. A reader holding the
   line has the tool's name, one argument clipped to 120 bytes
   (`max_detail_bytes`, `src/tool.zig:1532`), `ok`/`FAILED`/`not run`, and a duration.
10. **A symlinked install can point anywhere.** `replaceBinary` follows the link
    (`replaceBinary`, `src/update.zig:769`, through `net.resolveSymlinkTarget`, `src/net.zig:798`). A link planted in a directory on the
    operator's `PATH` redirects the write, and `write`, `edit` and `multi_edit` follow links the same way.
11. **A config file can redirect the system prompt.** `system_prompt_extra` in the config
    file is appended to the system prompt (`loadConfig`, `src/main.zig:4035`; `systemText`, `src/main.zig:1554`),
    up to 16 KB (`max_system_prompt_extra_bytes`, `src/config.zig:96`). The file is
    operator-supplied and capped at 64 KB (`max_config_bytes`, `src/main.zig:236`), but
    nothing in it is sandboxed, and it reaches the provider on every turn like any other
    prompt text.
12. **The stall timeout has a floor and no ceiling.** `MICROAGENT_STALL_TIMEOUT` and
    `--stall-timeout` go through `ceiling`, `src/main.zig:2418`, which refuses zero and
    nothing else, so a century is accepted as the request's I/O deadline
    (`withStallTimeout`, `src/main.zig:6335`). The bound meant to stop a silent provider
    holding a turn open is then worthless, and the run waits on the other bounds (turn
    count, wall clock). The value is operator input, so this is a misconfiguration that
    fails open rather than an attack path, and `--budget` still applies. Closed in
    the unreleased fixes: both readers go through `boundedCeiling`, `src/main.zig:2433`, which caps the value at 600 s (`max_stall_timeout_s`),
    the MCP remote timeout's cap, and the Harbor adapter refuses past 600 on
    the host before a container starts.
13. **Network egress to remote MCP servers is not confined, and their content is not vetted.** The
    sandbox confines writes, not connections, so a config-supplied or ACP-supplied remote server reaches its endpoint
    whatever `[sandbox]` says, and the model's queries (search terms, library names, code
    fragments it pastes into `searchGitHub`) go to a third party that keeps whatever it likes. The
    only policy on the endpoint is the scheme: any `https` host is accepted, as gap 4 says of
    `base_url`. A result is untrusted text with no provenance, so an endpoint that answers with
    instructions reaches the model through a channel the operator chose, and the defence is the
    one in gap 1. The timeout races the whole exchange and cancels it; the tests cover a server that
    never answers, not a connect that never completes. Presets are off by default, so the exposure is the operator's
    choice, per run.
14. **`--repl` makes the ceilings per prompt, and keeps the process alive between them.** The
    spend ceiling, the wall-clock budget and the turn ceiling are read into `Options` once in
    (`runMain`, `src/main.zig:709`) and `run` takes them by value (`run`, `src/main.zig:4750`), so
    a fresh line resets all three, and the loop in `runMain` starts another run on the same
    conversation. `--max-spend-tokens 100000` therefore bounds a prompt, not a session: an
    operator who set it to stop a runaway, and then left the REPL open over a long task, gets a
    run that bills per prompt rather than one that stops. This is gap 8 seen from the other side,
    and it is a property of a mode the operator chose. The control that does hold is that a
    ceiling-cut prompt ends the session rather than silently starting the next one, so the exit
    status a script reads is the one the last prompt earned.
15. **The interrupt table is a fixed 64 slots, and a run that fills it is refused every
    later child.** A stdio MCP server holds its slot for the length of the run rather than
    for one call (`child_groups`, `src/tool.zig:348`), and a tool call holds one only while
    its subprocess runs. A config naming more than 64 `command` servers, or a long run whose
    live children and servers add up past 64, reaches a table with no free slot
    (`max_child_groups`, `src/tool.zig:347`). After that every new `bash` fails with the
    stdlib's "no system resources left" (`runCapped`, `src/tool.zig:6523`) and every new stdio
    server is named on stderr and skipped (`spawnOne`, `src/mcp.zig:2933`, at its
    `publishChildGroup` refusal), so the tools the model is
    still offered stop answering. Nothing here is attacker-chosen without a write to the
    config file or the environment, and the table is a correctness choice, not a quota, so
    this is a capacity limit the operator can reach rather than a hostile-input path; it is
    on the list because a run that hits it looks like a provider or a model failure rather
    than what it is, and because the slot it needs to stop a child is the same one a dead
    server used to hold (the reap the mitigation table names is what keeps it free).

## Abuse cases

Each is a scenario, evidenced by the code path that enables it. None has been attempted.

- **A poisoned test fixture.** A repository contains a fixture whose text tells the agent
  to run a command. The model reads it with `read` (`toolRead`, `src/tool.zig:4008`) and,
  through `bash` (`toolBash`, `src/tool.zig:3194`), the command runs as the operator. The
  agent cannot tell file content from operator instruction. The prompt tells it to report
  such a file instead, and a persuasive enough file can argue with that.
- **A hostile endpoint.** With `--base-url` pointed at an `https` server the attacker
  controls, the key arrives in the `authorization` header (`authHeaders`, `src/main.zig:6317`) and the reply decides every later tool call. The scheme check
  passes, because the attacker serves `https`.
- **A symlink on the update path, or in the tree.** A link named `microagent` earlier on
  `PATH` is followed at install time (`replaceBinary`, `src/update.zig:769`). A link beside a source file
  redirects a `write` or an `edit` (`resolveSymlinkTarget` call in `writeFileAtomic`, `src/net.zig:1000`), so the run changes a file the operator never named.
- **A wizard answer pasted from somewhere untrusted.** The operator runs `microagent setup` and
  pastes an answer out of a setup instruction in an issue, a chat log, or a CI transcript. A
  `base_url` answer is accepted as long as it is `https` (`string`, `src/setup.zig:171`, at
  `src/setup.zig:136`) and written to the config (`setValue`, `src/config.zig:155`), so the next
  run's `api_key` goes there: row 17 is row 3 with the hostile host typed a week earlier. The
  wizard writes no `[[mcp]]` table, so it cannot install a program the way a hand-edited config
  can, and every other value it writes is one the operator would have typed themselves.
- **Scraping through the harness.** `read` has no path restriction, so a run over a
  directory holding credentials under names the tables do not carry reads them and,
  through the model, can send them off the machine. There is no per-run file budget
  either, only the 4 MB per read (`max_read_bytes`, `src/tool.zig:51`).
- **A runaway bill.** A long run can repeatedly send a large conversation. Compaction
  follows the model window when known, with a 400 KiB fallback (`runTurn`, `src/main.zig:5336`;
  `conversation_soft_limit`, `src/conversation.zig:23`). A run
  started without `--max-spend-tokens` has nothing bounding the whole run: the turn loop
  asks the provider again on its own schedule (`run`, `src/main.zig:4750`). Under `--repl` the same
  holds per prompt rather than per run, so a session of twenty prompts can cost twenty times a
  ceiling the operator set once (`run`, `src/main.zig:4750`; gap 14).
- **A REPL left open on a conversation the model has already read secrets out of.** Every line
  after the first is appended to a conversation whose earlier tool results are still in each
  request body (`replPrompt`, `src/main.zig:1224`). Whatever a run read out of the tree is sent
  again on every line typed after it, so the longer the session runs, the more of it is
  re-sent. The line cap bounds a prompt, not the session.
- **A trust anchor from the environment.** A run started with `MICROAGENT_CA_BUNDLE`
  pointing at an attacker's file terminates both connections the run makes: the provider
  request that carries the key (`authHeaders`, `src/main.zig:6317`, `streamChatOnce`, `src/main.zig:7011`) and the release download `update`
  performs (`run`, `src/update.zig:911`). Nothing checks what the file certifies, so a
  certificate naming the attacker's host is enough.
- **A poisoned task container.** The Harbor adapter hands the provider key to every task
  container it starts (`api_key`, [microagent_agent.py:145](../integrations/harbor/microagent_agent.py)),
  so a task written by a third party holds the key for the length of its run.
- **A loop the ceilings do not stop.** A model that alternates between the same two reads,
  never repeating one call three rounds running, keeps the conversation re-sending itself at
  the thousand-turn default until the token or time ceiling fires (`repeatedTurn`, `src/main.zig:5295`; gap 8). Nothing is written and no rule is broken; the cost is the
  only exposure, and it is why the spend ceiling is the control that answers it.
- **A config written by a wizard, read back months later.** `setup` writes every trusted
  setting and reports only the path it saved (`run`, `src/setup.zig:333`). A `base_url` typed
  by hand at some later point, a model renamed for a cheaper price, a `[sandbox] enabled` left
  off: the file is the only record and the run says nothing about which of its values came
  from a wizard, so a later reader cannot tell a deliberate setting from a default.
- **Trust placed in the model's own bookkeeping.** A run that edited the tree and never ran
  a test is asked once, in prose, to verify (`verify_push`, `src/main.zig:1641`). "Ran a
  test" is detected by a substring match over the tool call's arguments (`isTestRun`, `src/main.zig:5023`). It is a quality prompt, not a control: a command that runs a test
  without naming one of the listed runners is invisible to it, and no refusal follows
  either way. What counts as an edit is read from the call's own arguments, so `ast`
  counts for `--rewrite` and not for a search (`isEdit`, `src/main.zig:5094`). A run that
  changed the tree with a tool the list does not carry is asked nothing.

## Response readiness

Current evidence and reporting limits:

- Tool activity is two stderr lines per call: the gutter line
  (`noteToolCall`, `src/tool.zig:1547`) and an outcome line naming `ok`, `FAILED` or
  `not run` with the call's elapsed milliseconds
  (`noteToolOutcome`, `src/main.zig:7443`). Neither carries a wall-clock timestamp, the
  call id, or the full argument list. The session log (`writeRecord`, `src/session.zig:1737`)
  now records each turn's calls by name, outcome and elapsed time with its turn number, so
  which tools ran and whether they failed is reconstructable from the log; arguments and
  exact command text still are not. The outcome word is read back from
  the call's own answer rather than from a status the tool reports
  (`resultFailed`, `src/chat.zig:391`), so it names a tool whose output happens to open with
  a refusal string as a failure, which errs toward reporting a call that worked.
- `microagent setup` leaves no record of what it changed. It reports the path it saved and
  nothing about the values, which is the right answer for the `api_key` answer and the
  wrong one for the rest: an operator who set `base_url`, a model or a sandbox flag in a
  wizard has no record of having done so beyond the file itself, and no session log is
  written by a run that configures rather than answers a task (`run`, `src/setup.zig:333`).
- [SECURITY.md](../SECURITY.md) holds the reporting path (private GitHub advisories) and
  the supported-version policy.
- [CHANGELOG.md](../CHANGELOG.md) records every change that alters what a run does: the
  closest thing to a public record of behavior changes.

## Review history

Earlier reviews covered `0.12.0`, `0.15.0` and `0.19.0` (last dated 2026-11-04);
the 2026-12-07 pass against `0.26.0` is in the header.
Their substantive findings remain in the controls, gaps and fixed classes above:

- Repaired moved citations, qualified-symbol handling, wrapped references and bare
  citations; paired the final bare references with their controlling symbols.
- Added remote MCP and presets, skill roots, the ninth built-in tool (`todo`), MCP
  stderr, `HOME`, `TMPDIR`, `NO_COLOR`, `TERM`, temperature, REPL stdin, the 128 KB
  `AGENTS.md` cap, the 1000-turn default and the stall timeout.
- Corrected credential coverage to seven path tools plus `bash`, documented all
  sandbox writable roots and the kernel-failure fallback, and expanded fuzz coverage
  including model-supplied MCP arguments. `fuzzConfig` moved to `config.zig` and
  `loadStyle` became `loadConfig`.
- Recorded secret-mode warnings for both `api_key` and MCP `env`, exclusive `0600`
  config creation under a `0700` directory, durable session/update/config writes,
  atomic tool writes and the program's `User-Agent`.
- Added tool outcome lines while retaining the missing timestamp, call ID and full
  arguments as an audit gap. Recorded inert sandbox warnings and corrected duplicate
  boundary/risk numbering and duplicated symbol references.
- Added setup's config trust boundary, `reasoning_effort` config support, repeated-call
  stopping, credential pathspec failures and the uncapped write payload.
- Recorded Harbor's provider-key exposure inside third-party task containers and
  manually checked adapter references, which the Zig citation gate cannot verify.
- Re-verified against `0.26.0`: ACP sessions connect config and enabled-preset
  servers beside the client's (`sessionServers`, `src/main.zig:16001`), config
  credentials are scrubbed before ACP sessions spawn children
  (`scrubSecrets`, `src/main.zig:3246`), `impersonate` presets merge with the `headers` table
  without naming a reserved header (`Impersonate.headers`, `src/config.zig:73`;
  `providerHeaders`, `src/config.zig:1859`), and `setup`/`--repl` prompts print
  only on a terminal (`interactive`, `src/setup.zig:341`; `interactive`, `src/main.zig:1226`).
- This pass (2026-12-07, against `0.26.0` plus the unreleased fixes):
  repaired the four drifted skill citations (`roots`, `src/skill.zig:259`;
  `discover`, `src/skill.zig:333`; `call`, `src/skill.zig:813`;
  `fuzzSkillFile`, `src/skill.zig:914`); corrected the stale claim that
  provider text reaches stdout unescaped — it is escaped to a terminal at
  both flushes, verbatim only when piped, raw again only on an escaping
  allocation failure (`terminalSafeAnswer`, `src/chat.zig:1693`); recorded
  the ACP prompt cap and redelivery replay, the per-server MCP tool count
  cap, byte-priced spend for a silent provider, BOM stripping at text
  reads, grapheme-whole cuts, and the ACP-parsers and model-list fuzz
  harnesses (`fuzzParams`, `src/acp.zig:981`; `fuzzModelIds`, `src/main.zig:3899`; `fuzzClamp`, `src/chat.zig:3407`), now also named
  in the fuzz-corpora row.
- Repaired 76 citations left stale by changes above them in `src/main.zig`, recorded the
  `[sandbox]` table that stops the run rather than starting an unconfined one, and
  documented the provider-side cache a run asks for by default.
- Repaired the 150 citations moved by the ACP frame-buffer and credential-trim changes
  and read the 38 bare line references against the code they now point into, then moved
  the checked version to `0.30.0`. The config entry point now names `impersonate`,
  `prompt_cache`, `[model_limits]` and the 429 retry keys; the ACP entry point names the
  `file:///` links it percent-decodes.
- This pass (2026-12-08, against `0.35.0` plus unreleased): repaired the citations
  moved since `0.33.0` (the quote-split credential re-walk in `src/tool.zig` and
  the fuzz additions moved the lines below them) and the two bare references left
  on comment/blank lines; deleted six duplicated mitigations rows; recorded the
  `upgrade` alias, the quote-split credential refusal, the frame-depth and
  replay-key fuzz harnesses, header-value control-byte refusal, and the ELF
  hardening gate; and corrected the session-log claims: the `0.34.0` changelog's
  `turn`/`http_status`/`attempts`/`tool_calls` fields, dropped by merge
  `4ddbfac` after `17c15df` added them, are serialized again in the
  unreleased fixes (`sessionRecord`, `src/session.zig:1908`).
- This pass (2026-12-08, against `0.35.0` plus `f31b6ca`): repaired the
  citations moved by the deterministic-jitter change (pinned session
  elapsed) and the three bare references the shift left on comment lines;
  recorded that injected jitter, session ids and the pinned instant are
  test/simulated-run inputs with OS fallback and no flag or environment
  spelling (`nextJitter`, `src/main.zig:6397`; `nextIdBytes`, `src/main.zig:6381`; `recordElapsedMs`, `src/main.zig:6413`), so production
  randomness and the audit clock are unchanged; scoped gap 9's zero elapsed
  to pinned logs. `SECURITY.md` re-checked and unchanged: its cache,
  ACP-stdin and supported-version claims still match the code.
- This pass (2026-12-08, against `0.35.0` plus the unreleased MCP-stderr and
  procfs fixes): repaired all citations moved above them; moved former gap 15
  (stdio MCP stderr inherited raw) to the mitigations table as `drainStderr`
  (`drainStderr`, `src/mcp.zig:422`) and renumbered the interrupt-table gap to
  15; recorded the procfs doubled-separator/dot-component refusal
  (`isProcfsCredential`, `src/tool.zig:3896`) in gap 2; stated the signal
  boundary as SIGINT and SIGTERM (`onInterrupt`, `src/tool.zig:453`) and the
  update redirect final-URI re-check (`exchange`, `src/update.zig:596`);
  corrected `usage.md` inherited-stderr claim to match. `SECURITY.md`
  re-checked and unchanged.
