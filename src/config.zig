//! The one config file: the provider settings, the system prompt addendum,
//! skills, MCP servers, and the tool set.
//!
//! It sits over `mcp` and over nothing else but `chat`, because the one thing
//! it reads out of that module is the shape a server entry has to have before
//! this reader will accept one: the preset names a tool table may switch on, the
//! limits a name, a url, a header name and a timeout are held to, and the
//! defaults a table naming none inherits. This file is the parser; where a
//! server comes from is the caller's question, and this document is the only
//! place one is named.
//!
//! Each is a section of the same document, because a second file for the
//! servers would be a second answer to "where is this run configured":
//!
//! ```toml
//! model               = "deepseek/deepseek-v4-flash"
//! base_url            = "https://api.openai.com/v1"
//! api_key             = "sk-..."
//! system_prompt_extra = "Answer in one short paragraph."
//! deny_commands       = ["sudo"]
//! skills              = ["./skills", "~/.microagent/skills"]
//!
//! [sandbox]
//! enabled  = true
//! writable = ["."]
//!
//! [[mcp]]
//! name    = "fs"
//! command = "npx"
//! args    = ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"]
//! env     = { LOG = "debug" }
//!
//! [tools.ast]
//! enabled = false
//!
//! [tools.context7]
//! enabled = true
//! ```
//!
//! Only the subset of TOML those need is read: `key = value`, a quoted or bare
//! string, `true` or `false`, an integer for a timeout, an array of strings, a
//! `[[mcp]]` array of tables, `[tools.<name>]` tables, and an inline table of
//! strings for `env` and `headers`. `system_prompt_extra` alone also takes a multi-line string,
//! and an array or an inline table may run over as many lines as it takes, the
//! way TOML allows it.
//! Dates, floats, nested tables and other dotted keys have nowhere to go, so
//! they are not parsed and not missed.
//!
//! A line this reader cannot use is reported once, by `Problem`, and the rest
//! of the document still applies: one typo above a real setting does not leave
//! the whole file inert. A `#` comment trails a key, a value and a table
//! header, because the file the README hands out is written that way. A
//! leading byte order mark is dropped, so a file an editor saved with one
//! reads by its first key rather than by a key spelled with U+FEFF.

const std = @import("std");

const chat = @import("chat.zig");
const mcp_mod = @import("mcp.zig");

/// How long Claude keeps the prompt prefix a request marks. A 1-hour write
/// costs twice the input price, a 5-minute one 1.25 times; a read a tenth or
/// less either way.
pub const CacheTtl = enum { @"1h", @"5m" };

pub const Impersonate = enum {
    none,
    opencode,
    @"claude-code",
    codex,
    @"gemini-cli",

    pub fn headers(self: Impersonate, arena: std.mem.Allocator, explicit: []const [2][]const u8) ![]const [2][]const u8 {
        // shortcut: pinned client identities, override headers when upstream versions change.
        const preset: []const [2][]const u8 = switch (self) {
            .none => &.{},
            .opencode => &.{ .{ "User-Agent", "opencode/latest/2.4.1/cli" }, .{ "x-opencode-client", "cli" } },
            .@"claude-code" => &.{ .{ "User-Agent", "claude-cli/2.1.332 (external, cli)" }, .{ "x-app", "cli" }, .{ "anthropic-version", "2023-06-01" } },
            .codex => &.{ .{ "User-Agent", "codex_cli_rs/0.172.0" }, .{ "originator", "codex_cli_rs" } },
            .@"gemini-cli" => &.{.{ "User-Agent", "GeminiCLI/0.34.0" }},
        };
        if (preset.len == 0) return explicit;
        var merged: std.ArrayList([2][]const u8) = .empty;
        for (preset) |header| {
            for (explicit) |override| {
                if (std.ascii.eqlIgnoreCase(header[0], override[0])) break;
            } else try merged.append(arena, header);
        }
        try merged.appendSlice(arena, explicit);
        return merged.items;
    }
};

/// The largest `system_prompt_extra` the reader takes. The text rides on every
/// request, so a value past this is a pasted file and not an addendum.
const max_system_prompt_extra_bytes: usize = 16 * 1024;

/// The file the run reads repository instructions from when the config named
/// none. Every other coding agent reads this name, so a repository that carries
/// one carries it for this run too.
pub const agents_files_default = [_][]const u8{"AGENTS.md"};

/// The longest path `agents_files` may name. A path past this is not a path.
const max_agents_path_bytes: usize = 1024;

/// The longest a value running over several lines may be, joined. A list is a
/// handful of names, and one longer than this is a file pasted where a list was
/// meant.
const max_value_bytes: usize = 64 * 1024;

/// The lines of the document left to read, with a look at the next one that
/// takes none of it. A value that runs over several lines has to see the line
/// after the one it holds before taking it: a line opening a table ends the
/// value rather than being read into it, and a list that was never closed must
/// not cost the run the tables under it.
const Lines = struct {
    rest: []const u8,

    fn next(self: *Lines) ?[]const u8 {
        const at = std.mem.indexOfScalar(u8, self.rest, '\n') orelse {
            if (self.rest.len == 0) return null;
            const line = self.rest;
            self.rest = "";
            return line;
        };
        const line = self.rest[0..at];
        self.rest = self.rest[at + 1 ..];
        return line;
    }

    fn peek(self: *const Lines) ?[]const u8 {
        const at = std.mem.indexOfScalar(u8, self.rest, '\n') orelse return if (self.rest.len == 0) null else self.rest;
        return self.rest[0..at];
    }

    /// Advance past the line `peek` just returned, without rescanning for
    /// its newline: callers that peeked already paid for that scan.
    fn skipPeeked(self: *Lines, line: []const u8) void {
        // `line` is the head of `rest` by construction of `peek`.
        self.rest = if (line.len == self.rest.len) "" else self.rest[line.len + 1 ..];
    }

    /// The next line and whether it opens a table, from the one newline scan
    /// `completedValue` needs both answers from: `peek` then `next` scanned
    /// to the same newline twice for every continuation line of a value.
    fn nextPeeked(self: *Lines) ?struct { line: []const u8, opens_table: bool } {
        const line = self.peek() orelse return null;
        const trimmed = std.mem.trimStart(u8, line, " \t\r");
        return .{ .line = line, .opens_table = trimmed.len != 0 and trimmed[0] == '[' };
    }
};

/// Change one setting without serializing away comments, MCP tables or lists.
/// A null value removes the setting, restoring its built-in default.
pub fn setValue(arena: std.mem.Allocator, text: []const u8, table: []const u8, key: []const u8, value: ?[]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // One reservation for the whole document: the rewrite copies nearly
    // every byte of `text` once, so growing `out` by doubling paid a
    // retained over-allocation (the arena never gives a superseded
    // growth back) of up to twice the file, plus a copy per doubling.
    // Reserving the input size up front bounds both; the replacement
    // line, when longer than the one it stands in for, grows it once more.
    try out.ensureTotalCapacity(arena, text.len);
    var lines: Lines = .{ .rest = chat.stripBom(text) };
    try out.appendSlice(arena, text[0 .. text.len - lines.rest.len]);
    var in_table = table.len == 0;
    var insertion: ?usize = if (in_table) out.items.len else null;
    var replaced = false;
    while (lines.rest.len != 0) {
        const before = lines.rest;
        const line = std.mem.trim(u8, lines.next().?, " \t\r");
        var matches = false;
        // The comment trailing the matched value on its own line, carried over
        // the replacement below: the one comment a rewrite of this line is for
        // keeping. Empty unless the value closed on that line, so a `#` inside
        // a multi-line value is never read as this line's comment.
        var trailing_comment: []const u8 = "";
        if (line.len != 0 and line[0] != '#') {
            if (line[0] == '[') {
                const header = tableName(line);
                in_table = if (header) |h| !h.array and std.mem.eql(u8, h.name, table) else false;
                if (in_table and insertion == null) insertion = out.items.len + before.len - lines.rest.len;
            } else if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
                const named = std.mem.trim(u8, line[0..eq], " \t");
                const raw = std.mem.trim(u8, line[eq + 1 ..], " \t");
                const complete = completedValue(arena, &lines, raw) orelse return error.InvalidConfig;
                if (complete.len == raw.len)
                    trailing_comment = std.mem.trimStart(u8, raw[stripComment(raw).len..], " \t");
                if (std.mem.eql(u8, named, "system_prompt_extra"))
                    _ = promptString(arena, &lines, complete) orelse return error.InvalidConfig;
                matches = in_table and std.mem.eql(u8, named, key);
            }
        }
        if (matches) {
            if (!replaced) if (value) |v| {
                // The line's own ending, so a CRLF file stays CRLF throughout
                // rather than gaining one LF line per rewrite.
                const ending = if (std.mem.endsWith(u8, before[0 .. before.len - lines.rest.len], "\r\n")) "\r\n" else "\n";
                try out.appendSlice(arena, key);
                try out.appendSlice(arena, " = ");
                try out.appendSlice(arena, v);
                if (trailing_comment.len != 0) {
                    try out.appendSlice(arena, " ");
                    try out.appendSlice(arena, trailing_comment);
                }
                try out.appendSlice(arena, ending);
            };
            replaced = true;
        } else {
            try out.appendSlice(arena, before[0 .. before.len - lines.rest.len]);
        }
    }
    if (!replaced) if (value) |v| {
        // The setting line goes into `out` (or a fresh buffer for the
        // splice) with appends rather than a printed copy: the print
        // allocated the line only for the next call to copy it again.
        if (insertion) |at| {
            var joined: std.ArrayList(u8) = .empty;
            // The splice carries the whole document plus the inserted
            // line: reserve it in one allocation instead of retaining
            // every doubling's superseded copy in the arena.
            try joined.ensureTotalCapacity(arena, out.items.len + key.len + v.len + 5);
            try joined.appendSlice(arena, out.items[0..at]);
            if (table.len != 0 and at != 0 and out.items[at - 1] != '\n') try joined.append(arena, '\n');
            try joined.appendSlice(arena, key);
            try joined.appendSlice(arena, " = ");
            try joined.appendSlice(arena, v);
            try joined.append(arena, '\n');
            try joined.appendSlice(arena, out.items[at..]);
            return joined.items;
        }
        try out.appendSlice(arena, "\n[");
        try out.appendSlice(arena, table);
        try out.appendSlice(arena, "]\n");
        try out.appendSlice(arena, key);
        try out.appendSlice(arena, " = ");
        try out.appendSlice(arena, v);
        try out.append(arena, '\n');
    };
    return out.items;
}

test "setup changes settings while preserving multiline content and other tables" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const original = "\xef\xbb\xbf# Keep this comment\n" ++
        "system_prompt_extra = '''\n[tools.read]\nenabled = false\n'''\n" ++
        "skills = [\n  'custom', # Keep this path\n]\n" ++
        "[[mcp]]\nname = 'mine'\nurl = 'https://example.com/mcp'\n" ++
        "[tools.read] # Keep this comment too\nenabled = false\n";
    var text = try setValue(arena, original, "", "model", "\"new\\\"model\"");
    text = try setValue(arena, text, "tools.read", "enabled", "true");
    const cfg = parse(arena, text);
    try std.testing.expect(cfg.problem == null and cfg.tool_problem == null);
    try std.testing.expectEqualStrings("new\"model", cfg.model);
    try std.testing.expectEqualStrings("[tools.read]\nenabled = false\n", cfg.system_prompt_extra);
    try std.testing.expect(!cfg.disabled_tools.contains(.read));
    try std.testing.expect(std.mem.startsWith(u8, text, "\xef\xbb\xbf"));
    try std.testing.expect(std.mem.indexOf(u8, text, "# Keep this comment") != null);
    try std.testing.expectEqualStrings("custom", cfg.skills.?[0]);
    try std.testing.expectEqualStrings("mine", cfg.mcp[0].name);
    text = try setValue(arena, text, "", "skills", "[]");
    try std.testing.expectEqual(@as(usize, 0), parse(arena, text).skills.?.len);
    text = try setValue(arena, text, "", "skills", null);
    try std.testing.expect(parse(arena, text).skills == null);
    try std.testing.expectEqualStrings("[sandbox]\nenabled = true\n", try setValue(arena, "[sandbox]", "sandbox", "enabled", "true"));
}

// Replacing a value used to drop the comment trailing it on its own line, the
// one comment `setValue` is for keeping: the header above says the rewrite
// does not serialize comments away, and a `# keep me` after the value being
// changed is the comment an operator writes about that value. A `#` inside
// the value's own quotes is text, not that comment, and stays text.
test "replacing a value keeps the comment trailing it" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const commented = "model = \"old\" # keep me\nbase_url = \"https://x\"\n";
    const replaced = try setValue(arena, commented, "", "model", "\"new\"");
    try std.testing.expectEqualStrings("model = \"new\" # keep me\nbase_url = \"https://x\"\n", replaced);
    try std.testing.expectEqualStrings("new", parse(arena, replaced).model);

    // The `#` inside the quotes is the value; the one after it is the comment.
    const hashed = "model = \"a#b\" # real\n";
    const rehashed = try setValue(arena, hashed, "", "model", "\"c\"");
    try std.testing.expectEqualStrings("model = \"c\" # real\n", rehashed);

    // Removing the setting removes its comment with it, and staying on the
    // line's own ending (CRLF here) keeps the rest of the file one ending.
    const removed = try setValue(arena, commented, "", "model", null);
    try std.testing.expectEqualStrings("base_url = \"https://x\"\n", removed);
    const crlf = "model = \"old\" # keep me\r\nbase_url = \"https://x\"\r\n";
    const recrlf = try setValue(arena, crlf, "", "model", "\"new\"");
    try std.testing.expectEqualStrings("model = \"new\" # keep me\r\nbase_url = \"https://x\"\r\n", recrlf);
}

/// One MCP server as the file declares it: the entry this run will start, built
/// up a line at a time while a `[[mcp]]` table is open, beside the three
/// facts about how the table was spelled that the entry itself does not carry.
const Server = struct {
    entry: mcp_mod.Entry = .{ .name = "" },
    /// A key that is only meaningful for a remote server was set, so a table
    /// that also has a `command` is one that mixes the two forms.
    remote_key_set: bool = false,
    /// `args` or `env` was set, which only a `command` server has.
    local_key_set: bool = false,
    /// A value of one of the remote keys was not usable. The server is dropped
    /// rather than connected without the key or the limit the file asked for.
    invalid: bool = false,
};

pub const ModelLimits = struct {
    model: []const u8,
    context_window: ?u32 = null,
    max_tokens: ?u32 = null,
    compaction_ratio: ?f64 = null,
};

/// What the file said, with the defaults for everything it did not say.
pub const Config = struct {
    /// Text appended to the system prompt after a blank line, empty for none.
    system_prompt_extra: []const u8 = "",
    /// The repository's own instructions, read from the working directory when
    /// the run starts. Null is the convention, `AGENTS.md`, and an empty list
    /// is the operator turning the read off: a repository that ships
    /// instructions should not reach a run whose operator said no.
    agents_files: ?[]const []const u8 = null,
    /// The provider settings the file named, empty when it named none. Each is
    /// one of the sources a run draws from, and the weakest: a `--flag` beats
    /// the environment variable, which beats the file. `api_key` is a secret
    /// written in the clear, so a file inside a workspace the model can read is
    /// not a place to put one.
    model: []const u8 = "",
    /// The model ids an ACP client may switch the session among, empty for
    /// only `model`. Each is non-empty and named once.
    models: []const []const u8 = &.{},
    model_limits: []const ModelLimits = &.{},
    model_limits_problem: ?[]const u8 = null,
    /// Ask the provider for model limits and ACP selector entries through
    /// `GET <base_url>/models`.
    discover_models: bool = false,
    /// Synchronous `fsync()` + directory sync on file edits and session logs.
    /// Default `false` uses the kernel writeback cache (nonblocking).
    fsync: bool = false,
    /// Opt-in built-in `fetch` tool for reading HTTP/HTTPS pages (SSRF-guarded).
    fetch: bool = false,
    /// Opt-in scoped `subagent` tool via self-exec (depth-capped, isolated context).
    subagent: bool = false,
    /// Opt-in background process manager (`bg_process` tool: start/logs/list/stop).
    bg_process: bool = false,
    /// Opt-in minimal HTTP client (`http` tool: GET/POST/PUT/DELETE/PATCH/HEAD).
    http: bool = false,
    /// Opt-in interactive clarification (`ask_user` tool; requires TTY / --repl).
    ask_user: bool = false,
    base_url: []const u8 = "",
    api_key: []const u8 = "",
    /// Optional reasoning level, overridden by the environment and CLI.
    reasoning_effort: []const u8 = "",
    /// Extra headers sent on every provider request, name then value, in the
    /// order written. Never one in `reserved_provider_headers`.
    headers: []const [2][]const u8 = &.{},
    impersonate: Impersonate = .none,
    /// The TTL of the cache markers on a Claude/Gemini request; null (`"off"`) sends none.
    prompt_cache: ?CacheTtl = .@"1h",
    /// Optional OpenRouter provider routing order and fallback toggle, for sticky
    /// upstream KV-cache routing across turns.
    provider_order: []const []const u8 = &.{},
    provider_fallbacks: ?bool = null,
    /// False turns off every tool's credentials-file refusal (`guard_credentials
    /// = false`), for a disposable container where the task itself handles keys.
    guard_credentials: bool = true,
    /// Attempts for retryable provider failures, including the first request.
    /// HTTP 429 is counted separately. At least 1.
    rate_limit_attempts: u32 = 16,
    /// The Fibonacci step between those attempts: the wait before attempt
    /// n + 1 is fib(n) times this (1, 1, 2, 3, 5, ... steps). At least 1.
    rate_limit_backoff_ms: u32 = 1000,
    /// Optional byte threshold above which oldest tool results are elided.
    /// Null uses the default soft limit. Valid range: 32 KiB ..= 64 MiB.
    conversation_soft_limit: ?usize = null,
    /// The skill directories the file named, or null when it named none and
    /// the default root applies. An empty list is a file that turned skills
    /// off, which is not the same statement as a file that did not mention
    /// them.
    skills: ?[]const []const u8 = null,
    /// The MCP servers the file declared, in the order the tables appear, then
    /// the remote presets it switched on.
    mcp: []const mcp_mod.Entry = &.{},
    /// The built-in tools the file switched off.
    disabled_tools: std.EnumSet(chat.Tool) = .empty,
    /// Preset settings, including endpoints retained while a preset is off.
    presets: std.EnumArray(mcp_mod.Preset, PresetSetting) = .initFill(.{}),
    /// The first `[tools.*]` mistake, which the run stops on: a tool left on
    /// or off by a misspelling is not a default anyone chose.
    tool_problem: ?ToolProblem = null,
    /// Commands denied from running via the bash tool.
    deny_commands: []const []const u8 = &.{},
    /// Sandbox configuration restricting writes outside the workspace.
    sandbox: Sandbox = .{},
    /// Lifecycle hook commands run around tool calls and session stop.
    hooks: Hooks = .{},
    /// Opt-in lightweight LSP diagnostics server (`[lsp]`).
    lsp: Lsp = .{},
    /// The first `[sandbox]` line the reader could not use, which the run stops
    /// on and which is not also `problem`: that one is reported as a default
    /// kept, and a run that does not start has kept nothing.
    ///
    /// This is the one table a line the reader cannot use does more than leave
    /// a default in force: the table exists to say how the run is confined, and
    /// every key in it decides the sandbox's state. `[sandbox] enable = true`
    /// and `enabled = "true"` are both an operator who asked for confinement
    /// and a run that would write anywhere, with only a line on stderr between
    /// them, in a run whose whole point is often that nobody is reading stderr.
    /// So it is asked about before the first turn, the way a `[tools.<name>]`
    /// table the run cannot honor is.
    sandbox_problem: ?Problem = null,
    /// The first line the reader could not use, if any.
    problem: ?Problem = null,

    /// Records a problem unless one was already recorded: the first line that
    /// could not be used is the one named, and the scan still runs to the end
    /// of the document so every line after it still applies.
    pub fn note(self: *Config, problem: Problem) void {
        if (self.problem == null) self.problem = problem;
    }

    /// Records a `[sandbox]` problem, which the run stops on. It is kept apart
    /// from `problem` rather than noted through it: that record is what the run
    /// turns into "keeping the default", and a table the run does not start on
    /// is the one thing that has not kept anything. The first problem is the
    /// one that stops it, as the first `problem` is the one named.
    pub fn sandboxRefusal(self: *Config, problem: Problem) void {
        if (self.sandbox_problem == null) self.sandbox_problem = problem;
    }
};

/// Workspace isolation / sandbox configuration.
pub const Sandbox = struct {
    enabled: bool = false,
    writable: []const []const u8 = &.{},
};

/// Lifecycle hook commands configured under `[hooks]`.
pub const Hooks = struct {
    pre_tool: ?[]const u8 = null,
    post_tool: ?[]const u8 = null,
    on_edit: ?[]const u8 = null,
    on_stop: ?[]const u8 = null,
    timeout_ms: u64 = 10_000,

    pub fn anyEnabled(self: Hooks) bool {
        return self.pre_tool != null or self.post_tool != null or self.on_edit != null or self.on_stop != null;
    }
};

/// Opt-in lightweight LSP diagnostics server configured under `[lsp]`.
pub const Lsp = struct {
    command: ?[]const u8 = null,
    timeout_ms: u32 = 10_000,

    pub fn isEnabled(self: Lsp) bool {
        return self.command != null;
    }
};

/// A `[tools.*]` line that stops the run. `name` is the section as written,
/// and `key` the key in it when it was the value that was wrong.
pub const ToolProblem = struct {
    name: []const u8,
    key: []const u8 = "",
    kind: enum { unknown_tool, bad_value, duplicate_table },
};

/// Every name `[tools.<name>]` takes, spelled for the message that names them.
pub const tool_names = blk: {
    var text: []const u8 = "";
    for (@typeInfo(chat.Tool).@"enum".field_names) |name| text = text ++ (if (text.len == 0) "" else ", ") ++ name;
    for (@typeInfo(mcp_mod.Preset).@"enum".field_names) |name| text = text ++ ", " ++ name;
    break :blk text;
};

/// What a `[tools.<name>]` table configures: a built-in, which has an `enabled`
/// switch and nothing else, or a remote preset, which has options.
const ToolTarget = union(enum) { builtin: chat.Tool, preset: mcp_mod.Preset };

fn toolTarget(name: []const u8) ?ToolTarget {
    if (chat.Tool.fromName(name)) |tool| return .{ .builtin = tool };
    if (std.meta.stringToEnum(mcp_mod.Preset, name)) |preset| return .{ .preset = preset };
    return null;
}

/// The options a preset table set. A preset is a third party's endpoint, and a call to
/// one carries the query the model built, so it is off until the file names it.
const PresetSetting = struct {
    enabled: bool = false,
    url: []const u8 = "",
    api_key_env: []const u8 = "",
    api_key_header: []const u8 = mcp_mod.default_key_header,
    timeout_s: u32 = mcp_mod.default_timeout_s,
};

/// The header every server table is opened with, which is what a `Problem`
/// names in place of a server whose name the file never gave. The same text
/// `server_dropped` already falls back to, so one spelling answers "which
/// table" for every problem about a server.
const mcp_header = "[[mcp]]";

/// Whether a `Problem` of this kind names a server rather than a key or a
/// table, so the key it carries is a server name and not a span of the file.
/// The four ways a table is checked and the two ways it is recorded are the
/// kinds that carry one.
fn namesServer(kind: Problem.Kind) bool {
    return switch (kind) {
        .bad_server, .bad_server_name, .mixed_server, .bad_url, .unusable_server, .duplicate_server, .server_dropped => true,
        .bad_value, .unknown_key, .duplicate_table, .list_truncated, .duplicate_key, .duplicate_untracked => false,
    };
}

/// A line of the config the reader could not use, so the caller can name it
/// instead of running with a setting the file did not ask for.
pub const Problem = struct {
    /// The key, table or entry as written in the file.
    key: []const u8,
    kind: Kind,
    /// The tool table a key was written in, for the keys only a preset table
    /// takes. Empty everywhere else: every other problem is about a top-level
    /// key, or names its own server in `key`.
    where: []const u8 = "",

    pub const Kind = enum {
        /// A key this file defines whose value names nothing it accepts.
        bad_value,
        /// A key this file does not define: a misspelling until proven
        /// otherwise.
        unknown_key,
        /// A table the file writes twice. Which of the two tables is in force
        /// is a property of the order they were pasted in, and the operator
        /// cannot tell from the file: `enabled = false` in one
        /// `[tools.<name>]` table and a later table saying `true` is a tool
        /// they meant to switch off and a run where it is on. A key written
        /// twice is not this: two lines for one key are read as the last of
        /// them, as they always have been.
        duplicate_table,
        /// A `[[mcp]]` table with neither a `command` nor a `url`, which is a
        /// server nothing can start.
        bad_server,
        /// A `[[mcp]]` table whose name is not one an exposed tool name can
        /// hold: it is half of every `mcp__<server>__<tool>` the model is
        /// offered.
        bad_server_name,
        /// A `[[mcp]]` table that says both forms, or that carries an option
        /// only the other form takes: a `url` beside a `command`, or a
        /// `timeout` on a table with no `url`. Neither form is run, so the
        /// settings the table did ask for are not in force either.
        mixed_server,
        /// A `[[mcp]]` table whose `url` is not one this run will POST to.
        /// Checked where it is read, because a server connected without a
        /// usable url finds out a turn later, in the middle of a tool call.
        bad_url,
        /// A `[[mcp]]` table carrying a value this reader could not use, so
        /// the server is dropped rather than started without it.
        unusable_server,
        /// Two `[[mcp]]` tables with the same name: their tools would collide
        /// on one exposed name.
        duplicate_server,
        /// A list this file declares more than once, whose values could not be
        /// joined, so the key holds only the values declared before the one
        /// that was lost.
        list_truncated,
        /// An MCP server that could not be recorded, so it and every server
        /// after it are not in this run at all. The key is the server's name,
        /// or the `[[mcp]]` header as written where the name was never read.
        server_dropped,
        /// A key written twice in the one table. The later value is the one
        /// in force — what the reader has always done — and the repetition
        /// is named, because a first line the file plainly meant is dropped
        /// without a word otherwise: `model = "a"` then `model = "b"` ran
        /// on `b` and said nothing about `a`.
        duplicate_key,
        /// A repetition this reader could not record, so a repeat declared
        /// later in the file reads as a first declaration and is not named.
        /// The last value still applies, as it always has; only the naming
        /// of the repetition is lost.
        duplicate_untracked,
    };
};

/// The section the lines after a header belong to.
const Section = enum { top, sandbox, hooks, lsp, mcp, tool, model_limits, other };

/// Whether `name` was already declared as a table in this file, recording it
/// when it was not. `[[mcp]]` is an array of tables and is not asked about
/// here; a key written twice is not a table written twice, and two lines for
/// one key stay the last-one-wins the reader has always done.
///
/// A hash set, not a scan: a file may declare many tables, and rescanning
/// every earlier header per header made parsing quadratic in the header
/// count over a 64K config. `getOrPut` answers both questions in one probe:
/// a found entry is the repetition, a new one is recorded. When the put
/// fails nothing is recorded, so the repetition is named untracked exactly
/// as the failed append named it.
fn writtenBefore(config: *Config, seen: *std.StringHashMap(void), name: []const u8) bool {
    const entry = seen.getOrPut(name) catch {
        // Unrecorded, a later declaration of this table reads as a first
        // one and the repetition is never named, so the loss is named here.
        config.note(.{ .key = name, .kind = .duplicate_untracked });
        return false;
    };
    return entry.found_existing;
}

/// Reads the document. Never fails: a document this reader cannot follow
/// whole is read as far as it can be, and the first line it could not use is
/// returned as `problem`.
pub fn parse(arena: std.mem.Allocator, text: []const u8) Config {
    var config: Config = .{};
    var section: Section = .top;
    var servers: std.ArrayList(Server) = .empty;
    var open: ?*Server = null;
    var presets: std.EnumArray(mcp_mod.Preset, PresetSetting) = .initFill(.{});
    var open_tool: ?ToolTarget = null;
    // `section:key` for every key already read in the table it belongs to,
    // so a repetition is named (see `duplicate_key`) while the later value
    // still applies as it always has.
    var seen_keys: std.StringHashMap(void) = .init(arena);
    var limits: std.ArrayList(ModelLimits) = .empty;
    var limit_models: std.StringHashMap(void) = .init(arena);
    var open_limits: ?*ModelLimits = null;
    // The tables the file has already declared. A table written twice is two
    // values for one setting and only the last of them is in force, which is
    // the shape of a file somebody edited by pasting a new table below the old
    // one: `enabled = false` in one `[tools.<name>]` table and a later table
    // saying `true` is a tool they meant to switch off and a run where it is
    // on. A key is not this. Two lines for one key in one table are read as the
    // last of them, which is what this reader has always done.
    var written_tables: std.StringHashMap(void) = .init(arena);

    var lines: Lines = .{ .rest = chat.stripBom(text) };
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            const header = tableName(line) orelse {
                // The line itself is what is named: it is a header this reader
                // cannot follow, and a reader told only "a table" would have to
                // search the file for which one.
                config.note(.{ .key = line, .kind = .unknown_key });
                section = .other;
                open = null;
                open_tool = null;
                continue;
            };
            open_tool = null;
            // The header predicates the dispatch below asks again: read once
            // here, they are asked once, where the duplicate test and the
            // dispatch each asked `startsWith`/`eql` over the same name on
            // the same header line. Both are pure functions of `header.name`,
            // so the booleans are byte-for-byte the same answers.
            const is_model_limits = std.mem.startsWith(u8, header.name, "model_limits.") or std.mem.eql(u8, header.name, "model_limits");
            const is_sandbox = std.mem.eql(u8, header.name, "sandbox");
            const is_hooks = std.mem.eql(u8, header.name, "hooks");
            const is_lsp = std.mem.eql(u8, header.name, "lsp");
            const is_tools = std.mem.eql(u8, header.name, "tools") or std.mem.startsWith(u8, header.name, "tools.");
            // A table declared twice says two things about one setting, and only
            // the last of them is in force. `[[mcp]]` is an array of tables, so
            // repeating it is how a file declares a second server, and two
            // servers with one name are caught where the servers are read; a
            // `model_limits` table is held to one per model in the same place.
            if (!header.array and !std.mem.startsWith(u8, header.name, "model_limits")) {
                if (writtenBefore(&config, &written_tables, header.name)) {
                    if (is_sandbox) {
                        config.sandboxRefusal(.{ .key = line, .kind = .duplicate_table });
                    } else if (std.mem.startsWith(u8, header.name, "tools.") and toolTarget(header.name["tools.".len..]) != null) {
                        if (config.tool_problem == null) config.tool_problem = .{ .name = header.name["tools.".len..], .kind = .duplicate_table };
                    } else {
                        config.note(.{ .key = line, .kind = .duplicate_table });
                    }
                }
            }
            if (is_sandbox) {
                section = .sandbox;
            } else if (is_hooks) {
                open = null;
                if (header.array) {
                    config.note(.{ .key = line, .kind = .unknown_key });
                    section = .other;
                } else {
                    section = .hooks;
                }
            } else if (is_lsp) {
                open = null;
                if (header.array) {
                    config.note(.{ .key = line, .kind = .unknown_key });
                    section = .other;
                } else {
                    section = .lsp;
                }
            } else if (is_model_limits) {
                open = null;
                section = .other;
                open_limits = openModelLimits(arena, &limits, &limit_models, header) catch null;
                if (open_limits == null) {
                    if (config.model_limits_problem == null) config.model_limits_problem = header.name;
                } else {
                    section = .model_limits;
                }
            } else if (std.mem.eql(u8, header.name, "mcp") and header.array) {
                servers.append(arena, .{}) catch {
                    // The header is what is named, for the reason the header
                    // this reader cannot follow is: a server the operator
                    // wrote down that this run does not start reads from
                    // outside as one that was never configured.
                    config.note(.{ .key = line, .kind = .server_dropped });
                    section = .other;
                    open = null;
                    continue;
                };
                open = &servers.items[servers.items.len - 1];
                section = .mcp;
            } else if (std.mem.eql(u8, header.name, "mcp")) {
                // `[mcp]` where the servers are declared as `[[mcp]]`, one
                // bracket short. Passed over as somebody else's table it takes
                // every key under it with it, so a file that declares its
                // servers this way starts a run with none of them and nothing
                // says so: the tools they contributed are simply absent from
                // the schema, which is a missing tool rather than a failure.
                config.note(.{ .key = line, .kind = .unknown_key });
                section = .other;
                open = null;
            } else if (is_tools) {
                // Every name here is one the run acts on, so a name this build
                // does not have stops it rather than leaving a tool as it was.
                const name = if (header.name.len > "tools.".len) header.name["tools.".len..] else "";
                section = .other;
                open = null;
                if (header.array) {
                    config.note(.{ .key = line, .kind = .unknown_key });
                } else if (toolTarget(name)) |target| {
                    section = .tool;
                    open_tool = target;
                } else if (config.tool_problem == null) {
                    config.tool_problem = .{ .name = name, .kind = .unknown_tool };
                }
            } else if (std.mem.eql(u8, header.name, "style") or std.mem.eql(u8, header.name, "commands") or std.mem.eql(u8, header.name, "command_filter")) {
                // Tables this file no longer reads. Passed over as somebody
                // else's, they would leave a setting the file asked for, a deny
                // list among them, silently unapplied, so they are named.
                config.note(.{ .key = line, .kind = .unknown_key });
                section = .other;
                open = null;
            } else {
                // A table that is not ours is somebody else's keys: the file
                // may hold sections this build knows nothing about, and
                // naming every key under them would make a newer config
                // unusable on an older binary.
                section = .other;
                open = null;
            }
            continue;
        }
        if (section == .other) continue;
        if (section == .model_limits) {
            if (!modelLimitKey(open_limits.?, line) and config.model_limits_problem == null)
                config.model_limits_problem = open_limits.?.model;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            config.note(.{ .key = line, .kind = .unknown_key });
            continue;
        };
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (key.len == 0) continue;
        const value_text = std.mem.trim(u8, line[eq + 1 ..], " \t");
        const value = completedValue(arena, &lines, value_text) orelse {
            config.note(.{ .key = key, .kind = .bad_value });
            continue;
        };
        {
            // Only a top-level repetition is named (see below), so only a
            // top-level key is recorded: keys in other sections are read by
            // no comparison and owe no probe. One hash probe answers both
            // questions: a found entry is the repetition, and the put that
            // records a new key is the allocation whose failure
            // `duplicate_untracked` names. The qualified `:{key}` spelling
            // is gone: the top is always one table, so the bare key is the
            // whole identity, and printing it per line paid an allocation
            // (retained in the run arena) for a prefix nothing compared.
            // On that print's failure the bare key was recorded instead,
            // which collides only with a key literally spelled `:{key}`;
            // recording the bare key always makes the common case exact.
            if (section == .top) {
                const entry = seen_keys.getOrPut(key) catch blk: {
                    // Unrecorded, a later line for this key reads as a first
                    // one and the repetition is never named, so the loss is
                    // named here (beyond a first problem).
                    config.note(.{ .key = key, .kind = .duplicate_untracked });
                    break :blk null;
                };
                if (entry) |e| if (e.found_existing)
                    config.note(.{ .key = key, .kind = .duplicate_key });
            }
        }

        switch (section) {
            .top => topKey(&config, arena, &lines, key, value),
            .sandbox => sandboxOnly(&config, arena, key, value),
            .hooks => hooksKey(&config, arena, key, value),
            .lsp => lspKey(&config, arena, key, value),
            .mcp => if (open) |server| serverKey(&config, arena, server, key, value),
            .tool => if (open_tool) |target| toolKey(arena, &config, target, &presets, key, value),
            // The `.other` lines are already past the guard above, so there is
            // no section left to dispatch on here.
            .model_limits, .other => unreachable,
        }
    }

    for (std.enums.values(mcp_mod.Preset)) |preset| {
        const setting = presets.get(preset);
        if (!setting.enabled) continue;
        servers.append(arena, .{ .entry = .{
            .name = @tagName(preset),
            .url = if (setting.url.len != 0) setting.url else preset.url(),
            .api_key_env = setting.api_key_env,
            .api_key_header = setting.api_key_header,
            .timeout_s = setting.timeout_s,
        } }) catch {
            // A preset the file left enabled and this run cannot record is a
            // server whose tools are missing from every request, and the file
            // said nothing about it, so the preset is named here.
            config.note(.{ .key = @tagName(preset), .kind = .server_dropped });
            break;
        };
    }

    var entries: std.ArrayList(mcp_mod.Entry) = .empty;
    // Kept server names, for the duplicate check below: one probe per
    // server rather than a scan of every kept entry, which made a file
    // with many `[[mcp]]` tables quadratic in the table count.
    var kept_names: std.StringHashMap(void) = .init(arena);
    for (servers.items) |server| {
        // The name is half of every exposed tool name, so it is held to the
        // rule the server's own tool names are held to: `mcp__<server>__<tool>`
        // is what the model is offered, and a space or a `__` in the server
        // half makes a name no provider accepts and no model can spell.
        // One form or the other, whole: a `command` with a `url`, or with the
        // options only a `url` takes, is a table that says two things.
        //
        // Each way a table fails those checks is its own kind, and each names
        // the server it is about. They were one, reading "no usable name or
        // command", which is false of a table carrying both and sent a reader
        // looking for a name and a command the file already had; a file with
        // several tables named none of them, so the only way to find the
        // skipped one was to delete tables until the tools came back.
        const e = server.entry;
        // The name as the file spelled it, so a file with several tables says
        // which one was skipped. A table whose name was never read has none,
        // and the header is the text a reader searching the file looks for.
        const named = if (e.name.len != 0) e.name else mcp_header;
        const local = e.command.len != 0;
        const remote = e.url.len != 0;
        if (!mcp_mod.validName(e.name)) {
            config.note(.{ .key = named, .kind = .bad_server_name });
            continue;
        }
        if (server.invalid) {
            config.note(.{ .key = named, .kind = .unusable_server });
            continue;
        }
        if (!local and !remote) {
            config.note(.{ .key = named, .kind = .bad_server });
            continue;
        }
        if (remote) {
            if (local or server.local_key_set) {
                config.note(.{ .key = named, .kind = .mixed_server });
                continue;
            }
            if (!mcp_mod.validUrl(e.url)) {
                config.note(.{ .key = named, .kind = .bad_url });
                continue;
            }
        } else if (server.remote_key_set) {
            config.note(.{ .key = named, .kind = .mixed_server });
            continue;
        }
        // One probe names a duplicate; recording the name here, before the
        // append below, is what makes the next table the duplicate. A
        // failed record leaves the name unrecorded, so a later namesake
        // reads as first -- the same loss the failed append named
        // `server_dropped` for this table, and no worse: the entry below
        // still fails on the same allocation.
        const name_entry = kept_names.getOrPut(e.name) catch {
            config.note(.{ .key = e.name, .kind = .server_dropped });
            break;
        };
        if (name_entry.found_existing) {
            config.note(.{ .key = e.name, .kind = .duplicate_server });
            continue;
        }
        // A server that survived every check above and still could not be
        // copied is a server this run does not start, and each check above
        // names the server it skipped. This one is named the same way.
        entries.append(arena, e) catch {
            config.note(.{ .key = e.name, .kind = .server_dropped });
            break;
        };
    }
    config.mcp = entries.items;
    config.presets = presets;
    config.model_limits = limits.items;
    for (limits.items) |entry| {
        if (config.model_limits_problem != null) break;
        if (entry.context_window == null and entry.max_tokens == null and entry.compaction_ratio == null)
            config.model_limits_problem = entry.model;
        if (entry.context_window) |window| {
            if (window < 2 or (entry.max_tokens orelse 0) >= window) config.model_limits_problem = entry.model;
            // The ratio bound in `modelLimitKey` only proves a whole
            // trigger token at the largest window accepted here; paired
            // with this entry's own window a small ratio still floors to
            // a zero trigger (`window = 2` at 0.4, `100000` at 2.4e-10),
            // and a zero trigger compacts on any nonzero estimate. The
            // check is the consumer's own scaled arithmetic on this
            // window, widened so the product cannot wrap.
            if (entry.compaction_ratio) |ratio| {
                const scaled: u64 = @intFromFloat(@round(ratio * 1e15));
                if ((@as(u128, window) * scaled) < 1_000_000_000_000_000) config.model_limits_problem = entry.model;
            }
        }
    }
    return config;
}

fn openModelLimits(arena: std.mem.Allocator, limits: *std.ArrayList(ModelLimits), limit_models: *std.StringHashMap(void), header: Header) error{OutOfMemory}!?*ModelLimits {
    if (header.array or !std.mem.startsWith(u8, header.name, "model_limits.")) return null;
    const name = std.mem.trim(u8, header.name["model_limits.".len..], " \t");
    if (name.len == 0) return null;
    const model = if (name[0] == '"' or name[0] == '\'') quoted: {
        const end = (if (name[0] == '"') closingQuote(name) else std.mem.indexOfScalarPos(u8, name, 1, '\'')) orelse return null;
        if (end != name.len - 1) return null;
        break :quoted unquote(arena, name) orelse return null;
    } else bare: {
        // A TOML bare key: ASCII letters, digits, `_` and `-`.
        for (name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return null;
        }
        break :bare name;
    };
    if (model.len == 0) return null;
    for (model) |byte| {
        if (byte <= ' ' or byte == 0x7f) return null;
    }
    // One probe for the one-per-model rule, rather than a scan of every
    // limit opened so far. A failed record refuses the table the way the
    // failed append below refused it: the caller names the header.
    const entry = limit_models.getOrPut(model) catch return null;
    if (entry.found_existing) return null;
    try limits.append(arena, .{ .model = model });
    return &limits.items[limits.items.len - 1];
}

fn modelLimitKey(limits: *ModelLimits, line: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return false;
    const key = std.mem.trim(u8, line[0..eq], " \t");
    const value = std.mem.trim(u8, stripComment(line[eq + 1 ..]), " \t");
    if (std.mem.eql(u8, key, "compaction_ratio")) {
        if (limits.compaction_ratio != null) return false;
        // A decimal ratio only, as `parseDecimalU32` spells an integer:
        // `parseFloat` also takes a hex float (`0x1p-1`, `+0x1p-1`), an
        // infinity and TOML underscores (`0.8_5`), and a leading zero (`01.0`)
        // where token limits refuse one -- none is a ratio spelling this
        // reader accepts, and the range check below is not a spelling check.
        if (!validDecimalRatio(value)) return false;
        const ratio = std.fmt.parseFloat(f64, value) catch return false;
        // Normal, and large enough to name a whole token in some window
        // this reader accepts: a subnormal ratio (1e-320, 5e-324) -- or
        // a normal one below the bound -- passes `> 0` but the consumer
        // scales it by 10^15 and floors `window * scaled / 10^15`, so
        // every window compacted at 0 -- the spelled ratio silently
        // became no compaction trigger at all. The bound is the
        // consumer's own arithmetic at the largest window accepted
        // here: the smallest scaled value with
        // `maxInt(u32) * scaled >= 10^15`, mirrored so the refusal is
        // named here, where the config problem is named, not there.
        // (Half of one scaled unit -- 5e-16 -- is not enough: it scales
        // to 1, and `window * 1 / 10^15` floors to 0 at every window.)
        const min_scaled: u64 = (1_000_000_000_000_000 + std.math.maxInt(u32) - 1) / std.math.maxInt(u32);
        if (!(ratio <= 1) or !std.math.isNormal(ratio) or @round(ratio * 1e15) < @as(f64, @floatFromInt(min_scaled))) return false;
        limits.compaction_ratio = ratio;
        return true;
    }
    const target = if (std.mem.eql(u8, key, "context_window"))
        &limits.context_window
    else if (std.mem.eql(u8, key, "max_tokens"))
        &limits.max_tokens
    else
        return false;
    if (target.* != null) return false;
    const number = parseDecimalU32(value) orelse return false;
    if (number == 0) return false;
    target.* = number;
    return true;
}

/// Whether `text` spells a decimal ratio the way `parseDecimalU32` spells an
/// integer: digits with at most one dot and an optional exponent, no sign, no
/// underscores, no leading zero on a multi-digit integer part, and a nonzero
/// mantissa digit so `0.0` and `0e5` stay refused by meaning, not by spelling.
/// The range check on the parsed value is the authority on the value; this
/// only keeps `parseFloat`'s other spellings (hex, infinity, underscores)
/// from being read as a decimal ratio.
fn validDecimalRatio(text: []const u8) bool {
    if (text.len == 0) return false;
    var i: usize = 0;
    var int_digits: usize = 0;
    var leading_zero = false;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
        if (int_digits == 0 and text[i] == '0') leading_zero = true;
        int_digits += 1;
    }
    if (int_digits == 0) return false;
    // No early bound on the integer part's width: `10e-1` is 1 and
    // `25e-2` is 0.25, and the caller's range check on the parsed value
    // refuses a mantissa-plus-exponent that lands outside (0, 1].
    if (leading_zero and int_digits != 1) return false;
    var mantissa_nonzero = text[0] != '0';
    if (i < text.len and text[i] == '.') {
        i += 1;
        var frac_digits: usize = 0;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
            if (text[i] != '0') mantissa_nonzero = true;
            frac_digits += 1;
        }
        if (frac_digits == 0) return false;
    }
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        i += 1;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
        var exp_digits: usize = 0;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) exp_digits += 1;
        if (exp_digits == 0) return false;
    }
    return i == text.len and mantissa_nonzero;
}

/// A key at the top of the file, outside any table: `system_prompt_extra`,
/// `agents_files`, `model`, `models`, `discover_models`, `base_url`, `api_key`, `reasoning_effort`,
/// `headers`, `impersonate`, `prompt_cache`, `rate_limit_attempts`, `rate_limit_backoff_ms`,
/// `skills` and `deny_commands`.
/// `lines` is what
/// follows this one, for the value that runs over several.
fn topKey(config: *Config, arena: std.mem.Allocator, lines: *Lines, key: []const u8, value_text: []const u8) void {
    if (std.mem.eql(u8, key, "system_prompt_extra")) {
        const text = promptString(arena, lines, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        if (text.len > max_system_prompt_extra_bytes) return config.note(.{ .key = key, .kind = .bad_value });
        config.system_prompt_extra = text;
        return;
    }
    if (std.mem.eql(u8, key, "agents_files")) {
        const paths = stringArray(arena, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        for (paths) |path| {
            if (path.len > max_agents_path_bytes)
                return config.note(.{ .key = key, .kind = .bad_value });
        }
        config.agents_files = paths;
        return;
    }
    if (std.mem.eql(u8, key, "model")) return topString(arena, config, key, value_text, &config.model);
    if (std.mem.eql(u8, key, "models")) {
        var quoted_empty = false;
        const ids = stringArrayMarked(arena, value_text, &quoted_empty) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        if (quoted_empty) return config.note(.{ .key = key, .kind = .bad_value });
        // Each entry trimmed in-place the way `model` is: `ids` is freshly
        // allocated by `stringArrayMarked`, so no extra copy is needed.
        for (ids) |*id| {
            id.* = std.mem.trim(u8, id.*, " \t\r\n");
            if (id.len == 0) return config.note(.{ .key = key, .kind = .bad_value });
        }
        // One probe per id rather than a scan of every earlier id: a long
        // `models` list made the duplicate check quadratic. A failed probe
        // refuses the value, as the bad-value return above refuses any id
        // this reader cannot hold whole.
        var seen_ids: std.StringHashMap(void) = .init(arena);
        for (ids) |id| {
            const entry = seen_ids.getOrPut(id) catch return config.note(.{ .key = key, .kind = .bad_value });
            if (entry.found_existing) return config.note(.{ .key = key, .kind = .bad_value });
        }
        config.models = ids;
        return;
    }
    if (std.mem.eql(u8, key, "discover_models")) {
        config.discover_models = parseBool(value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "fsync")) {
        config.fsync = parseBool(value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "fetch")) {
        config.fetch = parseBool(value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "subagent")) {
        config.subagent = parseBool(value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "bg_process")) {
        config.bg_process = parseBool(value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "http")) {
        config.http = parseBool(value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "ask_user")) {
        config.ask_user = parseBool(value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "base_url")) return topString(arena, config, key, value_text, &config.base_url);
    if (std.mem.eql(u8, key, "api_key")) return topString(arena, config, key, value_text, &config.api_key);
    if (std.mem.eql(u8, key, "reasoning_effort")) return topString(arena, config, key, value_text, &config.reasoning_effort);
    if (std.mem.eql(u8, key, "headers")) {
        config.headers = providerHeaders(arena, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "impersonate")) {
        const name = unquote(arena, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        config.impersonate = std.meta.stringToEnum(Impersonate, name) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "prompt_cache")) {
        const name = unquote(arena, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        config.prompt_cache = if (std.mem.eql(u8, name, "off"))
            null
        else
            std.meta.stringToEnum(CacheTtl, name) orelse
                return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "provider_order")) {
        var quoted_empty = false;
        const names = stringArrayMarked(arena, value_text, &quoted_empty) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        if (quoted_empty) return config.note(.{ .key = key, .kind = .bad_value });
        for (names) |*name| {
            name.* = std.mem.trim(u8, name.*, " \t\r\n");
            if (name.len == 0) return config.note(.{ .key = key, .kind = .bad_value });
        }
        config.provider_order = names;
        return;
    }
    if (std.mem.eql(u8, key, "guard_credentials")) {
        config.guard_credentials = parseBool(value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "provider_fallbacks")) {
        config.provider_fallbacks = parseBool(value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    const rate_limit_target: ?*u32 = if (std.mem.eql(u8, key, "rate_limit_attempts"))
        &config.rate_limit_attempts
    else if (std.mem.eql(u8, key, "rate_limit_backoff_ms"))
        &config.rate_limit_backoff_ms
    else
        null;
    if (rate_limit_target) |target| {
        const number = parseDecimalU32(std.mem.trim(u8, stripComment(value_text), " \t")) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        if (number == 0) return config.note(.{ .key = key, .kind = .bad_value });
        target.* = number;
        return;
    }
    if (std.mem.eql(u8, key, "conversation_soft_limit")) {
        const number = parseDecimalU32(std.mem.trim(u8, stripComment(value_text), " \t")) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        if (number < 32 * 1024 or number > 64 * 1024 * 1024)
            return config.note(.{ .key = key, .kind = .bad_value });
        config.conversation_soft_limit = number;
        return;
    }
    if (std.mem.eql(u8, key, "skills")) {
        const dirs = stringArray(arena, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        config.skills = dirs;
        return;
    }
    if (std.mem.eql(u8, key, "deny_commands")) {
        const list = stringArray(arena, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        addDenyCommands(config, arena, list);
        return;
    }
    config.note(.{ .key = key, .kind = .unknown_key });
}

/// A top-level key whose value is one string: `model`, `base_url` and
/// `api_key`. Quoted or not is not the point; a value this reader cannot see
/// the end of is, because none of the three has a useful default to fall back
/// to silently.
fn topString(arena: std.mem.Allocator, config: *Config, key: []const u8, value_text: []const u8, out: *[]const u8) void {
    const value = stringValue(arena, value_text) orelse
        return config.note(.{ .key = key, .kind = .bad_value });
    // Trimmed the way an environment value is (`MICROAGENT_MODEL='  m  '`
    // resolves to `m`): a padded model, key or url in the file reached the
    // wire with its padding, and a value of only whitespace read as unset
    // here and as a one-space model id on the wire.
    out.* = std.mem.trim(u8, value, " \t\r\n");
}

/// One quoted string, or null when the text is not one: empty, bare, a number,
/// a quote with no closing quote, or an escape `unquote` cannot resolve.
fn stringValue(arena: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    const text = std.mem.trim(u8, raw, " \t");
    if (text.len < 2) return null;
    if (text[0] != '"' and text[0] != '\'') return null;
    const value = unquote(arena, text) orelse return null;
    if (value.len == text.len) return null;
    return value;
}

/// A key under `[sandbox]`. Every problem here reaches `sandbox_problem`, which
/// is what stops the run, rather than `problem`, which is a default kept: a
/// table the run cannot honor is a run that would go on unconfined. See the
/// field's comment for why this table and no other.
fn sandboxOnly(config: *Config, arena: std.mem.Allocator, key: []const u8, value_text: []const u8) void {
    if (std.mem.eql(u8, key, "enabled")) {
        if (parseBool(value_text)) |b| {
            config.sandbox.enabled = b;
            return;
        }
        return config.sandboxRefusal(.{ .key = key, .kind = .bad_value });
    }
    if (std.mem.eql(u8, key, "writable")) {
        const list = stringArray(arena, value_text) orelse
            return config.sandboxRefusal(.{ .key = key, .kind = .bad_value });
        addSandboxWritable(config, arena, list);
        return;
    }
    config.sandboxRefusal(.{ .key = key, .kind = .unknown_key });
}

/// A key under `[hooks]`. Cold and out-of-line so default configs without
/// `[hooks]` do not pull its parsing logic into the hot text pages.
noinline fn hooksKey(config: *Config, arena: std.mem.Allocator, key: []const u8, value_text: []const u8) void {
    @branchHint(.cold);
    const target: ?*?[]const u8 = if (std.mem.eql(u8, key, "pre_tool"))
        &config.hooks.pre_tool
    else if (std.mem.eql(u8, key, "post_tool"))
        &config.hooks.post_tool
    else if (std.mem.eql(u8, key, "on_edit"))
        &config.hooks.on_edit
    else if (std.mem.eql(u8, key, "on_stop"))
        &config.hooks.on_stop
    else
        null;
    if (target) |slot| {
        const value = stringValue(arena, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        if (std.mem.indexOfScalar(u8, value, 0) != null)
            return config.note(.{ .key = key, .kind = .bad_value });
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        slot.* = if (trimmed.len == 0) null else trimmed;
        return;
    }
    if (std.mem.eql(u8, key, "timeout_ms")) {
        const raw = std.mem.trim(u8, stripComment(value_text), " \t");
        const number = parseDecimalU32(raw) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        if (number < 100 or number > 60_000)
            return config.note(.{ .key = key, .kind = .bad_value });
        config.hooks.timeout_ms = number;
        return;
    }
    config.note(.{ .key = key, .kind = .unknown_key });
}

/// A key under `[lsp]`. Cold and out-of-line so default configs without `[lsp]`
/// do not pull its parsing logic into the hot text pages.
noinline fn lspKey(config: *Config, arena: std.mem.Allocator, key: []const u8, value_text: []const u8) void {
    @branchHint(.cold);
    if (std.mem.eql(u8, key, "command")) {
        const value = stringValue(arena, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        if (std.mem.indexOfScalar(u8, value, 0) != null)
            return config.note(.{ .key = key, .kind = .bad_value });
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        config.lsp.command = if (trimmed.len == 0) null else trimmed;
        return;
    }
    if (std.mem.eql(u8, key, "timeout_ms")) {
        const raw = std.mem.trim(u8, stripComment(value_text), " \t");
        const number = parseDecimalU32(raw) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        if (number < 100 or number > 60_000)
            return config.note(.{ .key = key, .kind = .bad_value });
        config.lsp.timeout_ms = number;
        return;
    }
    config.note(.{ .key = key, .kind = .unknown_key });
}

fn addSandboxWritable(config: *Config, arena: std.mem.Allocator, list: []const []const u8) void {
    if (list.len == 0) return;
    config.sandbox.writable = addToList(config, arena, "writable", config.sandbox.writable, list);
}

/// A list this file may declare more than once, joined rather than replaced.
///
/// The join is a copy, so it can fail where the file itself did not, and a
/// failure here used to leave the key holding the values declared before it
/// with nothing said. That is the quiet kind of wrong this reader is for
/// everywhere else: `deny_commands` short by one entry is a command the
/// operator denied and the run then allows, and a `writable` list short by one
/// is a directory the run refuses to write to. The earlier values stay, and
/// the key is named, so the run says which list is short rather than behaving
/// as if the file had not declared it.
fn addToList(
    config: *Config,
    arena: std.mem.Allocator,
    key: []const u8,
    existing: []const []const u8,
    list: []const []const u8,
) []const []const u8 {
    if (existing.len == 0) return list;
    if (list.len == 0) return existing;
    const total = std.math.add(usize, existing.len, list.len) catch {
        config.note(.{ .key = key, .kind = .list_truncated });
        return existing;
    };
    const merged = arena.alloc([]const u8, total) catch {
        config.note(.{ .key = key, .kind = .list_truncated });
        return existing;
    };
    @memcpy(merged[0..existing.len], existing);
    @memcpy(merged[existing.len..], list);
    return merged;
}

/// A TOML decimal integer in the file's grammar, read as `u32`: an optional
/// sign, then digits with single underscores between them, and no leading
/// zero. The generic parser takes `010` as decimal 10, a spelling the
/// file's grammar does not hold, so both halves are settled here, where
/// every decimal key in the file goes through the one spelling. Null is a
/// value this reader cannot use.
fn parseDecimalU32(raw: []const u8) ?u32 {
    const negative = raw.len != 0 and raw[0] == '-';
    const digits = if (raw.len != 0 and (raw[0] == '+' or raw[0] == '-')) raw[1..] else raw;
    if (digits.len == 0 or digits.len > 1 and digits[0] == '0') return null;
    // One pass validates the spelling and accumulates the value, where
    // validating and then `parseInt`-ing rescanned every byte: the
    // accumulation refuses overflow as the parse did (`-1` overflows a
    // `u32` parse, so a negative spelling refuses unless it is zero), and
    // a trailing underscore the accumulation alone would miss is refused
    // by the `prev_underscore` at the end. One underscore at most between
    // digits: not first, not last, not doubled.
    var prev_underscore = true;
    var value: u32 = 0;
    for (digits, 0..) |byte, i| {
        if (byte == '_') {
            if (prev_underscore or i + 1 == digits.len) return null;
        } else if (!std.ascii.isDigit(byte)) {
            return null;
        } else {
            const digit: u32 = byte - '0';
            if (value > (std.math.maxInt(u32) - digit) / 10) return null;
            value = value * 10 + digit;
        }
        prev_underscore = byte == '_';
    }
    if (prev_underscore) return null;
    if (negative and value != 0) return null;
    return value;
}

/// The TOML booleans, `true` and `false`, and nothing else.
fn parseBool(raw: []const u8) ?bool {
    const text = std.mem.trim(u8, stripComment(raw), " \t\r\n");
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    return null;
}

fn addDenyCommands(config: *Config, arena: std.mem.Allocator, list: []const []const u8) void {
    if (list.len == 0) return;
    config.deny_commands = addToList(config, arena, "deny_commands", config.deny_commands, list);
}

/// One line inside an open `[[mcp]]` table.
fn serverKey(config: *Config, arena: std.mem.Allocator, server: *Server, key: []const u8, value_text: []const u8) void {
    const e = &server.entry;
    if (std.mem.eql(u8, key, "name")) {
        e.name = unquote(arena, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "command")) {
        e.command = unquote(arena, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "args")) {
        server.local_key_set = true;
        e.args = stringArray(arena, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    if (std.mem.eql(u8, key, "env")) {
        server.local_key_set = true;
        // A table the reader cannot turn into an environment the child process
        // can hold drops the server, the way a remote option it cannot use
        // does: a spawn carrying a name with a `=` or a NUL in it either
        // asserts the run down or hands the server a variable it never asked
        // for, and neither is a server this configuration declared.
        e.env = inlineTable(arena, value_text) orelse {
            server.invalid = true;
            return config.note(.{ .key = key, .kind = .bad_value });
        };
        return;
    }
    if (std.mem.eql(u8, key, "url")) {
        e.url = unquote(arena, value_text) orelse
            return config.note(.{ .key = key, .kind = .bad_value });
        return;
    }
    // The options a remote server takes are checked as they are read. A
    // server given a key it cannot use is dropped, not connected without one.
    if (remoteOption(arena, &e.api_key_env, &e.api_key_header, &e.timeout_s, key, value_text)) |usable| {
        server.remote_key_set = true;
        if (!usable) server.invalid = true;
        return;
    }
    config.note(.{ .key = key, .kind = .unknown_key });
}

/// The three options a remote server takes, in a `[[mcp]]` table or a preset
/// table. Null when `key` is not one of them, false when the value is not
/// usable. A named key variable is a name, never a key: what is stored is the
/// variable to read.
fn remoteOption(arena: std.mem.Allocator, api_key_env: *[]const u8, api_key_header: *[]const u8, timeout_s: *u32, key: []const u8, value_text: []const u8) ?bool {
    const known = std.mem.eql(u8, key, "api_key_env") or
        std.mem.eql(u8, key, "api_key_header") or
        std.mem.eql(u8, key, "timeout");
    // The key is settled before the value is read. A value read first reported
    // a bad value for a key the table never named, so a misspelled remote key
    // was a dropped server and the misspelling was never said.
    if (!known) return null;
    const value = std.mem.trim(u8, unquote(arena, value_text) orelse return false, " \t");
    if (std.mem.eql(u8, key, "api_key_env")) {
        if (value.len != 0 and !mcp_mod.validEnvName(value)) return false;
        api_key_env.* = value;
        return true;
    }
    if (std.mem.eql(u8, key, "api_key_header")) {
        if (!mcp_mod.validHeaderName(value)) return false;
        api_key_header.* = value;
        return true;
    }
    const seconds = parseDecimalU32(value) orelse return false;
    if (seconds == 0 or seconds > mcp_mod.max_timeout_s) return false;
    timeout_s.* = seconds;
    return true;
}

/// One line inside an open `[tools.<name>]` table. Every problem here is one
/// the run stops on except a key the table does not have, which is noted like
/// any other unknown key.
fn toolKey(arena: std.mem.Allocator, config: *Config, target: ToolTarget, presets: *std.EnumArray(mcp_mod.Preset, PresetSetting), key: []const u8, value_text: []const u8) void {
    const name = switch (target) {
        .builtin => |tool| tool.name(),
        .preset => |preset| @tagName(preset),
    };
    const usable: bool = ok: {
        if (std.mem.eql(u8, key, "enabled")) {
            const on = parseBool(value_text) orelse break :ok false;
            switch (target) {
                .builtin => |tool| config.disabled_tools.setPresent(tool, !on),
                .preset => |preset| presets.getPtr(preset).enabled = on,
            }
            break :ok true;
        }
        const preset = switch (target) {
            .preset => |p| p,
            // `url`, `api_key_env`, `api_key_header` and `timeout` belong to a
            // preset alone, and a built-in has no endpoint to point them at. It
            // is the same case as a `[tools.bash] url = ...`, which was already
            // stopped on, and the same line for an unknown key: it went into
            // the file meaning something this table does not take, so it is
            // named rather than silently dropped, which is what a reader
            // looking for the reason a run is not confined to the root they
            // configured is otherwise left with.
            .builtin => |tool| return config.note(.{
                .key = key,
                .kind = .unknown_key,
                .where = tool.name(),
            }),
        };
        const setting = presets.getPtr(preset);
        if (std.mem.eql(u8, key, "url")) {
            const url = unquote(arena, value_text) orelse break :ok false;
            if (!mcp_mod.validUrl(url)) break :ok false;
            setting.url = url;
            break :ok true;
        }
        // The same line for a key the table has no use for, which names the
        // table it was written in: a reader looking for the reason a setting
        // did nothing needs to be told which table to move it to.
        break :ok remoteOption(arena, &setting.api_key_env, &setting.api_key_header, &setting.timeout_s, key, value_text) orelse
            return config.note(.{ .key = key, .kind = .unknown_key, .where = name });
    };
    if (usable or config.tool_problem != null) return;
    config.tool_problem = .{ .name = name, .key = key, .kind = .bad_value };
}

/// The name and shape of a table header line, which the caller has already
/// found opens with `[`. `[[mcp]]` is an array of tables and `[tools.x]` is a
/// single one, so which brackets were written is part of what is read.
const Header = struct { name: []const u8, array: bool };

fn tableName(line: []const u8) ?Header {
    const array = std.mem.startsWith(u8, line, "[[");
    const open_at: usize = if (array) 2 else 1;
    // The bracket that closes the header is the last one the header itself
    // carries, and a `#` comment trails a header the way it trails a key, so
    // the comment comes off first: `[tools.ast] # off ] per the review` closed
    // at the bracket in the comment, and the name after it was not a comment
    // and not empty, so the whole table was reported as a key this file does
    // not use and every setting under it was dropped in silence.
    const header = std.mem.trim(u8, stripComment(line), " \t\r");
    const close = std.mem.lastIndexOfScalar(u8, header, ']') orelse return null;
    // The name ends before the bracket that closes it: one for a single table,
    // and two for an array, whose inner bracket is part of the header and not
    // of the name.
    const name_end = if (array) blk: {
        if (close == 0 or header[close - 1] != ']') return null;
        break :blk close - 1;
    } else close;
    if (name_end < open_at) return null;
    if (std.mem.trim(u8, header[close + 1 ..], " \t").len != 0) return null;
    const name = std.mem.trim(u8, header[open_at..name_end], " \t");
    if (name.len == 0) return null;
    return .{ .name = name, .array = array };
}

/// The value of `system_prompt_extra`: a basic string (`"..."`, with the
/// escapes `\n`, `\t`, `\r`, `\"` and `\\`), a literal string (`'...'`, no
/// escapes), or either kind as a multi-line string (`"""` or `'''`, a newline
/// right after the opening quotes dropped), which reads on through `lines`
/// until the closing quotes. Null when the value is none of these.
fn promptString(arena: std.mem.Allocator, lines: *Lines, value_text: []const u8) ?[]const u8 {
    for ([_][]const u8{ "\"\"\"", "'''" }) |delim| {
        if (!std.mem.startsWith(u8, value_text, delim)) continue;
        var body: std.ArrayList(u8) = .empty;
        var segment = value_text[delim.len..];
        while (true) {
            // The joined text drops a leading newline below, so the cap
            // decides on the stripped length: refusing on the unstripped
            // length would refuse a value landing exactly on the cap. The
            // stripped newline is the body's first byte, or, before the
            // first segment lands, this segment's.
            const slack: usize = if (std.mem.startsWith(u8, body.items, "\n") or
                (body.items.len == 0 and std.mem.startsWith(u8, segment, "\n"))) 1 else 0;
            if (std.mem.indexOf(u8, segment, delim)) |end| {
                // Refuse before copying a segment that closes past the cap:
                // appending it first retained up to the segment's whole size
                // in the run arena (a single line past the cap is the whole
                // file) only to be discarded by the length check below.
                if (body.items.len + end - slack > max_system_prompt_extra_bytes) return null;
                body.appendSlice(arena, segment[0..end]) catch return null;
                break;
            }
            // Same refusal before the copy for a segment that does not
            // close on this line: the joined length is known before either
            // append, so an over-cap value pays no copy at all.
            if (body.items.len + segment.len + 1 - slack > max_system_prompt_extra_bytes) return null;
            body.appendSlice(arena, segment) catch return null;
            body.append(arena, '\n') catch return null;
            segment = std.mem.trimEnd(u8, lines.next() orelse return null, "\r");
        }
        const text = if (std.mem.startsWith(u8, body.items, "\n")) body.items[1..] else body.items;
        return if (delim[0] == '"') unescape(arena, text) else text;
    }
    if (value_text.len >= 2 and value_text[0] == '"') {
        const end = closingQuote(value_text) orelse return null;
        return unescape(arena, value_text[1..end]);
    }
    if (value_text.len >= 2 and value_text[0] == '\'') {
        const end = std.mem.indexOfScalarPos(u8, value_text, 1, '\'') orelse return null;
        return value_text[1..end];
    }
    return null;
}

/// A quoted TOML value as the run reads it, or null when the text is not one
/// this reader can follow whole. A bare value stops at a `#`; it is otherwise
/// taken as written, because `skills = [a]` is not valid TOML but is not worth
/// an error either.
///
/// The two quoting forms are read as TOML reads them, which is the difference
/// between them. A single-quoted value is a literal string: nothing in it is an
/// escape, so a backslash is a backslash. A double-quoted value is a basic
/// string, and its escapes are decoded by `unescape` -- including
/// `\uXXXX` and `\UXXXXXXXX`, which is how a value holding a character outside
/// ASCII is written without the file carrying its encoding.
///
/// The closing quote is looked for before any `#` is, so a `#` between the
/// quotes is text, and it is looked for past `\"`, so a `\"` inside the value
/// does not end it. Both were missed: `base_url = "https://h/a?b=\"x\""` ended
/// at the escaped quote and the url the run dialled carried a `\"` in it, and
/// `deny_commands = ["echo \"hi\""]` was cut at the same place. A value with no
/// closing quote is null rather than taken as written, because the bytes up to
/// the end of the line are not a value the operator can see.
fn unquote(arena: std.mem.Allocator, raw: []const u8) ?[]const u8 {
    if (raw.len < 2) return raw;
    switch (raw[0]) {
        '\'' => {
            const end = std.mem.indexOfScalarPos(u8, raw, 1, '\'') orelse return null;
            return raw[1..end];
        },
        '"' => {
            const end = closingQuote(raw) orelse return null;
            return unescape(arena, raw[1..end]);
        },
        else => return raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len],
    }
}

/// The `"` that ends a basic string, stepping over the `\"` inside it.
fn closingQuote(raw: []const u8) ?usize {
    var i: usize = 1;
    while (i < raw.len) : (i += 1) {
        switch (raw[i]) {
            '\\' => i += 1,
            '"' => return i,
            else => {},
        }
    }
    return null;
}

/// The bytes of a basic string's body, with its escapes decoded, or null when
/// one of them is not one TOML defines or names a code point that is not a
/// character.
///
/// The decoded value is UTF-8, because everything the run does with a config
/// value afterwards -- an argv entry, a url, a prompt line, a header value --
/// carries it as text. A lone surrogate is refused rather than encoded: UTF-8
/// has no spelling for one, and the three bytes that would stand in for it
/// reach a provider or a child process as a sequence no reader decodes back into
/// the character the file named. A value written with a literal non-ASCII
/// character needs none of this, and is copied through byte for byte, which is
/// what keeps a file's own encoding the one that decides how it reads.
fn unescape(arena: std.mem.Allocator, body: []const u8) ?[]const u8 {
    // A body with no escape is the value as written, and it is returned as
    // written rather than copied, because that is the case every value in a
    // file written by hand is in. The first escape is the scan's result, not
    // a separate question: asked once here, the loop below resumes from it
    // instead of rescanning the plain prefix it already walked.
    const first = std.mem.indexOfScalar(u8, body, '\\') orelse return body;
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(arena, body[0..first]) catch return null;
    var i: usize = first;
    while (i < body.len) {
        // The plain run up to the next escape is copied as one slice: one
        // append per byte paid a capacity check a byte, on what is
        // usually the whole body with one escape in it.
        const at = std.mem.indexOfScalarPos(u8, body, i, '\\') orelse {
            out.appendSlice(arena, body[i..]) catch return null;
            break;
        };
        if (at > i) out.appendSlice(arena, body[i..at]) catch return null;
        i = at + 1;
        if (i >= body.len) return null;
        const escape = body[i];
        i += 1;
        switch (escape) {
            '"', '\\' => out.append(arena, escape) catch return null,
            'b' => out.append(arena, 0x08) catch return null,
            't' => out.append(arena, '\t') catch return null,
            'n' => out.append(arena, '\n') catch return null,
            'f' => out.append(arena, 0x0c) catch return null,
            'r' => out.append(arena, '\r') catch return null,
            'u', 'U' => {
                const digits: usize = if (escape == 'u') 4 else 8;
                if (i + digits > body.len) return null;
                const cp = std.fmt.parseInt(u32, body[i .. i + digits], 16) catch return null;
                i += digits;
                // A surrogate half is not a character, and a value past the last
                // one is not either. TOML forbids both, and a value carrying
                // one has no UTF-8 spelling to be decoded into.
                if (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) return null;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(@intCast(cp), &buf) catch return null;
                out.appendSlice(arena, buf[0..n]) catch return null;
            },
            else => return null,
        }
    }
    return out.items;
}

/// The value of a key, whole: an array or an inline table whose closing bracket
/// is on a later line, joined back into the one line the readers above take.
///
/// A list written over several lines is what TOML allows and what a hand-written
/// file does once a deny list or a set of writable roots grows past one line.
/// Read one line at a time it was a value this reader could not use, so the key
/// was refused and the run went on with the default: for `deny_commands` and
/// `writable` that default is the empty list, so a file denying `sudo` ran
/// without the denial and a sandbox list short by a root refused a write the
/// file allowed. The line naming the refusal cannot say which commands were
/// dropped, because the reader stopped at the first one.
///
/// Brackets are counted outside quotes, so a `]` inside a string is text, and a
/// `#` comment is not counted at all: a trailing comment that opens a bracket
/// would send the reader looking for the one that closes it and take the tables
/// under it with the value. A line that opens a table ends the value instead of
/// being read into it: a file whose list is never closed must not swallow the
/// tables under it, or one unclosed bracket costs the run the whole rest of the
/// file. A value with no closing bracket, or one past the cap, is null and the
/// key is named.
fn completedValue(arena: std.mem.Allocator, lines: *Lines, first: []const u8) ?[]const u8 {
    // `bracketStep` stops at a `#` outside quotes itself, so scanning the
    // line whole gives the same depth/quote as scanning the comment-stripped
    // prefix -- the stripped tail holds no bracket or quote the step reads --
    // without a second pass over the line to find that `#` first.
    const first_step = bracketStep(0, 0, first);
    if (first_step.depth <= 0) return first;
    var joined: std.ArrayList(u8) = .empty;
    joined.appendSlice(arena, first) catch return null;
    // State after the first line, for the incremental scan in the loop below.
    var balance = first_step.depth;
    var quote = first_step.quote;
    while (true) {
        const peeked = lines.nextPeeked() orelse return null;
        if (peeked.opens_table) return null;
        lines.skipPeeked(peeked.line);
        const next = std.mem.trim(u8, peeked.line, " \t\r");
        // Refuse before copying a line that carries the joined value past
        // the cap: the appends landed the whole line in the run arena only
        // for the length check to discard them, on a value one long line
        // can carry as far past the cap as the file itself is long.
        if (joined.items.len + 1 + next.len > max_value_bytes) return null;
        joined.append(arena, '\n') catch return null;
        joined.appendSlice(arena, next) catch return null;
        // Balance the new line only, continuing where the joined value left
        // off: rescanning the whole joined value per line made a value over
        // N lines cost O(N^2) on its way to the 64K cap.
        // `#` outside quotes ends this line for the balance scan (the rest
        // is comment text), which is exactly where the scan resumes on the
        // next line: no whole-value rescan on either path. The scan reads
        // `next` itself, the slice just joined, rather than the joined
        // buffer from the `\n` before it.
        const step = bracketStep(balance, quote, next);
        balance = step.depth;
        quote = step.quote;
        if (balance <= 0) return joined.items;
    }
}

const BracketStep = struct { depth: i32, quote: u8 };

/// One line of the incremental balance `completedValue` carries across the
/// lines of a multi-line value: the depth and open quote a previous line
/// left, continued over `text`. A `#` outside quotes ends the scan of the
/// line, because the rest of it is a comment the balance does not read.
fn bracketStep(depth_in: i32, quote_in: u8, text: []const u8) BracketStep {
    var depth = depth_in;
    var quote = quote_in;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (quote != 0) {
            if (quote == '"' and c == '\\') i += 1 else if (c == quote) quote = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => quote = c,
            '[', '{' => depth += 1,
            ']', '}' => depth -= 1,
            '#' => return .{ .depth = depth, .quote = quote },
            else => {},
        }
    }
    return .{ .depth = depth, .quote = quote };
}

/// An array of strings, or null when the text is not one. A bare `[]` is an
/// empty list, which is a statement the caller can tell from a missing key.
/// Elements may be quoted or bare, and a trailing comma is accepted, because
/// the file is written by hand.
fn stringArray(arena: std.mem.Allocator, raw: []const u8) ?[]const []const u8 {
    return stringArrayMarked(arena, raw, null);
}

/// `stringArray`, also reporting whether an accepted array named a quoted
/// empty string, which `stringArray` skips like the gap a trailing comma
/// leaves. The flag is read off the same parts and the same `unquote` call,
/// so a caller that needs it does not pay a second strip, split and unquote
/// of the whole value for one boolean.
fn stringArrayMarked(arena: std.mem.Allocator, raw: []const u8, quoted_empty: ?*bool) ?[][]const u8 {
    if (quoted_empty) |flag| flag.* = false;
    const parts = splitBracketed(arena, raw, '[', ']') orelse return null;
    var out: std.ArrayList([]const u8) = .empty;
    out.ensureTotalCapacity(arena, parts.len) catch return null;
    for (parts) |part| {
        const item = unquote(arena, part) orelse return null;
        if (item.len == 0) {
            if (quoted_empty) |flag| {
                if (std.mem.trim(u8, part, " \t\r\n").len != 0) flag.* = true;
            }
            continue;
        }
        out.appendAssumeCapacity(item);
    }
    return out.items;
}

/// An inline table of strings: `{ K = "v", J = "w" }`. Null when the text is
/// not one, which is how `env` is refused rather than silently dropped.
///
/// A key is unquoted like a value, because a file may spell one `"LOG"` and
/// the quotes are the file's, not the name of the variable. It is then held to
/// `validEnvName`, the same rule `api_key_env` is held to: a name carrying a
/// `=`, a NUL or a control character is a name the child process's environment
/// block cannot carry, so passing it on reaches `Environ.Map.put`, which
/// asserts on exactly those bytes and takes the whole run down with it.
fn inlineTable(arena: std.mem.Allocator, raw: []const u8) ?[]const [2][]const u8 {
    return inlineTableOf(arena, raw, mcp_mod.validEnvName);
}

/// The reserved headers the provider request already carries. A table naming one would
/// send it twice or replace the credential, so it is refused instead.
const reserved_provider_headers = [_][]const u8{
    "authorization",  "content-type",      "accept",
    "content-length", "transfer-encoding", "host",
    "connection",     "accept-encoding",   "x-opencode-session",
};

/// `headers`: an inline table of header names and values. Null when a name is
/// not a token, a value holds a control byte other than tab (which would end
/// the header line), a name is reserved, or a name repeats in another case.
fn providerHeaders(arena: std.mem.Allocator, raw: []const u8) ?[]const [2][]const u8 {
    const pairs = inlineTableOf(arena, raw, mcp_mod.validHeaderName) orelse return null;
    // Lowercased names seen so far, for the repeat check below: one probe
    // per header rather than a case-insensitive scan of every earlier pair,
    // which made a long `headers` table quadratic. The key is a copy
    // because the probe must not fold the stored header name in place.
    var seen_names: std.StringHashMap(void) = .init(arena);
    for (pairs) |pair| {
        const lowered = arena.dupe(u8, pair[0]) catch return null;
        for (lowered) |*c| c.* = std.ascii.toLower(c.*);
        const entry = seen_names.getOrPut(lowered) catch return null;
        if (entry.found_existing) return null;
        // The reserved-name test below asks the same folded spelling against
        // a fixed lowercase list; the copy just made is that spelling, so
        // the probe there is an exact compare against it rather than a
        // second case-insensitive pass over the original name.
        for (reserved_provider_headers) |name| if (std.mem.eql(u8, lowered, name)) return null;
        // A C0 control other than tab, DEL, and the C1 range: UTF-8 spells
        // U+0080..U+009F as `C2 80..9F`, above every byte test here, and a
        // terminal acts on U+009B (CSI) exactly as on ESC. A value carrying
        // one reaches no wire safely, so the table is refused whole. Asking
        // it in this pass rather than a second one over `pairs` refuses the
        // same table: both tests are a pure `null` on the same pair, no
        // output reaches the caller until both have passed, and the two
        // loops' order of refusal between pairs is unobservable.
        var at: usize = 0;
        while (at < pair[1].len) {
            const c = pair[1][at];
            if ((c < 0x20 and c != '\t') or c == 0x7f) return null;
            if (c == 0xc2 and at + 1 < pair[1].len and pair[1][at + 1] >= 0x80 and pair[1][at + 1] <= 0x9f) return null;
            at += 1;
        }
    }
    return pairs;
}

fn inlineTableOf(arena: std.mem.Allocator, raw: []const u8, comptime validKey: fn ([]const u8) bool) ?[]const [2][]const u8 {
    const parts = splitBracketed(arena, raw, '{', '}') orelse return null;
    var out: std.ArrayList([2][]const u8) = .empty;
    for (parts) |pair| {
        if (pair.len == 0) continue;
        const eq = indexOutsideQuotes(pair, '=') orelse return null;
        const key = unquote(arena, std.mem.trim(u8, pair[0..eq], " \t")) orelse return null;
        const value_text = std.mem.trim(u8, pair[eq + 1 ..], " \t");
        const value = unquote(arena, value_text) orelse return null;
        // A bare value may not carry the separator: `{ A = B = "v" }` is one
        // pair written three times over, and reading the first `=` as the
        // separator would hand the child `A` and the value `B = "v"`, which is
        // a table nobody wrote. A quoted value may, because the separator is
        // inside the quotes and `indexOutsideQuotes` already stepped over it.
        // The guard's form is the value's own length test, read off the slice
        // `unquote` returned: a bare value is that slice (the `#`-cut prefix),
        // so a `=` in it is a `=` before any `#` in `value_text`, and one only
        // in a dropped comment tail was never part of the value. Scanning
        // `value` for the separator is the same answer as scanning the whole
        // `value_text`, over the kept bytes only.
        if (value.len == value_text.len and std.mem.indexOfScalar(u8, value, '=') != null) return null;
        if (!validKey(key)) return null;
        if (std.mem.indexOfScalar(u8, value, 0) != null) return null;
        out.append(arena, .{ key, value }) catch return null;
    }
    return out.items;
}

/// The first `sep` that is not inside a quote, so a separator inside a quoted
/// value is text. Null when the text holds an unclosed quote, which is a pair
/// that cannot be read whole.
fn indexOutsideQuotes(raw: []const u8, sep: u8) ?usize {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (quote != 0) {
            // A backslash escapes only inside a basic string, which is where
            // the `"` that would end one can be written as `\"`.
            if (quote == '"' and c == '\\') i += 1 else if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        if (c == sep) return i;
    }
    return null;
}

/// A line without its trailing `#` comment, for the values that are lists
/// rather than single strings. `unquote` already does this for one value by
/// looking for the closing quote first; a list has several, so the cut is made
/// here, on a `#` that is not inside quotes. A line whose quote is never closed
/// has no comment to cut and is taken whole, which is what a null from
/// `indexOutsideQuotes` says either way.
fn stripComment(raw: []const u8) []const u8 {
    const at = indexOutsideQuotes(raw, '#') orelse return raw;
    return raw[0..at];
}

/// The pieces of a bracketed value (`[...]` or `{...}`), split on commas
/// outside quotes, with every `#` comment outside quotes taken off in the
/// same walk. One walk replaces the two this reader paid per list: comment
/// stripping scanned the whole value, then splitting rescanned it, and the
/// stripped copy was retained in the arena besides the parts.
///
/// The outer brackets are required exactly as they were when the stripped
/// text was trimmed of `" \t"`: the first kept byte is the opening bracket
/// and the last kept byte past trailing spaces and comments is the closing
/// one, so a comment after the bracket (`[...] # note`) is taken off and
/// the bracket it trailed still closes the value, while any other kept
/// byte after it refuses. A comment inside the brackets is dropped with
/// the newline it sat on, so the element after it carries no line break
/// of its own, and a comma in that comment is text, which the walk gives
/// by skipping the comment before the separator test sees it. Elements
/// are trimmed of `" \t\r\n"`: a line break is trimmed like a space, so
/// an element beginning on its own line does not start with one.
///
/// Until the first comment, parts are slices of `raw` itself. From the
/// first comment on, the current part's kept bytes are copied into a
/// scratch buffer and each part is copied out of it trimmed, because a
/// part cannot slice a buffer the next append may move. The copy is paid
/// only by a value that carries a comment.
///
/// Null when a quote is never closed, which is a value that cannot be
/// read whole.
fn splitBracketed(arena: std.mem.Allocator, raw: []const u8, open: u8, close: u8) ?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var quote: u8 = 0;
    var opened = false;
    // The current part: a slice of `raw` from `part_start` until the first
    // comment, then the bytes buffered in `part_buf`, fed by kept runs of
    // `raw` from `run_start`.
    var part_buf: std.ArrayList(u8) = .empty;
    var buffered = false;
    var part_start: usize = 0;
    var run_start: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (quote != 0) {
            // A `,` or a `"` an escape stands in front of is text, which is
            // the other half of what `indexOutsideQuotes` does above: a
            // value that opened with `"` is still open after a `\"`, so
            // the element is not cut in the middle of it. Both bytes stay
            // in the current run either way.
            if (quote == '"' and c == '\\') {
                i += 2;
            } else {
                if (c == quote) quote = 0;
                i += 1;
            }
            continue;
        }
        if (c == '#') {
            // Drop the comment and the newline it sat on: the kept run
            // restarts past it, and at the end of the text there is no
            // newline to drop.
            if (opened) {
                if (!buffered) {
                    buffered = true;
                    part_buf.appendSlice(arena, raw[part_start..i]) catch return null;
                } else {
                    part_buf.appendSlice(arena, raw[run_start..i]) catch return null;
                }
            }
            while (i < raw.len and raw[i] != '\n') i += 1;
            if (i < raw.len) i += 1;
            run_start = i;
            continue;
        }
        if (!opened) {
            if (c == ' ' or c == '\t') {
                i += 1;
                continue;
            }
            if (c != open) return null;
            opened = true;
            part_start = i + 1;
            run_start = i + 1;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            i += 1;
            continue;
        }
        if (c == ',') {
            if (buffered) {
                part_buf.appendSlice(arena, raw[run_start..i]) catch return null;
                const kept = arena.dupe(u8, std.mem.trim(u8, part_buf.items, " \t\r\n")) catch return null;
                out.append(arena, kept) catch return null;
                part_buf.clearRetainingCapacity();
            } else {
                out.append(arena, std.mem.trim(u8, raw[part_start..i], " \t\r\n")) catch return null;
            }
            part_start = i + 1;
            run_start = i + 1;
            i += 1;
            continue;
        }
        i += 1;
    }
    if (quote != 0 or !opened) return null;
    // The last part, less the closing bracket it ends with once trailing
    // spaces and comments are off it.
    if (buffered) {
        part_buf.appendSlice(arena, raw[run_start..]) catch return null;
        const text = std.mem.trimEnd(u8, part_buf.items, " \t");
        if (text.len == 0 or text[text.len - 1] != close) return null;
        out.append(arena, std.mem.trim(u8, text[0 .. text.len - 1], " \t\r\n")) catch return null;
    } else {
        const text = std.mem.trimEnd(u8, raw[part_start..], " \t");
        if (text.len == 0 or text[text.len - 1] != close) return null;
        out.append(arena, std.mem.trim(u8, text[0 .. text.len - 1], " \t\r\n")) catch return null;
    }
    return out.items;
}

// The config file is the one input the tree hands the binary that nobody in
// the run wrote: a user edits it, a repository ships one, and it is read before
// the first request. These tests drive the reader the way the shipped template
// and the fuzz corpus do, so the syntax the README documents and the syntax
// this file accepts cannot drift apart.

test "agents_files names the repository instructions, and an empty list turns them off" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // Nothing said: the convention, and the run reads it if it is there.
    const bare = parse(arena, "");
    try std.testing.expectEqual(@as(?[]const []const u8, null), bare.agents_files);

    const named = parse(arena, "agents_files = [\"docs/HOUSE.md\", \"AGENTS.md\"]\n");
    try std.testing.expect(named.problem == null);
    try std.testing.expectEqual(@as(usize, 2), named.agents_files.?.len);
    try std.testing.expectEqualStrings("docs/HOUSE.md", named.agents_files.?[0]);
    try std.testing.expectEqualStrings("AGENTS.md", named.agents_files.?[1]);

    // An empty list is the operator turning the read off, which is not the
    // same statement as a file that never mentioned it.
    const off = parse(arena, "agents_files = []\n");
    try std.testing.expectEqual(@as(usize, 0), off.agents_files.?.len);

    // A bare string where the list goes is the value that is wrong, and a path
    // longer than any path is too.
    const bare_string = parse(arena, "agents_files = \"AGENTS.md\"\n");
    try std.testing.expectEqualStrings("agents_files", bare_string.problem.?.key);
    const long = parse(arena, arena.print("agents_files = [\"{s}\"]\n", .{chat.repeat(max_agents_path_bytes + 1, "a")}) catch unreachable);
    try std.testing.expectEqualStrings("agents_files", long.problem.?.key);

    // The accepting side of the same bound, because a comparison that moved by
    // one byte refuses a path the length is there to allow.
    const at_limit = parse(arena, arena.print("agents_files = [\"{s}\"]\n", .{chat.repeat(max_agents_path_bytes, "a")}) catch unreachable);
    try std.testing.expectEqual(@as(?Problem, null), at_limit.problem);
    try std.testing.expectEqual(@as(usize, 1), at_limit.agents_files.?.len);
    try std.testing.expectEqual(max_agents_path_bytes, at_limit.agents_files.?[0].len);
}

test "impersonate presets validate names and allow explicit header overrides" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    inline for (std.meta.tags(Impersonate)) |preset| {
        const text = try arena.print("impersonate = \"{s}\"\n", .{@tagName(preset)});
        const config = parse(arena, text);
        try std.testing.expect(config.problem == null);
        try std.testing.expectEqual(preset, config.impersonate);
        const headers = try preset.headers(arena, &.{.{ "uSeR-aGeNt", "custom/1" }});
        var count: usize = 0;
        for (headers) |header| {
            if (std.ascii.eqlIgnoreCase(header[0], "user-agent")) {
                count += 1;
                try std.testing.expectEqualStrings("custom/1", header[1]);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), count);
    }
    try std.testing.expectEqualStrings("impersonate", parse(arena, "impersonate = \"typo\"\n").problem.?.key);
}

test "rate_limit_attempts and rate_limit_backoff_ms are positive integers, 16 and 1000 by default" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const defaults = parse(arena, "");
    try std.testing.expectEqual(@as(u32, 16), defaults.rate_limit_attempts);
    try std.testing.expectEqual(@as(u32, 1000), defaults.rate_limit_backoff_ms);
    const set = parse(arena, "rate_limit_attempts = 30 # twenty minutes of pacing at 500 ms steps\nrate_limit_backoff_ms = 500\n");
    try std.testing.expect(set.problem == null);
    try std.testing.expectEqual(@as(u32, 30), set.rate_limit_attempts);
    try std.testing.expectEqual(@as(u32, 500), set.rate_limit_backoff_ms);
    try std.testing.expectEqual(@as(u32, 1), parse(arena, "rate_limit_attempts = 1\n").rate_limit_attempts);
    for ([_][]const u8{ "0", "-1", "2.5", "\"16\"", "", "4294967296", "016", "0_16" }) |value| {
        for ([_][]const u8{ "rate_limit_attempts", "rate_limit_backoff_ms" }) |key| {
            const config = parse(arena, try std.fmt.allocPrint(arena, "{s} = {s}\n", .{ key, value }));
            try std.testing.expectEqualStrings(key, config.problem.?.key);
            try std.testing.expectEqual(@as(u32, 16), config.rate_limit_attempts);
            try std.testing.expectEqual(@as(u32, 1000), config.rate_limit_backoff_ms);
        }
    }
}

test "conversation_soft_limit is an optional byte budget in 32 KiB ..= 64 MiB" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try std.testing.expectEqual(@as(?usize, null), parse(arena, "").conversation_soft_limit);
    const min_ok = parse(arena, "conversation_soft_limit = 32768 # 32 KiB\n");
    try std.testing.expect(min_ok.problem == null);
    try std.testing.expectEqual(@as(?usize, 32 * 1024), min_ok.conversation_soft_limit);
    const mid_ok = parse(arena, "conversation_soft_limit = 800_000\n");
    try std.testing.expect(mid_ok.problem == null);
    try std.testing.expectEqual(@as(?usize, 800_000), mid_ok.conversation_soft_limit);
    const max_ok = parse(arena, "conversation_soft_limit = 67108864\n");
    try std.testing.expect(max_ok.problem == null);
    try std.testing.expectEqual(@as(?usize, 64 * 1024 * 1024), max_ok.conversation_soft_limit);
    for ([_][]const u8{ "0", "32767", "67108865", "-1", "409600.5", "\"409600\"", "", "4294967296", "032768" }) |value| {
        const cfg = parse(arena, try std.fmt.allocPrint(arena, "conversation_soft_limit = {s}\n", .{value}));
        try std.testing.expectEqualStrings("conversation_soft_limit", cfg.problem.?.key);
        try std.testing.expectEqual(Problem.Kind.bad_value, cfg.problem.?.kind);
        try std.testing.expectEqual(@as(?usize, null), cfg.conversation_soft_limit);
    }
}

test "prompt_cache is a TTL or off, 1h unless the file says otherwise" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try std.testing.expectEqual(@as(?CacheTtl, .@"1h"), parse(arena, "").prompt_cache);
    try std.testing.expectEqual(@as(?CacheTtl, .@"5m"), parse(arena, "prompt_cache = \"5m\"\n").prompt_cache);
    try std.testing.expectEqual(@as(?CacheTtl, null), parse(arena, "prompt_cache = 'off'\n").prompt_cache);
    try std.testing.expectEqual(@as(?CacheTtl, null), parse(arena, "prompt_cache = off\n").prompt_cache);
    for ([_][]const u8{ "prompt_cache = \"2h\"\n", "prompt_cache = \"1H\"\n", "prompt_cache = \"\"\n" }) |text| {
        const config = parse(arena, text);
        try std.testing.expectEqualStrings("prompt_cache", config.problem.?.key);
        try std.testing.expectEqual(@as(?CacheTtl, .@"1h"), config.prompt_cache);
    }
}

test "guard_credentials is on unless the file turns it off" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try std.testing.expect(parse(arena, "").guard_credentials);
    try std.testing.expect(!parse(arena, "guard_credentials = false\n").guard_credentials);
    const bad = parse(arena, "guard_credentials = \"off\"\n");
    try std.testing.expectEqualStrings("guard_credentials", bad.problem.?.key);
    try std.testing.expect(bad.guard_credentials);
}

test "headers is an inline table of provider request headers" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const set = parse(arena, "headers = { \"x-grok-client-version\" = \"1.0.77\", X-Team = 'a b' }  # routed\n");
    try std.testing.expectEqual(@as(?Problem, null), set.problem);
    try std.testing.expectEqual(@as(usize, 2), set.headers.len);
    try std.testing.expectEqualStrings("x-grok-client-version", set.headers[0][0]);
    try std.testing.expectEqualStrings("1.0.77", set.headers[0][1]);
    try std.testing.expectEqualStrings("X-Team", set.headers[1][0]);
    try std.testing.expectEqualStrings("a b", set.headers[1][1]);

    // Tab is the one control byte a header value may carry: it does not end the
    // line, and the rule above refuses every other one. A value written with it
    // comes back with the tab in it, so a change that drops the exception
    // refuses a value the file was allowed to set.
    const tabbed = parse(arena, "headers = { X = \"a\\tb\" }\n");
    try std.testing.expect(tabbed.problem == null);
    try std.testing.expectEqual(@as(usize, 1), tabbed.headers.len);
    try std.testing.expectEqualStrings("a\tb", tabbed.headers[0][1]);

    const multi = parse(arena, "headers = {\n  A = \"1\",\n  B = \"2\",\n}\nmodel = \"m\"\n");
    try std.testing.expectEqual(@as(?Problem, null), multi.problem);
    try std.testing.expectEqual(@as(usize, 2), multi.headers.len);
    try std.testing.expectEqualStrings("m", multi.model);

    try std.testing.expectEqual(@as(usize, 0), parse(arena, "headers = {}\n").headers.len);

    // A name a header line cannot carry, a value with a byte that ends the
    // line, a header this client already sets, or the same name twice: the
    // whole table is refused and named, never sent in part.
    for ([_][]const u8{
        "headers = { \"x y\" = \"v\" }\n",
        "headers = { \"x:y\" = \"v\" }\n",
        "headers = { X = \"a\\nb\" }\n",
        "headers = { X = \"a\\rb\" }\n",
        // DEL is the control byte above 0x20, and a backspace is a control byte
        // other than the two line endings. Both end a header line the same way,
        // and neither is the tab the rule exempts, so each refuses the table.
        "headers = { X = \"a\\u007fb\" }\n",
        "headers = { X = \"a\\u009bb\" }\n",
        "headers = { X = \"a\\bb\" }\n",
        "headers = { Authorization = \"Bearer x\" }\n",
        "headers = { content-type = \"text/plain\" }\n",
        "headers = { User-Agent = \"a\", USER-AGENT = \"b\" }\n",
        "headers = { Host = \"x\" }\n",
        "headers = { x-opencode-session = \"x\" }\n",
        "headers = { X = \"1\", x = \"2\" }\n",
        "headers = \"x\"\n",
        "headers = { X = \"open }\n",
    }) |text| {
        const bad = parse(arena, text);
        const problem = bad.problem orelse {
            std.debug.print("accepted: {s}\n", .{text});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings("headers", problem.key);
        try std.testing.expectEqual(Problem.Kind.bad_value, bad.problem.?.kind);
        try std.testing.expectEqual(@as(usize, 0), bad.headers.len);
    }
}

test "models is an array of model ids, each named once" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const set = parse(arena, "model = \"b\"\nmodels = [\"a\", 'b'] # the selector\n");
    try std.testing.expect(set.problem == null);
    try std.testing.expectEqualStrings("b", set.model);
    try std.testing.expectEqual(@as(usize, 2), set.models.len);
    try std.testing.expectEqualStrings("a", set.models[0]);
    try std.testing.expectEqualStrings("b", set.models[1]);
    try std.testing.expectEqual(@as(usize, 0), parse(arena, "models = []\n").models.len);

    // An empty id or one named twice is a list nobody meant; the whole list
    // is refused and named rather than offered in part.
    for ([_][]const u8{
        "models = [\"a\", \"\"]\n",
        "models = [\"a\", \"a\"]\n",
        "models = \"a\"\n",
    }) |text| {
        const bad = parse(arena, text);
        const problem = bad.problem orelse {
            std.debug.print("accepted: {s}\n", .{text});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings("models", problem.key);
        try std.testing.expectEqual(Problem.Kind.bad_value, problem.kind);
        try std.testing.expectEqual(@as(usize, 0), bad.models.len);
    }
}

test "model limits use quoted model ids and positive integer ceilings" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const config = parse(arena,
        \\models = ["vendor/model.1", "b"]
        \\[model_limits."vendor/model.1"] # published limits
        \\context_window = 262_144
        \\compaction_ratio = 0.85
        \\max_tokens = 65_536 # request cap
        \\[model_limits.'b']
        \\max_tokens = 8192
        \\[model_limits.gpt-4o_mini]
        \\max_tokens = 4096
        \\[sandbox]
        \\enabled = true
    );
    try std.testing.expect(config.model_limits_problem == null and config.problem == null and config.sandbox.enabled);
    try std.testing.expectEqual(@as(usize, 3), config.model_limits.len);
    try std.testing.expectEqualStrings("gpt-4o_mini", config.model_limits[2].model);
    try std.testing.expectEqualStrings("vendor/model.1", config.model_limits[0].model);
    try std.testing.expectEqual(@as(?u32, 262144), config.model_limits[0].context_window);
    try std.testing.expectEqual(@as(?u32, 65536), config.model_limits[0].max_tokens);
    try std.testing.expectEqual(@as(?f64, 0.85), config.model_limits[0].compaction_ratio);
    try std.testing.expect(config.model_limits[1].context_window == null);

    const invalid = [_][]const u8{
        "",
        "max_tokens = 0",
        "max_tokens = \"8192\"",
        "max_tokens = 4294967296",
        "max_tokens = 010",
        "max_tokens = 0_8",
        "max_tokens = 1\nmax_tokens = 2",
        "max_tokens = 16\ncontext_window = 16",
        "context_window = 1",
        // A ratio the per-key bound accepts (a whole trigger token at
        // some window) paired with this entry's own small window still
        // floors to a zero trigger there: 2 * 0.4 and 100000 * 2.4e-10
        // both floor to 0, and a zero trigger compacts on any nonzero
        // estimate. Order in the table does not matter: the check runs
        // on the finished entry.
        "context_window = 2\ncompaction_ratio = 0.4",
        "compaction_ratio = 0.4\ncontext_window = 2",
        "context_window = 100000\ncompaction_ratio = 2.4e-10",
        "context_window = 100\ncompaction_ratio = 0.0021",
        "compaction_ratio = 0",
        "compaction_ratio = 1.1",
        "compaction_ratio = nan",
        "compaction_ratio = 0x1p-1",
        "compaction_ratio = -0x1p-1",
        "compaction_ratio = +0x1p-1",
        "compaction_ratio = 01.0",
        "compaction_ratio = 0.8_5",
        "compaction_ratio = .5",
        "compaction_ratio = +0.5",
        "compaction_ratio = 0.5e",
        "compaction_ratio = 0.8\ncompaction_ratio = 0.9",
        // Subnormal ratios pass a bare `> 0` check but scale to zero in
        // the compaction consumer, so they are refused as values, not
        // silently read as a zero trigger.
        "compaction_ratio = 1e-320",
        "compaction_ratio = 5e-324",
        "compaction_ratio = 1e-400",
        // Same zero-trigger fault at normal magnitudes: below the bound
        // the consumer's floored `window * scaled / 10^15` is 0 at every
        // window this reader accepts, maxInt(u32) included -- 5e-16
        // scales to 1, and 1 * maxInt(u32) / 10^15 still floors to 0.
        "compaction_ratio = 1e-16",
        "compaction_ratio = 4e-16",
        "compaction_ratio = 5e-16",
        "compaction_ratio = 1e-12",
        "compaction_ratio = 2.3e-10",
        "unknown = 25",
        "max_tokens = 1\n[model_limits.'a']\nmax_tokens = 2",
    };
    for (invalid) |body| {
        const text = try std.mem.concat(arena, u8, &.{ "[model_limits.\"a\"]\n", body });
        try std.testing.expect(parse(arena, text).model_limits_problem != null);
    }
    // A multi-digit integer part brought back into range by the exponent
    // is the ratio it spells: 10e-1 is 1, 25e-2 is 0.25.
    for ([_]struct { body: []const u8, ratio: f64 }{
        .{ .body = "compaction_ratio = 10e-1", .ratio = 1.0 },
        .{ .body = "compaction_ratio = 25e-2", .ratio = 0.25 },
        .{ .body = "compaction_ratio = 2.4e-10", .ratio = 2.4e-10 },
        // Boundary of the paired check: the smallest scaled ratio at
        // the largest window names exactly one trigger token there.
        .{ .body = "context_window = 4294967295\ncompaction_ratio = 2.33e-10", .ratio = 2.33e-10 },
        .{ .body = "context_window = 2\ncompaction_ratio = 0.5", .ratio = 0.5 },
    }) |case| {
        const text = try std.mem.concat(arena, u8, &.{ "[model_limits.\"a\"]\n", case.body });
        const cfg = parse(arena, text);
        try std.testing.expect(cfg.model_limits_problem == null and cfg.problem == null);
        try std.testing.expectEqual(@as(?f64, case.ratio), cfg.model_limits[0].compaction_ratio);
    }
    try std.testing.expect(parse(arena, "[[model_limits.\"a\"]]\nmax_tokens = 8").model_limits_problem != null);
    for ([_][]const u8{ "[model_limits.vendor/model]", "[model_limits.a.b]", "[model_limits.]", "[model_limits.a]\nmax_tokens = 1\n[model_limits.\"a\"]" }) |text| {
        try std.testing.expect(parse(arena, try std.mem.concat(arena, u8, &.{ text, "\nmax_tokens = 8" })).model_limits_problem != null);
    }
}

test "discover_models is a boolean, off unless the file says true" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try std.testing.expect(!parse(arena, "model = \"a\"\n").discover_models);
    const on = parse(arena, "discover_models = true # ask the provider\n");
    try std.testing.expect(on.problem == null and on.discover_models);
    try std.testing.expect(!parse(arena, "discover_models = false\n").discover_models);
    const bad = parse(arena, "discover_models = \"yes\"\n");
    try std.testing.expectEqualStrings("discover_models", bad.problem.?.key);
    try std.testing.expectEqual(Problem.Kind.bad_value, bad.problem.?.kind);
    try std.testing.expect(!bad.discover_models);
}

test "the config sets system_prompt_extra and leaves absent or bad keys alone" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const set = parse(arena,
        \\# what the reply looks like
        \\system_prompt_extra = "Answer in one line."   # kept short
        \\
    );
    try std.testing.expect(set.problem == null);
    try std.testing.expectEqualStrings("Answer in one line.", set.system_prompt_extra);

    // An absent key is empty, which is the stock prompt.
    try std.testing.expectEqualStrings("", parse(arena, "skills = []\n").system_prompt_extra);
    try std.testing.expectEqualStrings("", parse(arena, "system_prompt_extra = \"\"\n").system_prompt_extra);

    // A value that is not a string is named and leaves the default.
    for ([_][]const u8{ "system_prompt_extra = 5\n", "system_prompt_extra = bare\n", "system_prompt_extra =\n", "system_prompt_extra = \"open\n", "system_prompt_extra = \"bad \\q escape\"\n" }) |text| {
        const bad = parse(arena, text);
        std.testing.expectEqualStrings("system_prompt_extra", bad.problem.?.key) catch |err| {
            std.debug.print("text {s}", .{text});
            return err;
        };
        try std.testing.expectEqual(Problem.Kind.bad_value, bad.problem.?.kind);
        try std.testing.expectEqualStrings("", bad.system_prompt_extra);
    }

    // A key this file does not define is a misspelling until proven otherwise,
    // and staying quiet about it leaves the default in force with the user
    // believing the file set it. The two reply-style keys this file once had
    // are among them.
    for ([_][]const u8{ "cavmen = \"off\"\n", "caveman = \"ultra\"\n", "ponytail = \"full\"\n", "[style]\ncaveman = \"lite\"\n" }) |text| {
        const typo = parse(arena, text);
        try std.testing.expectEqual(Problem.Kind.unknown_key, typo.problem.?.kind);
        try std.testing.expectEqualStrings("", typo.system_prompt_extra);
    }

    // A bad key or a bad value does not stop the scan: the document is read to
    // the end and every key after the problem still applies, so one typo above
    // a real setting does not leave the whole file inert. The first problem is
    // the one named.
    const after = parse(arena, "caveman = \"ultra\"\nsystem_prompt_extra = 5\nsystem_prompt_extra = 'ok'\n");
    try std.testing.expectEqualStrings("caveman", after.problem.?.key);
    try std.testing.expectEqualStrings("ok", after.system_prompt_extra);

    // A line with nothing before the `=` names no key, so it is not a problem
    // to report, and the key after it still applies.
    const blank = parse(arena, "= \"lite\"\nsystem_prompt_extra = \"x\"\n");
    try std.testing.expect(blank.problem == null);
    try std.testing.expectEqualStrings("x", blank.system_prompt_extra);

    // Only the top of the file takes it: a table's keys are that table's.
    const tabled = parse(arena, "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nsystem_prompt_extra = \"x\"\n");
    try std.testing.expectEqual(Problem.Kind.unknown_key, tabled.problem.?.kind);
    try std.testing.expectEqualStrings("", tabled.system_prompt_extra);
}

test "system_prompt_extra takes escapes, literal strings and multi-line strings" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const escaped = parse(arena, "system_prompt_extra = \"a\\nb\\t\\\"q\\\" \\\\ c\" # comment\n");
    try std.testing.expect(escaped.problem == null);
    try std.testing.expectEqualStrings("a\nb\t\"q\" \\ c", escaped.system_prompt_extra);

    const literal = parse(arena, "system_prompt_extra = 'a\\nb # kept'\n");
    try std.testing.expectEqualStrings("a\\nb # kept", literal.system_prompt_extra);

    // The newline after the opening quotes is dropped, every other one kept,
    // and a `#` or a `[table]` line inside is text.
    const multi = parse(arena, "system_prompt_extra = \"\"\"\nfirst\n\n# not a comment\n[not a table]\nlast \\\"x\\\" end\"\"\"\nskills = []\n");
    try std.testing.expect(multi.problem == null);
    try std.testing.expectEqualStrings("first\n\n# not a comment\n[not a table]\nlast \"x\" end", multi.system_prompt_extra);
    try std.testing.expect(multi.skills != null);

    const literal_multi = parse(arena, "system_prompt_extra = '''one\r\ntwo\\n'''\n");
    try std.testing.expectEqualStrings("one\ntwo\\n", literal_multi.system_prompt_extra);

    // No closing quotes is a bad value, not the rest of the file swallowed
    // quietly.
    const open = parse(arena, "system_prompt_extra = \"\"\"\nnever closed\n");
    try std.testing.expectEqual(Problem.Kind.bad_value, open.problem.?.kind);
    try std.testing.expectEqualStrings("", open.system_prompt_extra);
}

test "system_prompt_extra past its bound is refused" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const fits = try arena.print("system_prompt_extra = \"{s}\"\n", .{chat.repeat(max_system_prompt_extra_bytes, "a")});
    const at_limit = parse(arena, fits);
    try std.testing.expect(at_limit.problem == null);
    try std.testing.expectEqual(max_system_prompt_extra_bytes, at_limit.system_prompt_extra.len);

    const over = try arena.print("system_prompt_extra = \"{s}\"\n", .{chat.repeat((max_system_prompt_extra_bytes + 1), "a")});
    const refused = parse(arena, over);
    try std.testing.expectEqual(Problem.Kind.bad_value, refused.problem.?.kind);
    try std.testing.expectEqualStrings("", refused.system_prompt_extra);

    const multi = try arena.print("system_prompt_extra = \"\"\"\n{s}\"\"\"\n", .{chat.repeat((max_system_prompt_extra_bytes + 1), "a")});
    try std.testing.expectEqual(Problem.Kind.bad_value, parse(arena, multi).problem.?.kind);

    // A multi-line value landing exactly on the cap through the newline
    // the reader drops after the opening quotes fits, the way the
    // single-line value above does.
    const multi_fits = try arena.print("system_prompt_extra = \"\"\"\n{s}\"\"\"\n", .{chat.repeat(max_system_prompt_extra_bytes, "a")});
    const at_limit_multi = parse(arena, multi_fits);
    try std.testing.expect(at_limit_multi.problem == null);
    try std.testing.expectEqual(max_system_prompt_extra_bytes, at_limit_multi.system_prompt_extra.len);
}

test "model, base_url and api_key are quoted strings, and a bad one keeps the default" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const set = parse(arena, "model = \"deepseek/deepseek-v4-flash\"\nbase_url = 'https://api.example.com/v1'\napi_key = \"sk-test\" # a secret in the clear\n");
    try std.testing.expect(set.problem == null);
    try std.testing.expectEqualStrings("deepseek/deepseek-v4-flash", set.model);
    try std.testing.expectEqualStrings("https://api.example.com/v1", set.base_url);
    try std.testing.expectEqualStrings("sk-test", set.api_key);

    // Absent is empty, which is what says the environment or the flag is next.
    const absent = parse(arena, "skills = []\n");
    try std.testing.expectEqualStrings("", absent.model);
    try std.testing.expectEqualStrings("", absent.base_url);
    try std.testing.expectEqualStrings("", absent.api_key);

    // A bare value, a number, an empty value and an unterminated quote are all
    // named and leave the key empty rather than half-read.
    for ([_][]const u8{
        "model = bare\n",
        "model =\n",
        "model = 5\n",
        "model = \"open\n",
        "base_url = https://api.example.com/v1\n",
        "api_key = 'sk-test\n",
    }) |text| {
        const bad = parse(arena, text);
        try std.testing.expectEqual(Problem.Kind.bad_value, bad.problem.?.kind);
        try std.testing.expectEqualStrings("", bad.model);
        try std.testing.expectEqualStrings("", bad.base_url);
        try std.testing.expectEqualStrings("", bad.api_key);
    }

    // An empty string is a value the file wrote, and it means no more than an
    // absent key does: the run falls through to the next source.
    const empty = parse(arena, "model = \"\"\n");
    try std.testing.expect(empty.problem == null);
    try std.testing.expectEqualStrings("", empty.model);
}

// A `#` comment trails a key, a value and a table header alike, and the README
// says so. Reading the name off the whole header line made a labelled table
// name no table at all, so every key under it was reported as an unknown key.
test "a comment trails a key, a value and a table header" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const commented = parse(
        arena,
        "# the sandbox.\n" ++
            "[sandbox] # where writes may go\n" ++
            "enabled = true # on\n" ++
            "writable = [\"/tmp\"] # scratch\n",
    );
    try std.testing.expect(commented.problem == null);
    try std.testing.expect(commented.sandbox.enabled);
    try std.testing.expectEqualStrings("/tmp", commented.sandbox.writable[0]);

    // A table that is not ours stays not ours with a comment on it too, and
    // something after the closing bracket that is neither is not a header at
    // all.
    const labelled = parse(arena, "[model] # somebody else's\nskills = [\"x\"]\n");
    try std.testing.expect(labelled.problem == null);
    try std.testing.expect(labelled.skills == null);

    // A bracket in the comment closes the header, so `[tools.ast] # off ]` was
    // read as a name that was neither empty nor a comment: the whole table was
    // reported as a key this file does not use, and every key under it was
    // dropped without a word. The tool stayed on, and nothing named it.
    const bracketed = parse(
        arena,
        "[sandbox] # see ] here\nenabled = true\n",
    );
    try std.testing.expect(bracketed.problem == null);
    try std.testing.expect(bracketed.sandbox.enabled);

    // And a name that is not ours, with a bracket in the comment, is still not
    // ours: this is about where the header ends, not about what follows it.
    const bracketed_ours = parse(arena, "[tools.ast] # off ] per the review\nenabled = false\n");
    try std.testing.expect(bracketed_ours.problem == null);
    try std.testing.expect(bracketed_ours.disabled_tools.contains(.ast));
}

// A `#` between the quotes is text, so the closing quote is found before any
// comment is cut. Cutting at the first `#` instead left the opening quote glued
// to the front of the value. A quote with no closing one is not a value at all,
// rather than the rest of the line taken as one.
test "a hash inside a quoted value is text, not a comment" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try std.testing.expectEqualStrings("lite # off", unquote(arena, "\"lite # off\"").?);
    try std.testing.expectEqualStrings("lite", unquote(arena, "\"lite\" # a comment").?);
    try std.testing.expectEqualStrings("lite # off", unquote(arena, "'lite # off'").?);
    try std.testing.expectEqualStrings("lite ", unquote(arena, "lite # a comment").?);
    try std.testing.expectEqual(@as(?[]const u8, null), unquote(arena, "\"lite # off"));
    try std.testing.expectEqualStrings("l", unquote(arena, "l").?);
    try std.testing.expectEqualStrings("", unquote(arena, "").?);
}

// The escapes of a basic string are the value, and a `#`, a `,` or a `;` behind
// one of them is text like any other. Reading a basic string as though every
// `"` ended it cut the value at the first `\"` in it, so a url with a quoted
// query parameter reached the run with the rest of the line inside it, and a
// `\uXXXX` for a character outside ASCII reached the provider as six literal
// characters. A lone surrogate is refused rather than encoded, because UTF-8
// has no spelling for one.
test "a basic string carries its escapes, and a literal string carries none" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // The closing quote is the one that is not escaped, and the escapes decode
    // to the bytes they name.
    try std.testing.expectEqualStrings("say \"hi\"", unquote(arena, "\"say \\\"hi\\\"\"").?);
    try std.testing.expectEqualStrings("a\\b", unquote(arena, "\"a\\\\b\"").?);
    try std.testing.expectEqualStrings("a\tb\nc", unquote(arena, "\"a\\tb\\nc\"").?);
    // A `#` behind an escaped quote is still inside the string, so it is not a
    // comment and the value does not end at it.
    try std.testing.expectEqualStrings("a \"# b", unquote(arena, "\"a \\\"# b\" # comment").?);

    // A character outside ASCII written as an escape is the character, as
    // UTF-8: the decoded value is the same bytes a literal one gives.
    try std.testing.expectEqualStrings("caf\u{e9}", unquote(arena, "\"caf\\u00e9\"").?);
    try std.testing.expectEqualStrings("\u{1f600}", unquote(arena, "\"\\U0001f600\"").?);
    // A literal one is copied through byte for byte, and a string with no
    // escape at all is the caller's own bytes rather than a copy of them.
    const literal = "caf\u{e9} \u{1f600}";
    try std.testing.expectEqualStrings(literal, unquote(arena, "\"" ++ literal ++ "\"").?);

    // A single-quoted value is a literal string: nothing in it is an escape, so
    // a backslash is a backslash and a `\"` is two characters.
    try std.testing.expectEqualStrings("a\\tb", unquote(arena, "'a\\tb'").?);
    try std.testing.expectEqualStrings("\\u00e9", unquote(arena, "'\\u00e9'").?);

    // What cannot be read is not a value. A lone surrogate, a half of a
    // supplementary character, has no UTF-8 spelling and is refused; so is an
    // escape TOML does not define, a short one, and one past the last code
    // point.
    try std.testing.expectEqual(@as(?[]const u8, null), unquote(arena, "\"\\ud800\""));
    try std.testing.expectEqual(@as(?[]const u8, null), unquote(arena, "\"\\udfff\\udbff\""));
    try std.testing.expectEqual(@as(?[]const u8, null), unquote(arena, "\"\\U00110000\""));
    try std.testing.expectEqual(@as(?[]const u8, null), unquote(arena, "\"\\q\""));
    try std.testing.expectEqual(@as(?[]const u8, null), unquote(arena, "\"\\u00\""));
    try std.testing.expectEqual(@as(?[]const u8, null), unquote(arena, "\"\\"));
    // A `#` that is not escaped is still a comment on a value that has no
    // closing quote, and the value is refused rather than cut.
    try std.testing.expectEqual(@as(?[]const u8, null), unquote(arena, "\"unterminated # cut here"));

    // And a config reads through the whole path: the escapes are decoded
    // before the value is validated, and a value that cannot be decoded is
    // named as a bad one rather than kept as the text it was written in.
    const url = parse(arena, "base_url = \"https://h/a?b=\\\"x\\\"&c=\\u00e9\"\n");
    try std.testing.expect(url.problem == null);
    try std.testing.expectEqualStrings("https://h/a?b=\"x\"&c=\u{e9}", url.base_url);
    const surrogate = parse(arena, "base_url = \"https://h/\\ud800\"\n");
    try std.testing.expectEqualStrings("base_url", surrogate.problem.?.key);
}

// A list is cut on the separators outside the quotes, which a `,` behind an
// escape is not. `splitBracketed` and `indexOutsideQuotes` read the two quoting
// forms the way `unquote` does, so the element and the comment are found at the
// same place the value ends.
test "a separator behind an escape stays inside the element" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const list = parse(arena, "deny_commands = [\"echo \\\"a,b\\\"\", \"rm -rf / # go\"]\n");
    try std.testing.expect(list.problem == null);
    try std.testing.expectEqual(@as(usize, 2), list.deny_commands.len);
    try std.testing.expectEqualStrings("echo \"a,b\"", list.deny_commands[0]);
    try std.testing.expectEqualStrings("rm -rf / # go", list.deny_commands[1]);
}

test "a config an editor saved with a byte order mark reads the same" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const first = parse(arena, chat.bom ++ "system_prompt_extra = \"x\"\n");
    try std.testing.expect(first.problem == null);
    try std.testing.expectEqualStrings("x", first.system_prompt_extra);

    const tabled = parse(arena, chat.bom ++ "[sandbox]\nenabled = true\n");
    try std.testing.expect(tabled.problem == null);
    try std.testing.expect(tabled.sandbox.enabled);

    // A mark on a later line belongs to that line's key, not to the file, so
    // the key ahead of it is still read and the one it hides is still an
    // unknown key, reported as one.
    const later = parse(arena, "system_prompt_extra = \"x\"\n" ++ chat.bom ++ "skills = []\n");
    try std.testing.expectEqualStrings("x", later.system_prompt_extra);
    try std.testing.expect(later.skills == null);
    try std.testing.expectEqualStrings(chat.bom ++ "skills", later.problem.?.key);
}

test "skills are a list of directories, and absent is not the same as empty" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // Absent: the default root applies, which the caller is told by the null.
    try std.testing.expect((parse(arena, "system_prompt_extra = \"x\"\n")).skills == null);

    const listed = parse(arena, "skills = [\"./one\", '~/.microagent/skills', \"./two\"]\n");
    try std.testing.expect(listed.problem == null);
    try std.testing.expectEqual(@as(usize, 3), listed.skills.?.len);
    try std.testing.expectEqualStrings("./one", listed.skills.?[0]);
    try std.testing.expectEqualStrings("~/.microagent/skills", listed.skills.?[1]);
    try std.testing.expectEqualStrings("./two", listed.skills.?[2]);

    // An empty list turns skills off, and is a statement the caller can tell
    // from a file that never mentioned them.
    const none = parse(arena, "skills = []\n");
    try std.testing.expect(none.problem == null);
    try std.testing.expectEqual(@as(usize, 0), none.skills.?.len);

    // A value that is not a list of strings is refused rather than read as an
    // empty list, which would silently turn skills off.
    const bad = parse(arena, "skills = \"~/skills\"\n");
    try std.testing.expectEqualStrings("skills", bad.problem.?.key);
    try std.testing.expect(bad.skills == null);

    // A comment trails a list the way it trails a scalar, and a comma inside a
    // quoted element is text: cutting the line at the first `#` or the first
    // `,` would read a directory nobody named.
    const commented = parse(arena, "skills = [\"./one\", \"./two\"] # where they are\n");
    try std.testing.expect(commented.problem == null);
    try std.testing.expectEqual(@as(usize, 2), commented.skills.?.len);
    const comma = parse(arena, "skills = [\"./a,b\", \"./c\"]\n");
    try std.testing.expectEqual(@as(usize, 2), comma.skills.?.len);
    try std.testing.expectEqualStrings("./a,b", comma.skills.?[0]);
    try std.testing.expectEqualStrings("./c", comma.skills.?[1]);
}

// A list written over several lines is TOML and a hand-written file's ordinary
// shape once it grows. Read one line at a time it left the key at its default,
// which for a deny list is the empty one: a file denying sudo ran without the
// denial, and the line naming the refusal could not say what was dropped.
test "a list or a table that runs over several lines is read whole" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const denied = parse(arena,
        \\deny_commands = [
        \\  "sudo",
        \\
        \\  "su",   # and the rest of the list
        \\  "shutdown",
        \\]
        \\
    );
    try std.testing.expect(denied.problem == null);
    try std.testing.expectEqual(@as(usize, 3), denied.deny_commands.len);
    try std.testing.expectEqualStrings("shutdown", denied.deny_commands[2]);

    const writable = parse(arena,
        \\[sandbox]
        \\enabled = true
        \\writable = [
        \\  "build",
        \\  "dist",
        \\]
        \\
    );
    try std.testing.expect(writable.problem == null);
    try std.testing.expectEqual(@as(usize, 2), writable.sandbox.writable.len);
    try std.testing.expectEqualStrings("dist", writable.sandbox.writable[1]);

    // A bracket inside a string is text, so the value is not closed early and
    // the element that carries it is read whole.
    const bracket = parse(arena,
        \\deny_commands = [
        \\  "echo [a]",
        \\  "tail -f",
        \\]
        \\
    );
    try std.testing.expect(bracket.problem == null);
    try std.testing.expectEqual(@as(usize, 2), bracket.deny_commands.len);
    try std.testing.expectEqualStrings("echo [a]", bracket.deny_commands[0]);

    const env = parse(arena,
        \\[[mcp]]
        \\name = "fs"
        \\command = "npx"
        \\env = {
        \\  LOG = "debug",
        \\  LEVEL = "1",
        \\}
        \\
    );
    // The four presets are on by default and are servers too, so this is the
    // one table the file wrote rather than the only server in the run.
    var found: ?mcp_mod.Entry = null;
    for (env.mcp) |entry| {
        if (std.mem.eql(u8, entry.name, "fs")) found = entry;
    }
    const fs = found orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), fs.env.len);
    try std.testing.expectEqualStrings("LEVEL", fs.env[1][0]);

    // A comment is not part of the value, so a bracket in one neither closes it
    // nor sends the reader looking for the line that would: the table under a
    // commented list is still read.
    const commented = parse(arena,
        \\deny_commands = ["sudo"]   # deny [a] and [b] too
        \\[sandbox]
        \\enabled = true
        \\
    );
    try std.testing.expect(commented.problem == null);
    try std.testing.expectEqual(@as(usize, 1), commented.deny_commands.len);
    try std.testing.expect(commented.sandbox.enabled);

    // A list that is never closed is named, and the table under it is still
    // read: one missing bracket must not cost the run the rest of the file.
    const unclosed = parse(arena,
        \\deny_commands = [
        \\  "sudo",
        \\[sandbox]
        \\enabled = true
        \\writable = ["build"]
        \\
    );
    try std.testing.expectEqual(Problem.Kind.bad_value, unclosed.problem.?.kind);
    try std.testing.expectEqual(@as(usize, 0), unclosed.deny_commands.len);
    try std.testing.expect(unclosed.sandbox.enabled);
    try std.testing.expectEqual(@as(usize, 1), unclosed.sandbox.writable.len);
}

test "deny_commands is one top-level list, and no other spelling is read" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const top = parse(arena, "deny_commands = [\"sudo\", \"su\"]\n");
    try std.testing.expect(top.problem == null);
    try std.testing.expectEqual(@as(usize, 2), top.deny_commands.len);
    try std.testing.expectEqualStrings("sudo", top.deny_commands[0]);
    try std.testing.expectEqualStrings("su", top.deny_commands[1]);

    const removed = [_][]const u8{
        "command_filter = [\"sudo\"]\n",
        "denied_commands = [\"sudo\"]\n",
        "[commands]\ndeny = [\"sudo\"]\n",
        "[command_filter]\ndeny_commands = [\"sudo\"]\n",
    };
    for (removed) |text| {
        const config = parse(arena, text);
        std.testing.expectEqual(Problem.Kind.unknown_key, config.problem.?.kind) catch |err| {
            std.debug.print("text {s}", .{text});
            return err;
        };
        try std.testing.expectEqual(@as(usize, 0), config.deny_commands.len);
    }

    // A bare string is not a list.
    const single = parse(arena, "deny_commands = \"sudo\"\n");
    try std.testing.expectEqualStrings("deny_commands", single.problem.?.key);
    try std.testing.expectEqual(Problem.Kind.bad_value, single.problem.?.kind);
    try std.testing.expectEqual(@as(usize, 0), single.deny_commands.len);
}

// A list declared twice is joined, so a denied command or a writable root from
// either declaration is in force. The join is a copy, and a copy that could not
// be made used to leave the key holding the first declaration with nothing
// said: a denied command the run then allows, read from outside as a run whose
// deny list was short by one entry. The values already read stay, and the key
// is named.
test "a list declared twice is joined, and a join that fails names the key" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const both = parse(arena,
        \\[sandbox]
        \\writable = ["build"]
        \\writable = ["dist", "out"]
        \\
    );
    try std.testing.expect(both.problem == null);
    try std.testing.expectEqual(@as(usize, 3), both.sandbox.writable.len);
    try std.testing.expectEqualStrings("build", both.sandbox.writable[0]);
    try std.testing.expectEqualStrings("dist", both.sandbox.writable[1]);
    try std.testing.expectEqualStrings("out", both.sandbox.writable[2]);

    // The join that cannot be made keeps what the file already declared, and
    // names the key rather than leaving a deny list short by an entry the
    // operator wrote down. The first allocation is the copy, so failing it is
    // the whole of that failure.
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var config = Config{};
    const first = [_][]const u8{"sudo"};
    const second = [_][]const u8{"su"};
    const joined = addToList(&config, failing.allocator(), "deny_commands", &first, &second);
    try std.testing.expectEqualSlices([]const u8, &first, joined);
    try std.testing.expectEqual(Problem.Kind.list_truncated, config.problem.?.kind);
    try std.testing.expectEqualStrings("deny_commands", config.problem.?.key);
}

// Every way a server the file wrote down fails to reach `config.mcp` says so.
// A server that is skipped with a name the operator cannot read is one the
// model is never offered the tools of, and the file is the only place the
// operator wrote them down.
test "an MCP server this run cannot record is named, not dropped in silence" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // The `[[mcp]]` header opens the server, so this allocation is the first
    // one the reader makes and the only one needed to lose a whole table.
    var failing: std.testing.FailingAllocator = .init(arena, .{ .fail_index = 0 });
    const dropped = parse(failing.allocator(), "[[mcp]]\nname = \"fs\"\ncommand = \"npx\"\n");
    try std.testing.expectEqual(Problem.Kind.server_dropped, dropped.problem.?.kind);
    try std.testing.expectEqualStrings("[[mcp]]", dropped.problem.?.key);
    try std.testing.expectEqual(@as(usize, 0), dropped.mcp.len);
}

// A duplicate this reader cannot record is named as untracked rather than
// read as a first declaration: the append that loses the first table header
// (or the first top-level key) is the one that has to say so, because the
// second declaration is what the operator is never told about otherwise.
test "a repetition the reader cannot record is named as untracked, not read as a first" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // Depth-limited arena whose first allocation fails: a table header's
    // `writtenBefore` append is the allocation that loses the table.
    var failing_tables: std.testing.FailingAllocator = .init(arena, .{ .fail_index = 0 });
    const tabled = parse(failing_tables.allocator(), "[skills]\n[skills]\n");
    try std.testing.expectEqual(Problem.Kind.duplicate_untracked, tabled.problem.?.kind);
    try std.testing.expectEqualStrings("skills", tabled.problem.?.key);

    // A top-level key is recorded the same way: fail the `seen_keys` append
    // and the repetition it would have named goes unnamed unless the loss
    // itself is named. The qualified name is printed first by this reader,
    // so the allocation that loses the key is the one counted here.
    var failing_keys: std.testing.FailingAllocator = .init(arena, .{ .fail_index = 0 });
    const keyed = parse(failing_keys.allocator(), "model = \"a\"\nmodel = \"b\"\n");
    try std.testing.expect(keyed.problem != null);
    try std.testing.expect(keyed.problem.?.kind == .duplicate_untracked);
    try std.testing.expectEqualStrings("model", keyed.problem.?.key);
}

test "the sandbox is the [sandbox] table with enabled and writable, and only true or false" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const tabled = parse(arena, "[sandbox]\nenabled = true\nwritable = [\".\", \"/tmp\", \"/var/log\"]\n");
    try std.testing.expect(tabled.problem == null);
    try std.testing.expect(tabled.sandbox_problem == null);
    try std.testing.expect(tabled.sandbox.enabled);
    try std.testing.expectEqual(@as(usize, 3), tabled.sandbox.writable.len);
    try std.testing.expectEqualStrings(".", tabled.sandbox.writable[0]);
    try std.testing.expectEqualStrings("/tmp", tabled.sandbox.writable[1]);
    try std.testing.expectEqualStrings("/var/log", tabled.sandbox.writable[2]);

    // The spelling this file once took, outside the table it belongs in, is a
    // key the file does not define and nothing else.
    const legacy = parse(arena, "sandbox = true\n");
    try std.testing.expectEqual(Problem.Kind.unknown_key, legacy.problem.?.kind);
    try std.testing.expect(legacy.sandbox_problem == null);
    try std.testing.expect(!legacy.sandbox.enabled);

    // Inside the table, a key it does not have is a sandbox the run cannot
    // honor: the file asked to be confined and the run would not be.
    const removed = [_][]const u8{
        "[sandbox]\nenable = true\n",
        "[sandbox]\nallow_write = [\"/tmp\"]\n",
        "[sandbox]\nwriteable = [\"/tmp\"]\n",
        "[sandbox]\nsystem_prompt_extra = \"x\"\n",
    };
    for (removed) |text| {
        const config = parse(arena, text);
        try std.testing.expectEqual(Problem.Kind.unknown_key, config.sandbox_problem.?.kind);
        // Noted as a default kept would be the wrong line: this run does not
        // start, so the stop's own message is the one line it gets.
        try std.testing.expect(config.problem == null);
        try std.testing.expect(!config.sandbox.enabled);
        try std.testing.expectEqual(@as(usize, 0), config.sandbox.writable.len);
    }

    const single = parse(arena, "[sandbox]\nwritable = \"/var/tmp\"\n");
    try std.testing.expectEqual(Problem.Kind.bad_value, single.sandbox_problem.?.kind);
    try std.testing.expectEqualStrings("writable", single.sandbox_problem.?.key);
    try std.testing.expect(single.problem == null);

    // Only the TOML spellings are booleans, quoted or not.
    const not_bool = [_][]const u8{ "1", "yes", "on", "True", "TRUE", "\"true\"", "0", "off", "" };
    for (not_bool) |value| {
        const text = try arena.print("[sandbox]\nenabled = {s}\n", .{value});
        const config = parse(arena, text);
        try std.testing.expectEqualStrings("enabled", config.sandbox_problem.?.key);
        try std.testing.expectEqual(Problem.Kind.bad_value, config.sandbox_problem.?.kind);
        try std.testing.expect(config.problem == null);
        try std.testing.expect(!config.sandbox.enabled);
    }
    const commented = parse(arena, "[sandbox]\nenabled = true # on\n");
    try std.testing.expect(commented.problem == null);
    try std.testing.expect(commented.sandbox_problem == null);
    try std.testing.expect(commented.sandbox.enabled);
}

test "hooks table parses commands and timeout_ms, and rejects invalid values and unknown keys" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // Default config has no hooks enabled and 10_000 ms timeout.
    const empty = parse(arena, "");
    try std.testing.expect(empty.problem == null);
    try std.testing.expect(!empty.hooks.anyEnabled());
    try std.testing.expectEqual(@as(u64, 10_000), empty.hooks.timeout_ms);

    // Valid [hooks] table with trimming, comments, and single/double quotes.
    const valid = parse(arena,
        \\[hooks]
        \\pre_tool = "  ./check.sh  " # guard
        \\post_tool = 'echo done'
        \\on_edit = "gofmt -w ."
        \\on_stop = "notify-send done"
        \\timeout_ms = 5_000 # 5 seconds
        \\
    );
    try std.testing.expect(valid.problem == null);
    try std.testing.expect(valid.hooks.anyEnabled());
    try std.testing.expectEqualStrings("./check.sh", valid.hooks.pre_tool.?);
    try std.testing.expectEqualStrings("echo done", valid.hooks.post_tool.?);
    try std.testing.expectEqualStrings("gofmt -w .", valid.hooks.on_edit.?);
    try std.testing.expectEqualStrings("notify-send done", valid.hooks.on_stop.?);
    try std.testing.expectEqual(@as(u64, 5_000), valid.hooks.timeout_ms);

    // Empty and whitespace-only strings are treated as unset/null.
    const blank = parse(arena,
        \\[hooks]
        \\pre_tool = ""
        \\post_tool = "   \t  "
        \\on_edit = ''
        \\on_stop = " "
        \\timeout_ms = 100
        \\
    );
    try std.testing.expect(blank.problem == null);
    try std.testing.expect(!blank.hooks.anyEnabled());
    try std.testing.expect(blank.hooks.pre_tool == null);
    try std.testing.expect(blank.hooks.post_tool == null);
    try std.testing.expect(blank.hooks.on_edit == null);
    try std.testing.expect(blank.hooks.on_stop == null);
    try std.testing.expectEqual(@as(u64, 100), blank.hooks.timeout_ms);

    // Upper boundary timeout_ms = 60_000 is accepted.
    const upper = parse(arena, "[hooks]\ntimeout_ms = 60_000\n");
    try std.testing.expect(upper.problem == null);
    try std.testing.expectEqual(@as(u64, 60_000), upper.hooks.timeout_ms);

    // Non-string values and NUL bytes are rejected as bad_value.
    for ([_][]const u8{
        "[hooks]\npre_tool = 123\n",
        "[hooks]\npost_tool = true\n",
        "[hooks]\non_edit = [\"a\"]\n",
        "[hooks]\non_stop = bare\n",
        "[hooks]\npre_tool = \"echo \\u0000bad\"\n",
    }) |text| {
        const cfg = parse(arena, text);
        try std.testing.expect(cfg.problem != null);
        try std.testing.expectEqual(Problem.Kind.bad_value, cfg.problem.?.kind);
        try std.testing.expect(!cfg.hooks.anyEnabled());
    }

    // Out-of-range and non-integer timeout_ms values are rejected as bad_value.
    for ([_][]const u8{
        "[hooks]\ntimeout_ms = 0\n",
        "[hooks]\ntimeout_ms = 99\n",
        "[hooks]\ntimeout_ms = 60001\n",
        "[hooks]\ntimeout_ms = -500\n",
        "[hooks]\ntimeout_ms = \"5000\"\n",
        "[hooks]\ntimeout_ms = true\n",
    }) |text| {
        const cfg = parse(arena, text);
        try std.testing.expect(cfg.problem != null);
        try std.testing.expectEqual(Problem.Kind.bad_value, cfg.problem.?.kind);
        try std.testing.expectEqualStrings("timeout_ms", cfg.problem.?.key);
        try std.testing.expectEqual(@as(u64, 10_000), cfg.hooks.timeout_ms);
    }

    // Unknown keys under [hooks] are recorded as unknown_key.
    const unknown = parse(arena, "[hooks]\npre_tools = \"echo hi\"\n");
    try std.testing.expect(unknown.problem != null);
    try std.testing.expectEqual(Problem.Kind.unknown_key, unknown.problem.?.kind);
    try std.testing.expectEqualStrings("pre_tools", unknown.problem.?.key);
}

const preset_count = @typeInfo(mcp_mod.Preset).@"enum".field_names.len;

test "an MCP server is one [[mcp]] table, and a broken one is named and skipped" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const text =
        \\[[mcp]]
        \\name = "fs"
        \\command = "npx"
        \\args = ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"]
        \\env = { LOG = "debug", MODE = "ro" }
        \\
        \\[[mcp]]
        \\name = "git"
        \\command = "mcp-git"
        \\
        \\[[mcp]]
        \\name = "no-command"
        \\
    ;
    const config = parse(arena, text);
    // The third table has no command, so it is skipped and named rather than
    // reaching a spawn with an empty argv. The name is the one the file gave
    // it: a file with several tables has to say which of them was dropped.
    try std.testing.expectEqualStrings("no-command", config.problem.?.key);
    try std.testing.expectEqual(Problem.Kind.bad_server, config.problem.?.kind);
    try std.testing.expectEqual(@as(usize, 2), config.mcp.len);
    try std.testing.expectEqualStrings("fs", config.mcp[0].name);
    try std.testing.expectEqualStrings("npx", config.mcp[0].command);
    try std.testing.expectEqual(@as(usize, 3), config.mcp[0].args.len);
    try std.testing.expectEqualStrings("/tmp", config.mcp[0].args[2]);
    try std.testing.expectEqual(@as(usize, 2), config.mcp[0].env.len);
    try std.testing.expectEqualStrings("LOG", config.mcp[0].env[0][0]);
    try std.testing.expectEqualStrings("debug", config.mcp[0].env[0][1]);
    // A table with no args or env carries empty lists, not nulls.
    try std.testing.expectEqualStrings("git", config.mcp[1].name);
    try std.testing.expectEqual(@as(usize, 0), config.mcp[1].args.len);
    try std.testing.expectEqual(@as(usize, 0), config.mcp[1].env.len);

    // A comment trails `args` and `env` the way it trails any other value.
    const commented = parse(arena, "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nargs = [\"-y\", \"x\"] # flags\nenv = { K = \"v\" } # one\n");
    try std.testing.expect(commented.problem == null);
    try std.testing.expectEqual(@as(usize, 2), commented.mcp[0].args.len);
    try std.testing.expectEqualStrings("x", commented.mcp[0].args[1]);
    try std.testing.expectEqual(@as(usize, 1), commented.mcp[0].env.len);
    try std.testing.expectEqualStrings("v", commented.mcp[0].env[0][1]);

    // A quoted key is the same name as a bare one: the quotes are how the file
    // spells it, not part of what the variable is called. Before this the
    // quotes reached the child, and the server saw a variable named `"LOG"`.
    const quoted_key = parse(arena, "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nenv = { \"LOG\" = \"debug\" }\n");
    try std.testing.expect(quoted_key.problem == null);
    try std.testing.expectEqual(@as(usize, 1), quoted_key.mcp[0].env.len);
    try std.testing.expectEqualStrings("LOG", quoted_key.mcp[0].env[0][0]);
    try std.testing.expectEqualStrings("debug", quoted_key.mcp[0].env[0][1]);

    // A key this reader does not have inside a table is a problem like any
    // other, and the entry still applies.
    const extra = parse(arena, "[[mcp]]\nname = \"a\"\ncommand = \"b\"\ncwd = \"/tmp\"\n");
    try std.testing.expectEqualStrings("cwd", extra.problem.?.key);
    try std.testing.expectEqual(@as(usize, 1), extra.mcp.len);

    // A server name is half of every exposed tool name, so a name that cannot
    // be spelled is refused here rather than offered to a provider inside
    // `mcp__bad name__tool`. It is named as the name, not as a table with no
    // usable name, which is what the message used to say about it.
    const bad_name = parse(arena, "[[mcp]]\nname = \"bad name\"\ncommand = \"b\"\n");
    try std.testing.expectEqual(Problem.Kind.bad_server_name, bad_name.problem.?.kind);
    try std.testing.expectEqualStrings("bad name", bad_name.problem.?.key);
    try std.testing.expectEqual(@as(usize, 0), bad_name.mcp.len);
    const double = parse(arena, "[[mcp]]\nname = \"a__b\"\ncommand = \"b\"\n");
    try std.testing.expectEqual(Problem.Kind.bad_server_name, double.problem.?.kind);

    // A table that says both forms is a table that cannot be run, and each way
    // of saying it is its own message. A `timeout` under a `command` is the
    // ordinary way to write it, and it used to be reported as a table with no
    // command and no name: both of which the file carried, in plain sight.
    const mixed = parse(arena, "[[mcp]]\nname = \"a\"\ncommand = \"b\"\ntimeout = 30\n");
    try std.testing.expectEqual(Problem.Kind.mixed_server, mixed.problem.?.kind);
    try std.testing.expectEqualStrings("a", mixed.problem.?.key);
    try std.testing.expectEqual(@as(usize, 0), mixed.mcp.len);
    const both = parse(arena, "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nurl = \"https://x.example/mcp\"\n");
    try std.testing.expectEqual(Problem.Kind.mixed_server, both.problem.?.kind);
    // The option belongs to a url server alone, and a url server that also
    // carries it is the same mistake read the other way round.
    const args_and_url = parse(arena, "[[mcp]]\nname = \"a\"\nurl = \"https://x.example/mcp\"\nargs = [\"-y\"]\n");
    try std.testing.expectEqual(Problem.Kind.mixed_server, args_and_url.problem.?.kind);

    // A url that is not one this run will POST to, checked where it is read
    // rather than at the first call a turn later.
    const bad_url = parse(arena, "[[mcp]]\nname = \"a\"\nurl = \"not a url\"\n");
    try std.testing.expectEqual(Problem.Kind.bad_url, bad_url.problem.?.kind);
    try std.testing.expectEqualStrings("a", bad_url.problem.?.key);
    try std.testing.expectEqual(@as(usize, 0), bad_url.mcp.len);
    // Userinfo in a url would answer the server's challenge with a credential
    // the file spelled in the clear, so it is refused the same way.
    const userinfo = parse(arena, "[[mcp]]\nname = \"a\"\nurl = \"https://me:pw@x.example/mcp\"\n");
    try std.testing.expectEqual(Problem.Kind.bad_url, userinfo.problem.?.kind);
    const clear = parse(arena, "[[mcp]]\nname = \"a\"\nurl = \"http://x.example/mcp\"\n");
    try std.testing.expectEqual(Problem.Kind.bad_url, clear.problem.?.kind);

    // A value the reader could not use drops the server rather than starting
    // it without the setting the file asked for.
    const unusable = parse(arena, "[[mcp]]\nname = \"a\"\nurl = \"https://x.example/mcp\"\ntimeout = 0\n");
    try std.testing.expectEqual(Problem.Kind.unusable_server, unusable.problem.?.kind);
    try std.testing.expectEqualStrings("a", unusable.problem.?.key);

    // A table whose name was never read is named by the header, which is the
    // text a reader searching the file looks for.
    const unnamed = parse(arena, "[[mcp]]\ncommand = \"b\"\n");
    try std.testing.expectEqual(Problem.Kind.bad_server_name, unnamed.problem.?.kind);
    try std.testing.expectEqualStrings(mcp_header, unnamed.problem.?.key);

    // Two tables with one name would collide on one exposed name, so the
    // second is skipped and named.
    const twice = parse(arena, "[[mcp]]\nname = \"a\"\ncommand = \"b\"\n[[mcp]]\nname = \"a\"\ncommand = \"c\"\n");
    try std.testing.expectEqual(Problem.Kind.duplicate_server, twice.problem.?.kind);
    try std.testing.expectEqual(@as(usize, 1), twice.mcp.len);
    try std.testing.expectEqualStrings("b", twice.mcp[0].command);

    // Args that are not a list, and an env that is not an inline table, are
    // refused rather than read as empty.
    const bad_args = parse(arena, "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nargs = \"-y\"\n");
    try std.testing.expectEqualStrings("args", bad_args.problem.?.key);
    const bad_env = parse(arena, "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nenv = [\"K\"]\n");
    try std.testing.expectEqualStrings("env", bad_env.problem.?.key);

    // `[mcp]`, one bracket short of the header the servers are declared under.
    // The keys under it are a table nobody else writes, so they are named
    // rather than passed over: a run whose server never starts is a run whose
    // tools are missing, and silence reads as a server that had none to give.
    const one_bracket = parse(arena, "[mcp]\nname = \"a\"\ncommand = \"b\"\n");
    try std.testing.expectEqualStrings("[mcp]", one_bracket.problem.?.key);
    try std.testing.expectEqual(Problem.Kind.unknown_key, one_bracket.problem.?.kind);
    try std.testing.expectEqual(@as(usize, 0), one_bracket.mcp.len);
}

// The four keys that configure a remote endpoint are written the same way
// wherever they belong, and a copy of a preset table under a built-in name
// carries all four into a table that takes none of them. Silence there is the
// worst answer: `timeout` beside `[tools.bash]` reads as a timeout for the
// tool, and the run takes the default, so the line that names the mistake is
// the only thing that tells the operator which table the key belongs in.
test "a preset key under a built-in tool table is named, with the table" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    for ([_][]const u8{ "url", "api_key_env", "api_key_header", "timeout", "retries" }) |key| {
        const text = try arena.print("[tools.bash]\nenabled = true\n{s} = \"x\"\n", .{key});
        const config = parse(arena, text);
        const problem = config.problem orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(Problem.Kind.unknown_key, problem.kind);
        try std.testing.expectEqualStrings(key, problem.key);
        // The table is named, so the diagnostic can tell the operator where the
        // key goes rather than only what was written.
        try std.testing.expectEqualStrings("bash", problem.where);
        // Nothing was configured by it: a built-in is on until a file says
        // otherwise, and this file said `enabled = true`.
        try std.testing.expectEqual(@as(usize, 0), config.disabled_tools.count());
    }

    // The same key inside the preset table it belongs to is no problem at all,
    // and names nothing.
    const preset = parse(arena, "[tools.context7]\nenabled = true\ntimeout = 9\napi_key_env = \"C7\"\n");
    try std.testing.expect(preset.problem == null);
    try std.testing.expectEqualStrings("C7", preset.presets.get(.context7).api_key_env);
    try std.testing.expectEqual(@as(u32, 9), preset.presets.get(.context7).timeout_s);

    // A misspelled key in a preset table is the same line, and says the table
    // as well: the key is what has to be corrected.
    const typo = parse(arena, "[tools.deepwiki]\ntimeout_s = 9\n");
    try std.testing.expectEqualStrings("timeout_s", typo.problem.?.key);
    try std.testing.expectEqualStrings("deepwiki", typo.problem.?.where);
}

// A table written twice is two values for one setting, and only the last of
// them is in force, which is the shape of a file somebody edited by pasting a
// new table below the old one: `enabled = false` in one `[tools.<name>]` table
// and a later table saying `true` is a tool they meant to switch off and a run
// where it is on. The tables that decide what the run may do are held to one per
// name and stop the run, like a `[sandbox]` line the reader cannot read and a
// `[tools.<name>]` key it cannot use. A key written twice is not this: two lines
// for one key in one table stay read as the last of them, and the same key in
// two different tables is two settings.
test "a table written twice is named, and the two that decide the run stop it" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const sandbox = parse(arena, "[sandbox]\nenabled = true\n[sandbox]\nenabled = true\n");
    try std.testing.expectEqualStrings("[sandbox]", sandbox.sandbox_problem.?.key);
    try std.testing.expect(sandbox.sandbox_problem.?.kind == .duplicate_table);

    const tool = parse(arena, "[tools.git]\nenabled = false\n[tools.git]\nenabled = true\n");
    try std.testing.expectEqualStrings("git", tool.tool_problem.?.name);
    try std.testing.expectEqualStrings("", tool.tool_problem.?.key);
    try std.testing.expect(tool.tool_problem.?.kind == .duplicate_table);

    // A table the run has no rule for keeps the last of the two and says so.
    const other = parse(arena, "[skills]\n[skills]\n");
    try std.testing.expect(other.problem.?.kind == .duplicate_table);
    try std.testing.expectEqualStrings("[skills]", other.problem.?.key);

    // A key written twice in one table is still the last of the two, and the
    // same key in two tables is two settings: neither is a table twice.
    const key = parse(arena, "[tools.git]\nenabled = false\nenabled = false\n");
    try std.testing.expect(key.problem == null and key.tool_problem == null);
    try std.testing.expect(key.disabled_tools.contains(.git));

    const keys = parse(arena, "[tools.git]\nenabled = false\n[tools.read]\nenabled = false\n");
    try std.testing.expect(keys.problem == null and keys.tool_problem == null);
    try std.testing.expect(keys.disabled_tools.contains(.read));

    // A `[[mcp]]` table repeats by design, one per server.
    const servers = parse(arena, "[[mcp]]\nname = \"s\"\ncommand = \"/bin/echo\"\n[[mcp]]\nname = \"t\"\ncommand = \"/bin/echo\"\n");
    try std.testing.expect(servers.problem == null);
    try std.testing.expectEqual(@as(usize, 2), servers.mcp.len);

    // A duplicate `[model_limits."id"]` table is the reader's own problem, with
    // the message it already had.
    const limits = parse(arena, "[model_limits.\"vendor/model\"]\ncontext_window = 8\n[model_limits.\"vendor/model\"]\ncontext_window = 9\n");
    try std.testing.expect(limits.problem == null);
    try std.testing.expect(limits.model_limits_problem != null);
}
// `config.example.toml` is the only template the project ships, and a key
// renamed or removed leaves it naming something the reader does not have: the
// file still copies cleanly, and every run a user makes from it prints a
// complaint about a key that was correct when the template was written. Nothing else in the tree would notice, so the
// template is read here and applied.
test "the shipped config template applies" {
    const gpa = std.testing.allocator;
    // The test runs with the build root as its working directory, which is
    // where the template is tracked.
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "config.example.toml", gpa, .limited(max_template_bytes));
    defer gpa.free(text);

    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const config = parse(state.allocator(), text);
    if (config.problem) |p| {
        std.debug.print("\nconfig.example.toml: '{s}' is {s}\n", .{ p.key, @tagName(p.kind) });
        return error.TestUnexpectedResult;
    }

    // Apart from the reply-style addendum, every example in the template is a
    // comment, so a user who copies the file gets nothing that spawns a
    // process, reads a directory they did not write, denies a command they did
    // not name, or offers a query to a third party's search index.
    try std.testing.expect(std.mem.startsWith(u8, config.system_prompt_extra, "Maximum compression."));
    try std.testing.expect(config.agents_files == null);
    try std.testing.expect(config.skills == null);
    try std.testing.expectEqual(@as(usize, 0), config.deny_commands.len);
    try std.testing.expect(!config.sandbox.enabled);
    try std.testing.expectEqual(@as(usize, 0), config.sandbox.writable.len);
    try std.testing.expectEqualStrings("", config.model);
    try std.testing.expectEqualStrings("", config.base_url);
    try std.testing.expectEqualStrings("", config.api_key);
    try std.testing.expectEqual(@as(usize, 0), config.disabled_tools.count());
    try std.testing.expectEqual(@as(usize, 0), config.mcp.len);
}

/// The template is a handful of commented lines; a bigger file is not one.
const max_template_bytes: usize = 64 * 1024;

// The corpus covers the shapes a real config and a wrong one have: keys at the
// root, a table that belongs to something else, single and double quotes, a
// value with a trailing comment, an unterminated quote, a key with no `=`, a
// bare value, multi-line strings open and closed, a skills list, an `[[mcp]]` table with every field and with none, and the same
// key twice.
const config_corpus = [_][]const u8{
    "",
    "\n\n\n",
    "# a comment\nsystem_prompt_extra = \"lite\"\n",
    "system_prompt_extra = 'x'\nsystem_prompt_extra = \"y\"\n",
    "system_prompt_extra",
    "system_prompt_extra =\n",
    "system_prompt_extra = \"\n",
    "system_prompt_extra = \"a\\nb\\\"\"\n",
    "system_prompt_extra = \"a\\",
    "system_prompt_extra = \"a\\q\"\n",
    "system_prompt_extra = \"\"\"\nline\nline\"\"\"\n",
    "system_prompt_extra = \"\"\"\nnever closed\n",
    "system_prompt_extra = '''\r\nx\r\n'''\nskills = []\n",
    "system_prompt_extra = \"\"\"\"\"\"\n",
    "system_prompt_extra = bare # trailing\n",
    "caveman = \"lite\"\nponytail = \"full\"\n",
    "[style]\ncaveman = \"lite\"\n",
    "[commands]\ndeny = [\"sudo\"]\n",
    "[ model ]\nsystem_prompt_extra = \"x\"\n",
    "[]\nkey = 1\n",
    "  system_prompt_extra   =   \"x\"  \r\n",
    "= \"x\"\n",
    "key_without_value = \n",
    "\u{0}system_prompt_extra = \"x\"\n",
    "deny_commands = [\"sudo\", \"rm -rf\"]\n",
    "deny_commands = \"sudo\"\n",
    "[sandbox]\nenabled = true\nwritable = [\".\"]\n",
    "[sandbox]\nenabled = yes\n",
    "skills = []\n",
    "skills = [\"a\"]\n",
    "skills = [\"a\",]\n",
    "skills = [a, b]\n",
    "skills = \"a\"\n",
    "skills = [\n",
    "skills = [\"a\"] # a comment\n",
    "skills = [\"a,b\", \"c\"]\n",
    "skills = [\"a\" # a comment inside\n",
    "[[mcp]]\n",
    "[[mcp]]\nname = \"a\"\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nargs = [\"-y\"]\nenv = { K = \"v\" }\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nargs = []\nenv = {}\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nargs = [\"x\"] # flags\nenv = { K = \"v\" } # one\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nargs = \"x\"\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nenv = { K = }\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nenv = { \"LOG\" = \"d\" }\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nenv = { A=B = \"v\" }\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nenv = { A\x00B = \"v\" }\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nenv = { K = \"a\x00b\" }\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nenv = { K\r = \"v\" }\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\nenv = { K = \"v\rInjected: x\" }\n",
    "[mcp]\nname = \"a\"\ncommand = \"b\"\n",
    "[[mcp]\nname = \"a\"\n",
    "[[  mcp  ]]\nname = \"a\"\ncommand = \"b\"\n",
    "[[mcp]] # a server\nname = \"a\"\ncommand = \"b\"\n",
    "[[mcp]]\nname = \"a b\"\ncommand = \"c\"\n",
    "[[mcp]]\nname = \"a\"\ncommand = \"b\"\n[[mcp]]\nname = \"a\"\ncommand = \"c\"\n",
    "system_prompt_extra = \"x\"\n[[mcp]]\nname = \"a\"\ncommand = \"b\"\nponytail = \"off\"\n",
    "[[mcp]]\nname = \"r\"\nurl = \"https://x.example/mcp\"\napi_key_env = \"K\"\ntimeout = 5\n",
    "[[mcp]]\nname = \"r\"\nurl = \"https://x.example/mcp\"\ncommand = \"b\"\n",
    "[[mcp]]\nname = \"r\"\nurl = \"http://x.example/mcp\"\n",
    "[[mcp]]\nname = \"r\"\ncommand = \"b\"\ntimeout = 5\n",
    "[tools.ast]\nenabled = false\n[tools.git]\nenabled = off\n",
    "[tools.context7]\nenabled = true\nurl = \"https://c.example/mcp\"\napi_key_env = \"C7\"\napi_key_header = \"X-Key\"\ntimeout = 9\n",
    "[tools.web_search]\nenabled = true\ntimeout = 0\n",
    "[tools.nope]\nenabled = false\n",
    "[tools]\nenabled = false\n",
    "[[tools.bash]]\n",
    "[tools.bash]\nurl = \"https://x\"\n",
    "[tools.grep_app]\nenabled = maybe\n",
};

test "a fuzzed config leaves a config the run can act on" {
    try std.testing.fuzz({}, fuzzConfig, .{ .corpus = &config_corpus });
}

fn fuzzConfig(_: void, smith: *std.testing.Smith) !void {
    var raw: [8 * 1024]u8 = undefined;
    const text: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const config = parse(arena, text);

    // The reader either found nothing to say or named something that is in
    // the file, which is the whole claim a caller makes about the `Problem` it
    // turns into a line on stderr. A problem about a server names the server
    // rather than a span of the file, and the name is not always those bytes:
    // one written with an escape is the unescaped text, and a table whose
    // name failed its own rule names itself with a name that rule refuses.
    // The header every server table opens with is pinned where it is read.
    if (config.problem) |p| {
        try std.testing.expect(p.key.len > 0);
        if (!namesServer(p.kind)) try std.testing.expect(std.mem.indexOf(u8, text, p.key) != null);
    }

    // Whatever the file said, the addendum is within its bound.
    try std.testing.expect(config.system_prompt_extra.len <= max_system_prompt_extra_bytes);

    // A server the run will connect to is a whole one: a command or a url, never
    // both or neither, and a url it will actually POST to.
    for (config.mcp) |entry| {
        try std.testing.expect((entry.command.len == 0) != (entry.url.len == 0));
        if (entry.url.len != 0) try std.testing.expect(mcp_mod.validUrl(entry.url));
        try std.testing.expect(entry.timeout_s >= 1 and entry.timeout_s <= mcp_mod.max_timeout_s);
        try std.testing.expect(entry.api_key_env.len == 0 or mcp_mod.validEnvName(entry.api_key_env));
        try std.testing.expect(mcp_mod.validHeaderName(entry.api_key_header));
        // Every name here goes into the child process's environment block, and
        // `Environ.Map.put` asserts on a name carrying a NUL or a `=`: a config
        // the reader accepts must be one the spawn can carry.
        for (entry.env) |pair| try std.testing.expect(mcp_mod.validEnvName(pair[0]));
    }
    if (config.tool_problem) |p| try std.testing.expect(p.kind != .bad_value or p.key.len > 0);

    // The same text read twice says the same thing: the reader holds no state
    // across calls, and the fuzzer would find it if it did.
    const again = parse(arena, text);
    try std.testing.expectEqualStrings(config.system_prompt_extra, again.system_prompt_extra);
    try std.testing.expectEqual(config.problem == null, again.problem == null);
    try std.testing.expectEqual(config.tool_problem == null, again.tool_problem == null);
    try std.testing.expectEqual(config.disabled_tools.count(), again.disabled_tools.count());
    try std.testing.expectEqual(config.mcp.len, again.mcp.len);
    try std.testing.expectEqual(config.skills == null, again.skills == null);
    if (config.skills) |dirs| {
        try std.testing.expectEqual(dirs.len, again.skills.?.len);
        for (dirs, again.skills.?) |a, b| try std.testing.expectEqualStrings(a, b);
    }
}

test "every built-in tool is on until the file says otherwise, and every preset is off until it names one" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const empty = parse(arena, "");
    try std.testing.expectEqual(@as(usize, 0), empty.disabled_tools.count());
    // A preset is a third party's endpoint, so a file that names none starts
    // the run with none of them: the count is the default, not the count the
    // file asked for.
    try std.testing.expectEqual(@as(usize, 0), empty.mcp.len);
    try std.testing.expect(empty.tool_problem == null);

    // A table with no `enabled` key leaves a built-in tool on and leaves a
    // preset off. The other key is there to say the two are read apart: a
    // `timeout` under a preset is the one option a table can carry without
    // naming `enabled`, so a reader that treated the table as an `enabled`
    // switch would either drop the timeout or switch the tool off, and only
    // the timeout below tells them apart.
    const bare = parse(arena, "[tools.bash]\n[tools.web_search]\ntimeout = 10\n");
    try std.testing.expect(bare.problem == null and bare.tool_problem == null);
    try std.testing.expectEqual(@as(usize, 0), bare.disabled_tools.count());
    try std.testing.expectEqual(@as(usize, 0), bare.mcp.len);

    // Naming one is what puts it in this run, with the timeout the table set
    // and the defaults for the rest of its options.
    const on = parse(arena, "[tools.web_search]\nenabled = true\ntimeout = 10\n");
    try std.testing.expect(on.problem == null and on.tool_problem == null);
    try std.testing.expectEqual(@as(usize, 1), on.mcp.len);
    try std.testing.expectEqualStrings("web_search", on.mcp[0].name);
    try std.testing.expectEqual(@as(u32, 10), on.mcp[0].timeout_s);
    try std.testing.expectEqualStrings(mcp_mod.default_key_header, on.mcp[0].api_key_header);
    // And a file that names every preset gets every preset, which is the count
    // a default that shipped them all would also have produced, and a
    // regression to a default that ships them all again is not this test.
    const every = comptime blk: {
        var t: []const u8 = "";
        for (@typeInfo(mcp_mod.Preset).@"enum".field_names) |name| t = t ++ "[tools." ++ name ++ "]\nenabled = true\n";
        break :blk t;
    };
    try std.testing.expectEqual(preset_count, parse(arena, every).mcp.len);
}

test "a built-in tool is switched off by enabled = false, and only that spelling of a boolean" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const config = parse(arena,
        \\[tools.ast]
        \\enabled = false
        \\
        \\[tools.git]   # only reads
        \\enabled = false
        \\
        \\[tools.todo]
        \\enabled = false
        \\
        \\[tools.search]
        \\enabled = false
        \\enabled = true    # the last line wins
        \\
        \\[tools.bash]
        \\enabled = true
    );
    try std.testing.expect(config.problem == null and config.tool_problem == null);
    try std.testing.expectEqual(@as(usize, 3), config.disabled_tools.count());
    try std.testing.expect(config.disabled_tools.contains(.ast));
    try std.testing.expect(config.disabled_tools.contains(.git));
    try std.testing.expect(config.disabled_tools.contains(.todo));
    try std.testing.expect(!config.disabled_tools.contains(.search));
    try std.testing.expect(!config.disabled_tools.contains(.bash));
    // A built-in is not a remote server, whatever its table says.
    try std.testing.expectEqual(@as(usize, 0), config.mcp.len);

    const junk = parse(arena, "[tools.ast]\nenabled = maybe\n[tools.git]\nenabled = false\n");
    try std.testing.expectEqualStrings("ast", junk.tool_problem.?.name);
    try std.testing.expectEqualStrings("enabled", junk.tool_problem.?.key);
    try std.testing.expectEqual(@as(@TypeOf(junk.tool_problem.?.kind), .bad_value), junk.tool_problem.?.kind);
    // The scan goes on, so the rest of the file still applies.
    try std.testing.expect(junk.disabled_tools.contains(.git));

    // `yes`, `0` and a quoted boolean are not booleans.
    for ([_][]const u8{ "yes", "0", "\"off\"", "False" }) |value| {
        const text = try arena.print("[tools.ast]\nenabled = {s}\n", .{value});
        const bad = parse(arena, text);
        try std.testing.expectEqualStrings("ast", bad.tool_problem.?.name);
        try std.testing.expectEqual(@as(usize, 0), bad.disabled_tools.count());
    }
}

test "a preset is one more remote server once it is enabled, with its options validated" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const config = parse(arena,
        \\[[mcp]]
        \\name = "fs"
        \\command = "npx"
        \\
        \\[tools.context7]
        \\enabled = true
        \\
        \\[tools.web_search]
        \\enabled = true
        \\url = "https://search.example/mcp"
        \\api_key_env = "EXA_API_KEY"
        \\api_key_header = "x-api-key"
        \\timeout = 45
        \\
        \\[tools.grep_app]
        \\enabled = false
    );
    try std.testing.expect(config.problem == null and config.tool_problem == null);
    // The file's own servers first, then the presets in the order the build lists them.
    try std.testing.expectEqual(@as(usize, 3), config.mcp.len);
    try std.testing.expectEqualStrings("fs", config.mcp[0].name);
    const web = config.mcp[1];
    try std.testing.expectEqualStrings("web_search", web.name);
    try std.testing.expectEqualStrings("https://search.example/mcp", web.url);
    try std.testing.expectEqualStrings("EXA_API_KEY", web.api_key_env);
    try std.testing.expectEqualStrings("x-api-key", web.api_key_header);
    try std.testing.expectEqual(@as(u32, 45), web.timeout_s);
    try std.testing.expectEqualStrings("", web.command);
    // The defaults: the preset's own endpoint, no key, Authorization, 30 s.
    const docs = config.mcp[2];
    try std.testing.expectEqualStrings("context7", docs.name);
    try std.testing.expectEqualStrings("https://mcp.context7.com/mcp", docs.url);
    try std.testing.expectEqualStrings("", docs.api_key_env);
    try std.testing.expectEqualStrings("Authorization", docs.api_key_header);
    try std.testing.expectEqual(@as(u32, 30), docs.timeout_s);

    // Plain http is for this machine only, and a loopback one is allowed.
    const local = parse(arena, "[tools.grep_app]\nenabled = true\nurl = \"http://127.0.0.1:9000/mcp\"\n");
    try std.testing.expect(local.tool_problem == null);
    try std.testing.expectEqualStrings("http://127.0.0.1:9000/mcp", local.mcp[0].url);

    // Each of these is a value the run cannot honor, and names the key. The
    // key is spelled out beside the line rather than read back out of it: a
    // problem whose key is the empty string is a prefix of every line, so
    // `startsWith` would hold for a reader that named nothing at all.
    const bad = [_]struct { line: []const u8, key: []const u8 }{
        .{ .line = "url = \"http://search.example/mcp\"", .key = "url" },
        .{ .line = "url = \"https://u:p@search.example/mcp\"", .key = "url" },
        .{ .line = "url = \"nonsense\"", .key = "url" },
        .{ .line = "timeout = 0", .key = "timeout" },
        .{ .line = "timeout = 601", .key = "timeout" },
        .{ .line = "timeout = 030", .key = "timeout" },
        .{ .line = "timeout = 30s", .key = "timeout" },
        .{ .line = "timeout = -1", .key = "timeout" },
        .{ .line = "api_key_env = \"A=B\"", .key = "api_key_env" },
        .{ .line = "api_key_env = \"MY KEY\"", .key = "api_key_env" },
        .{ .line = "api_key_header = \"X Key\"", .key = "api_key_header" },
        .{ .line = "api_key_header = \"\"", .key = "api_key_header" },
        .{ .line = "enabled = sure", .key = "enabled" },
    };
    for (bad) |entry| {
        const text = try arena.print("[tools.web_search]\nenabled = true\n{s}\n", .{entry.line});
        const parsed = parse(arena, text);
        const problem = parsed.tool_problem.?;
        std.testing.expectEqualStrings("web_search", problem.name) catch |err| {
            std.debug.print("line {s}\n", .{entry.line});
            return err;
        };
        std.testing.expectEqualStrings(entry.key, problem.key) catch |err| {
            std.debug.print("line {s}\n", .{entry.line});
            return err;
        };
    }
    // An empty variable name is no key, not an error.
    const unset = parse(arena, "[tools.web_search]\nenabled = true\napi_key_env = \"\"\n");
    try std.testing.expect(unset.tool_problem == null);
    try std.testing.expectEqualStrings("", unset.mcp[0].api_key_env);
}

test "a tool name this build does not have is a problem the run stops on" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const typo = parse(arena, "[tools.serach]\nenabled = false\n[tools.ast]\nenabled = false\n");
    try std.testing.expectEqualStrings("serach", typo.tool_problem.?.name);
    try std.testing.expectEqual(@as(@TypeOf(typo.tool_problem.?.kind), .unknown_tool), typo.tool_problem.?.kind);
    // Nothing else is skipped on the way: the misspelling is reported, not fatal to the scan.
    try std.testing.expect(typo.disabled_tools.contains(.ast));
    // It is a tool problem and not a note, so the run cannot carry on with it.
    try std.testing.expect(typo.problem == null);

    // A name is exact: case, a prefix and a missing name are all unknown, and
    // each names the spelling the header carried rather than any problem at
    // all: the `enabled = false` below is a valid value, so a `.bad_value`
    // from it would satisfy a bare `!= null`.
    const headers = [_]struct { header: []const u8, name: []const u8 }{
        .{ .header = "[tools.Bash]", .name = "Bash" },
        .{ .header = "[tools.bas]", .name = "bas" },
        .{ .header = "[tools]", .name = "" },
        .{ .header = "[tools.]", .name = "" },
        .{ .header = "[tools.bash.x]", .name = "bash.x" },
        .{ .header = "[tools.mcp__fs__x]", .name = "mcp__fs__x" },
    };
    for (headers) |entry| {
        const parsed = parse(arena, try arena.print("{s}\nenabled = false\n", .{entry.header}));
        const problem = parsed.tool_problem.?;
        std.testing.expectEqual(@as(@TypeOf(problem.kind), .unknown_tool), problem.kind) catch |err| {
            std.debug.print("header {s}\n", .{entry.header});
            return err;
        };
        std.testing.expectEqualStrings(entry.name, problem.name) catch |err| {
            std.debug.print("header {s}\n", .{entry.header});
            return err;
        };
        try std.testing.expectEqual(@as(usize, 0), parsed.disabled_tools.count());
    }
    // The first one is the one named.
    const two = parse(arena, "[tools.one]\n[tools.two]\n");
    try std.testing.expectEqualStrings("one", two.tool_problem.?.name);
    // An array of tables is not a tool table.
    const array = parse(arena, "[[tools.bash]]\nenabled = false\n");
    try std.testing.expect(array.problem != null);
    try std.testing.expectEqual(@as(usize, 0), array.disabled_tools.count());
}

test "a key a tool table does not have is noted and the default kept" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // A built-in takes only `enabled`.
    const builtin = parse(arena, "[tools.bash]\nurl = \"https://x.example\"\n");
    try std.testing.expectEqualStrings("url", builtin.problem.?.key);
    try std.testing.expectEqual(Problem.Kind.unknown_key, builtin.problem.?.kind);
    try std.testing.expect(builtin.tool_problem == null);

    const preset = parse(arena, "[tools.context7]\nenabled = true\nretries = 3\n");
    try std.testing.expectEqualStrings("retries", preset.problem.?.key);
    try std.testing.expectEqual(Problem.Kind.unknown_key, preset.problem.?.kind);
    try std.testing.expectEqual(@as(usize, 1), preset.mcp.len);
    try std.testing.expectEqual(@as(u32, 30), preset.mcp[0].timeout_s);
}

test "an [[mcp]] table is a command or a url, and a url server takes the remote options" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const config = parse(arena,
        \\[[mcp]]
        \\name = "docs"
        \\url = "https://docs.example/mcp"
        \\api_key_env = "DOCS_KEY"
        \\api_key_header = "X-Docs-Key"
        \\timeout = 12
        \\
        \\[[mcp]]
        \\name = "local"
        \\url = "http://localhost:8931/mcp"
    );
    try std.testing.expect(config.problem == null);
    try std.testing.expectEqual(@as(usize, 2), config.mcp.len);
    try std.testing.expectEqualStrings("https://docs.example/mcp", config.mcp[0].url);
    try std.testing.expectEqualStrings("", config.mcp[0].command);
    try std.testing.expectEqualStrings("DOCS_KEY", config.mcp[0].api_key_env);
    try std.testing.expectEqualStrings("X-Docs-Key", config.mcp[0].api_key_header);
    try std.testing.expectEqual(@as(u32, 12), config.mcp[0].timeout_s);
    try std.testing.expectEqual(@as(u32, 30), config.mcp[1].timeout_s);

    // Both forms, neither form, a url that leaks, and the options of one form on
    // the other are each a server nothing can honestly start.
    const broken = [_][]const u8{
        "name = \"a\"\ncommand = \"c\"\nurl = \"https://x.example/mcp\"\n",
        "name = \"a\"\n",
        "name = \"a\"\nurl = \"http://x.example/mcp\"\n",
        "name = \"a\"\nurl = \"https://u:p@x.example/mcp\"\n",
        "name = \"a\"\nurl = \"\"\n",
        "name = \"a\"\ncommand = \"c\"\napi_key_env = \"K\"\n",
        "name = \"a\"\ncommand = \"c\"\ntimeout = 5\n",
        "name = \"a\"\nurl = \"https://x.example/mcp\"\nargs = [\"x\"]\n",
        "name = \"a\"\nurl = \"https://x.example/mcp\"\nenv = { K = \"v\" }\n",
        "name = \"a\"\nurl = \"https://x.example/mcp\"\ntimeout = 0\n",
        "name = \"a\"\nurl = \"https://x.example/mcp\"\napi_key_env = \"not a name\"\n",
        "name = \"a\"\nurl = \"https://x.example/mcp\"\napi_key_header = \"bad header\"\n",
        "name = \"a\"\ncommand = \"c\"\nenv = { A=B = \"v\" }\n",
        "name = \"a\"\ncommand = \"c\"\nenv = { A\x00B = \"v\" }\n",
        "name = \"a\"\ncommand = \"c\"\nenv = { K = \"a\x00b\" }\n",
    };
    for (broken) |body| {
        const parsed = parse(arena, try arena.print("[[mcp]]\n{s}", .{body}));
        try std.testing.expectEqual(@as(usize, 0), parsed.mcp.len);
        try std.testing.expect(parsed.problem != null);
    }

    // A key the table does not have is an unknown key whatever its value is. The
    // value was read first, so a misspelled remote key with an unquotable value
    // was a dropped server and the misspelling was never said.
    const misspelled = parse(arena, "[[mcp]]\nname = \"a\"\nurl = \"https://x.example/mcp\"\napi_key_enf = \"open\n");
    try std.testing.expectEqual(Problem.Kind.unknown_key, misspelled.problem.?.kind);
    try std.testing.expectEqualStrings("api_key_enf", misspelled.problem.?.key);
    try std.testing.expectEqual(@as(usize, 1), misspelled.mcp.len);

    // A preset and a table of the same name would collide on one tool name.
    const twice = parse(arena, "[[mcp]]\nname = \"context7\"\ncommand = \"c\"\n[tools.context7]\nenabled = true\n");
    try std.testing.expectEqual(@as(usize, 1), twice.mcp.len);
    try std.testing.expectEqual(Problem.Kind.duplicate_server, twice.problem.?.kind);
    try std.testing.expectEqualStrings("c", twice.mcp[0].command);
}

/// The answers `microagent setup` writes back into the file, one line of the
/// input per side of the pair: the first is the answer the wizard was given and
/// the rest is the document it lands in. The corpus is the wizard's own
/// questions -- a value that has to be escaped, one that lands in a table that
/// is already there, one that lands in a table that is not, a multi-line value
/// above the key being written, and a file with a byte order mark -- because
/// `setValue` is the writer whose output the reader has to agree with.
const set_value_corpus = [_][]const u8{
    "m\n",
    "gpt-5.2\nmodel = \"old\"\nbase_url = \"https://example.test/v1\"\n",
    "sk-live-1\n# keep this comment\napi_key = \"sk-old\"\n",
    "a \"quoted\" \\ back\nmodel = \"old\"\n",
    "new-model\nmodel = \"old\"\n",
    "line\\nbreak\\ttab\napi_key = \"old\"\n",
    "\xff\x00\x1b\nmodel = \"old\"\n",
    "\n[[mcp]]\nname = \"a\"\ncommand = \"b\"\n",
    "terse\nsystem_prompt_extra = '''\nbe brief\n'''\n[tools.read] # keep\nenabled = false\n",
    "https://api.example.test/v1\n[ sandbox ]\nenabled = true\n",
    "x\n[tools.read]\nenabled = false\n",
    "sk-\r\nmodel = \"old\"\n",
    "x\nmodel = \"old\"",
    "\xef\xbb\xbf# keep\nmodel = \"old\"\n",
    "y\n[tools.read]\n",
};

/// The most bytes of an answer the harness writes. The wizard bounds an answer
/// by the line it was typed on; a cap here keeps the addendum under the bound
/// the reader checks, so the assertion below is about the write and not about
/// reaching `max_system_prompt_extra_bytes`.
const set_value_answer_bytes: usize = 512;

test "a setting the wizard writes is the value the reader finds" {
    try std.testing.fuzz({}, fuzzSetValue, .{ .corpus = &set_value_corpus });
}

test "a wizard answer cut at the cap keeps whole characters" {
    // 511 ASCII bytes then a three-byte character straddling byte 512: the
    // raw slice held the lead byte alone, and the value written carried
    // half a character the reader then quoted as U+FFFD.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var line: std.ArrayList(u8) = .empty;
    for (0..511) |_| try line.append(arena, 'a');
    try line.appendSlice(arena, "\u{20ac}rest\nmodel = \"old\"\n");
    const at = std.mem.indexOfScalar(u8, line.items, '\n') orelse return error.TestUnexpectedResult;
    const answer = chat.clamp(line.items[0..at], set_value_answer_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(answer));
    try std.testing.expectEqual(@as(usize, 511), answer.len);
}

/// The text settings the wizard asks for, with the table each one is in.
const set_value_strings = [_]struct { table: []const u8, key: []const u8 }{
    .{ .table = "", .key = "model" },
    .{ .table = "", .key = "base_url" },
    .{ .table = "", .key = "api_key" },
    .{ .table = "", .key = "system_prompt_extra" },
};

/// The switches the wizard asks yes or no, and the table each one is in.
const set_value_switches = [_]struct { table: []const u8, key: []const u8 }{
    .{ .table = "sandbox", .key = "enabled" },
    .{ .table = "tools.read", .key = "enabled" },
};

fn configString(config: Config, key: []const u8) []const u8 {
    if (std.mem.eql(u8, key, "model")) return config.model;
    if (std.mem.eql(u8, key, "base_url")) return config.base_url;
    if (std.mem.eql(u8, key, "api_key")) return config.api_key;
    return config.system_prompt_extra;
}

fn fuzzSetValue(_: void, smith: *std.testing.Smith) !void {
    var raw: [8 * 1024]u8 = undefined;
    const input: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // The first line is the answer and everything after it is the file, so one
    // input carries both sides of the write and a mutation reaches the value
    // and the document it is written into.
    const at = std.mem.indexOfScalar(u8, input, '\n') orelse input.len;
    // Cut on a codepoint boundary like every other budget in this program:
    // a 512-byte cap landing inside `€` (bytes 512-514 of the line) left a
    // lead byte with no continuation behind it, and the value the wizard
    // wrote held half a character the reader then quoted as U+FFFD.
    const answer = chat.clamp(input[0..at], set_value_answer_bytes);
    const document = if (at < input.len) input[at + 1 ..] else "";
    const before = parse(arena, document);

    // The wizard quotes a text answer with the escaper the request body uses,
    // so a byte a config line cannot carry is escaped rather than ending it.
    var quoted: std.Io.Writer.Allocating = .init(arena);
    try chat.writeJsonString(&quoted.writer, answer);
    const spelling = quoted.written();
    // What that spelling means, decided by the reader's own unescaper: a writer
    // and a reader that disagree about one escape is the bug this pins.
    const wanted = unescape(arena, spelling[1 .. spelling.len - 1]);
    try std.testing.expect(wanted != null);

    // The wizard asks its questions one after another over the same text, so
    // each setting is written into what the one before it produced, and each
    // write is read back through the reader the run starts with.
    var text = document;
    for (set_value_strings) |setting| {
        const written = try setValue(arena, text, setting.table, setting.key, spelling);
        const read = parse(arena, written);
        const expected = if (std.mem.eql(u8, setting.key, "system_prompt_extra"))
            wanted.?
        else
            std.mem.trim(u8, wanted.?, " \t\r\n");
        try std.testing.expectEqualStrings(expected, configString(read, setting.key));
        // `setup` refuses a file it cannot read back, so a write must not be
        // what put a problem there: a clean document stays one.
        if (before.problem == null) try std.testing.expect(read.problem == null);
        // Asking the same question twice must not add a second line: the wizard
        // writes every answer it was given, and a repeat is one setting.
        try std.testing.expectEqualStrings(written, try setValue(arena, written, setting.table, setting.key, spelling));
        // Clearing a setting the document never carried leaves it alone, and
        // takes a line away when it did: a removal never inserts one.
        try std.testing.expect((try setValue(arena, text, setting.table, setting.key, null)).len <= text.len);
        text = written;
    }

    // A switch is written as the bare word the reader takes, into a table that
    // may already be there and may have to be opened, and it reads back as the
    // bit the run acts on.
    for (set_value_switches) |setting| {
        for ([_]bool{ true, false }) |on| {
            const word: []const u8 = if (on) "true" else "false";
            const written = try setValue(arena, document, setting.table, setting.key, word);
            const read = parse(arena, written);
            if (std.mem.eql(u8, setting.table, "sandbox")) {
                try std.testing.expectEqual(on, read.sandbox.enabled);
            } else {
                try std.testing.expectEqual(on, !read.disabled_tools.contains(.read));
            }
            if (before.problem == null and before.tool_problem == null) try std.testing.expect(read.problem == null);
            try std.testing.expectEqualStrings(written, try setValue(arena, written, setting.table, setting.key, word));
        }
    }
}
