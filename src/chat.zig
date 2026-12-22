//! The value types one turn of a conversation is made of, the JSON writer every
//! request body and usage line goes through, and the escaping a value quoted
//! into a diagnostic goes through (`safeText` here, `terminalSafe` for a
//! provider error body, and `terminalSafeAnswer` for streamed model text).
//!
//! A leaf module, under `net` and the rest: it imports nothing from the agent
//! loop, the tools or `update`, so all three can speak the same turn without
//! importing each other. The escaping and the text helpers sit here rather than
//! beside their callers for the same reason: a tool name, a config key, a
//! release tag, a session directory and a path pasted back are all bytes this
//! program did not choose, and they are normalized once.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

/// Places large cold read-only blobs (help text, config templates, subcommand
/// usage, CLI schema descriptions) into `.rodata.cold` on ELF targets so they
/// do not inflate the merged `.rodata.str1.1` string pool faulted in on normal
/// runs.
pub fn coldBytes(comptime text: []const u8) []const u8 {
    if (builtin.object_format == .elf) {
        const S = struct {
            const data: [text.len]u8 linksection(".rodata.cold") = text[0..text.len].*;
        };
        return &S.data;
    }
    return text;
}

/// A string of `count` copies of `value`, built once at compile time. Tests
/// across the tree need the same long input, and one copy of the helper is
/// what keeps them from each carrying their own. It lives on this leaf because
/// every other module already imports it, so none of them imports a module
/// above itself to reach a test fixture.
pub fn repeat(comptime count: usize, comptime value: []const u8) *const [count * value.len]u8 {
    const S = struct {
        const out: [count * value.len]u8 = blk: {
            var buf: [count * value.len]u8 = undefined;
            // A zero count or an empty pattern is the empty string: the
            // buffer is empty either way, so there is nothing to fill.
            if (buf.len == 0) {
                // No copies or an empty pattern: nothing to fill. Without
                // this the multi-byte arm copied a whole pattern into a
                // shorter buffer, and the doubling loop never advanced off
                // a zero-length pattern.
            } else if (value.len == 1) {
                @memset(&buf, value[0]);
            } else {
                // Doubling copies the pattern in log(count) steps, which stays inside
                // the comptime backwards-branch limit a one-step loop does not.
                @memcpy(buf[0..value.len], value);
                var filled: usize = value.len;
                while (filled * 2 <= buf.len) : (filled *= 2) @memmove(buf[filled..][0..filled], buf[0..filled]);
                if (filled < buf.len) @memmove(buf[filled..], buf[0 .. buf.len - filled]);
            }
            break :blk buf;
        };
    };
    return &S.out;
}

test "repeat of nothing, or of an empty pattern, is empty" {
    try std.testing.expectEqual(@as(usize, 0), repeat(0, "ab").len);
    try std.testing.expectEqual(@as(usize, 0), repeat(3, "").len);
    try std.testing.expectEqualStrings("ababab", repeat(3, "ab"));
    try std.testing.expectEqualStrings("xxxx", repeat(4, "x"));
    try std.testing.expectEqualStrings("abcab", repeat(2, "abc")[0..5]);
}

/// Sorts `items` by a string field `key` names, ascending. `std.mem.sort`
/// takes a comparator rather than a key, so each caller spelled the same
/// four-line anonymous struct; this is that struct once.
pub fn sortByKey(comptime T: type, comptime key: []const u8, items: []T) void {
    std.mem.sort(T, items, {}, struct {
        fn lessThan(_: void, a: T, b: T) bool {
            return std.mem.lessThan(u8, @field(a, key), @field(b, key));
        }
    }.lessThan);
}

/// An allocator that serializes every operation under a mutex, for an inner
/// allocator shared by worker tasks: an arena grown from two workers at once
/// races its current-node pointer, and the second growth can hand bytes the
/// first worker is writing to the other. It lives on this leaf because both
/// callers already import it, so neither imports a module above itself to
/// reach it. The caller keeps the adapter alive until every task that used
/// it has joined; kept bytes are then re-pointed at the inner allocator.
pub const LockedArena = struct {
    io: Io,
    inner: std.mem.Allocator,
    mutex: Io.Mutex = .init,

    pub fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.inner.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret_addr: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.inner.rawResize(memory, alignment, len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret_addr: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.inner.rawRemap(memory, alignment, len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.inner.rawFree(memory, alignment, ret_addr);
    }
};

/// `args` grows in place as the provider streams the arguments in fragments.
/// It is a buffer, not a string that is re-spelled per fragment: a large
/// `write` arrives as thousands of deltas, and copying what has accumulated so
/// far on every one of them is quadratic in the size of the call.
pub const ToolCall = struct {
    id: []u8,
    name: []u8,
    /// False for a slot allocated to reach a later stream index.
    received: bool = true,
    /// Grown by appending each streamed fragment. A provider splits one
    /// call's `arguments` across many frames, so this is the buffer that a
    /// per-frame re-copy made quadratic in the argument length.
    args: std.ArrayList(u8) = .empty,
};

/// The tools a response can name, as a type rather than as the bytes that
/// spell one.
///
/// The name arrives from outside the process: it is whatever the provider put
/// in the stream. Past the boundary that resolves it, though, nothing has any
/// business comparing names as text. A call is dispatched to a handler, named
/// on the tool gutter, quoted back into a credentials refusal, and classified
/// as an edit or a test run, and each of those used to spell its own `mem.eql`
/// against a literal. That made the tool set a stringly-typed reference with
/// no owner: adding a tool meant editing the schema, the dispatch chain, and
/// four more string comparisons, and forgetting any one of them failed at run
/// time rather than at compile time.
///
/// Resolved once at the edge, the rest of the program switches on an enum, so a
/// new tool is a new variant and every `switch` over it that lacks an arm stops
/// the build instead of silently answering `unknown tool` to a model the schema
/// had just advertised the tool to.
pub const Tool = enum {
    bash,
    read,
    write,
    edit,
    multi_edit,
    search,
    ast,
    git,
    todo,
    outline,
    glob,
    tree,
    read_many,
    diff,
    apply_patch,
    json_edit,
    memory,
    file_ops,
    stat,
    find_symbol,
    think,

    /// The name as the wire spells it, which is the one the schema advertises
    /// and the one the provider's stream carries.
    pub fn name(tool: Tool) []const u8 {
        return @tagName(tool);
    }

    /// The tool a name is, or null for a name this program does not have. A
    /// name the model invented is the ordinary case here rather than an error
    /// the run stops on: the model may call anything, and the refusal is what
    /// it gets back as a tool result.
    pub fn fromName(text: []const u8) ?Tool {
        return std.meta.stringToEnum(Tool, text);
    }

    /// Whether calling the tool changes a file. `ast` answers false either
    /// way, because a search leaves the tree as it found it and a rewrite does
    /// not; a caller that knows a rewrite happened says so itself, the way
    /// `credentialRefusal` does with its `writes` parameter.
    pub fn writes(tool: Tool) bool {
        return tool == .write or tool == .edit or tool == .multi_edit or tool == .apply_patch or tool == .json_edit or tool == .file_ops;
    }
};

/// Every tool, in the order the schema advertises them. One list, so the tools
/// a run offers and the ones a caller iterates cannot be two lists.
pub inline fn tools() []const Tool {
    return &.{ .bash, .read, .write, .edit, .multi_edit, .search, .ast, .git, .todo, .outline, .glob, .tree, .read_many, .diff, .apply_patch, .json_edit, .memory, .file_ops, .stat, .find_symbol, .think };
}

/// Token counters as gauntlet wants to read them: cumulative for the run, so
/// the max it takes from successive usage lines is the final total.
pub const Usage = struct {
    prompt: u64 = 0,
    completion: u64 = 0,
    reasoning: u64 = 0,
    total: u64 = 0,
    /// Of `prompt`, the part the provider served from its prompt cache. Every
    /// turn re-sends the whole conversation, so this is the counter that says
    /// whether the prefix is still being reused: a prompt-sized `prompt_tokens`
    /// with `cached_tokens` near it is a hit, and near-zero is a full re-read.
    cached: u64 = 0,

    /// Adds one response's counters. Saturating, because a provider number
    /// beyond u64 saturates on the way in (`num`) and a second one in the same
    /// run would otherwise overflow the run total and trap a checked build.
    pub fn add(self: *Usage, result: *const ChatResult) void {
        self.prompt +|= result.prompt_tokens;
        self.cached +|= result.cached_tokens;
        self.completion +|= result.completion_tokens;
        self.reasoning +|= result.reasoning_tokens;
        self.total +|= result.total_tokens;
    }

    /// Bytes priced as one token by `billedTokens` when a provider sends no
    /// usage. Three rather than the textbook four: tokenizers do no better
    /// than four bytes on the English that fills a prompt, so pricing at
    /// three overstates the bill and a spend ceiling stops on the safe side.
    pub const bytes_per_est_token: u64 = 3;

    /// What a response cost a spend ceiling, when the provider's own total
    /// says nothing about it.
    ///
    /// `total_tokens` is the provider's word, and a provider that sends no
    /// usage block at all leaves it at zero with every counter at zero: the
    /// turn really billed, the conversation really grew, and a ceiling fed
    /// that zero never fires, so the run spends without bound under a cap the
    /// operator set. Where the provider did report, its total stands: an
    /// estimate below would only double-count what it already summed. Where
    /// it did not, the bytes are priced instead, at three bytes to a token —
    /// the conservative end of the usual four, so a ceiling trips early
    /// rather than late on a run priced by estimate. The prompt side is the
    /// request the run can measure before the provider answers: the prefix
    /// is the run's `msgs` length at send time, and the response side is
    /// every byte the stream charged (`streamed`: text, reasoning, call
    /// names and arguments), because those bytes are what a later turn
    /// re-sends as prompt. A missing prompt estimate (`msgs_len` zero)
    /// prices the response alone.
    pub fn billedTokens(result: *const ChatResult, msgs_len: usize) u64 {
        if (result.total_tokens != 0) return result.total_tokens;
        const est: u64 = @intCast(msgs_len +| result.streamed);
        return ceilDiv(est, bytes_per_est_token);
    }
};

/// `value` divided by `divisor`, rounded up: the token estimate both
/// `billedTokens` and the context-window sizing price bytes with, so a
/// partial token still reserves its room. Saturating, like the adds beside
/// it. `divisor` is never zero at either call site, but a zero divisor
/// answers the ceiling rather than trapping a checked build.
pub fn ceilDiv(value: u64, divisor: u64) u64 {
    if (divisor == 0) return std.math.maxInt(u64);
    return value / divisor +| @intFromBool(value % divisor != 0);
}

/// The five counters, in the order every JSON usage writer here emits them: a
/// reader takes them by name, so one place spells the key list.
pub const usage_fields = "\"prompt_tokens\":{d},\"cached_tokens\":{d},\"completion_tokens\":{d},\"reasoning_tokens\":{d},\"total_tokens\":{d}";

// The name a tool is spelled by has to survive the round trip, because it is
// the same string on both sides of the wire: the schema advertises it, the
// provider streams it back, and the dispatcher resolves it. A `name` and a
// `fromName` that disagreed on a variant would be a tool the run advertises and
// then refuses by name, and the tag names are the one place the two could
// drift.
test "a tool's wire name and its variant are the same name both ways" {
    for (tools()) |tool| {
        try std.testing.expectEqual(tool, Tool.fromName(tool.name()).?);
    }
    // The whole set, so a variant that is not reachable by the name the schema
    // advertises cannot pass by having a name nothing resolves to.
    try std.testing.expectEqual(@typeInfo(Tool).@"enum".field_names.len, tools().len);
    // And the names a model can send that are not tools, which are the ordinary
    // case at this boundary rather than an error.
    for ([_][]const u8{ "", "bash ", "Bash", "delete_everything", "bash\n", "read/write" }) |name| {
        try std.testing.expectEqual(@as(?Tool, null), Tool.fromName(name));
    }
}

test "only the tools that change a file say they write" {
    // The loop and the credential refusal both ask this of the same enum, so a
    // new variant is classified here once rather than in each of them. The
    // expected answers are spelled out in the order `tools()` advertises them
    // rather than recomputed from the rule under test, so a variant added to
    // the enum and to the schema but left out of `writes` fails here.
    const by_schema_order = [_]bool{ false, false, true, true, true, false, false, false, false, false, false, false, false, false, true, true, false, true, false, false, false };
    try std.testing.expectEqual(by_schema_order.len, tools().len);
    for (tools(), by_schema_order) |tool, writes| {
        try std.testing.expectEqual(writes, tool.writes());
    }
}

/// One dispatched call, as the session record spells it.
pub const ToolOutcome = enum { ok, failed, not_run };
pub const ToolRecord = struct {
    name: []const u8,
    outcome: ToolOutcome,
    elapsed_ms: u64,
};

/// How much of one tool's output reaches the model. The whole conversation is
/// re-sent every turn, so what a tool prints is paid for again on each of them;
/// a build log or a broad ripgrep is kilobytes. `clamp` cuts the result at a
/// codepoint boundary and the note below names how much was dropped, so a
/// model reading a truncated log knows the tail is missing rather than reading
/// the cut as the end of the output.
pub const max_tool_output = 24 * 1024;

/// One tool result as the model reads it: capped, cut on a code point
/// boundary, and marked when bytes were dropped. Without the marker a
/// truncated file or a truncated test log is indistinguishable from a complete
/// one, and the agent reasons about output it never saw.
///
/// The first number in the marker is the cap, not the length that survived the
/// cut: `clamp` backs up to the last whole character, so a result whose
/// `max_tool_output`-th byte lands inside one keeps up to three bytes fewer, and
/// naming the shorter length told the model the cut was at a place it was not.
pub fn toolResult(arena: std.mem.Allocator, output: []const u8) ![]const u8 {
    const kept = clamp(output, max_tool_output);
    if (kept.len == output.len) return kept;
    return truncationNote(arena, kept, max_tool_output, output.len);
}

/// Head+tail truncation for long subprocess output: keeps ~1/4 head and ~3/4
/// tail separated by an omission marker, UTF-8 codepoint-safe on both cuts,
/// with total length always <= `max_tool_output`.
pub fn toolResultHeadTail(arena: std.mem.Allocator, output: []const u8) ![]const u8 {
    if (output.len <= max_tool_output) return output;
    const head = clamp(output, max_tool_output / 4);
    const max_omitted = output.len - head.len;
    const marker_room = std.fmt.count("\n... [{d} bytes omitted] ...\n", .{max_omitted});
    const tail_budget = max_tool_output -| head.len -| marker_room;
    var tail_start = output.len -| tail_budget;
    while (tail_start < output.len and (output[tail_start] & 0xc0) == 0x80) tail_start += 1;
    const omitted = tail_start -| head.len;
    const fmt = "{s}\n... [{d} bytes omitted] ...\n{s}";
    const args = .{ head, omitted, output[tail_start..] };
    return std.mem.print(try arena.alloc(u8, std.fmt.count(fmt, args)), fmt, args);
}

/// The prefix the tool module's capture gives a result that is nothing but a
/// status, one it writes when a child captured no output of its own. The
/// status follows in the spelling its exit-status writer gives it, which is
/// what `resultFailed` reads to tell a child that succeeded from one that did
/// not. Exported because the writer is in the tool module and the reader is
/// here: one spelling, so the two cannot drift.
pub const no_output_note = "(no output, ";

/// Whether a tool result is a failure rather than the tool's answer.
///
/// Every failure this module produces is spelled one of four ways, so one
/// reader can tell a refused call and a failed subprocess from a tool that ran
/// and said nothing: an `error: ` prefix (the model-facing failure every tool,
/// the MCP path and the skill loader return), a `refused: ` prefix (the
/// sandbox, the credential filter and the command filter), an exit status that
/// is not a clean exit (which the tool module's capture writes beside a failing child's
/// output as `(exit: N)`, and on its own as `(no output, <status>)` when the
/// child printed nothing), and an MCP server's own `isError` marker. A clean
/// child returns its captured bytes whole, so a result opening with `(exit: `
/// is one whose child did not exit cleanly, and the `(no output, ...)` form is
/// a failure only when the status inside it is not `exited 0`.
///
/// A tool whose own answer happens to begin with one of these prefixes is
/// called a failure here, which errs toward reporting a call that may have
/// worked. Nothing downstream acts on the answer: it names the outcome on
/// stderr and leaves the call itself untouched, so the cost of the mistake is
/// one misleading word beside a call the model can still read.
///
/// `pub` because the agent loop reports the outcome of every dispatched call from it,
/// and because the MCP module builds the same result shape this classifies.
pub fn resultFailed(output: []const u8) bool {
    if (std.mem.startsWith(u8, output, "error: ")) return true;
    if (std.mem.startsWith(u8, output, "refused: ")) return true;
    // The exit note the tool module's capture writes beside the output a failing child
    // produced is written only when the child did not exit cleanly, so its
    // presence is the failure.
    if (std.mem.startsWith(u8, output, "(exit: ")) return true;
    // The whole-of-the-result form is written for a child that captured
    // nothing, whether it succeeded or not, so the status inside it decides:
    // `(no output, exited 0)` is a tool that ran and said nothing, and one
    // that exited nonzero or was signalled is the failure the other spelling
    // names.
    if (std.mem.startsWith(u8, output, no_output_note)) {
        const status = output[no_output_note.len..];
        if (std.mem.endsWith(u8, status, ")")) {
            const word = status[0 .. status.len - 1];
            if (std.mem.eql(u8, word, "exited 0")) return false;
            return word.len > 0;
        }
    }
    // A server that answered and marked its own result an error is a failure
    // whose text says so, in the spelling the MCP module writes it.
    return std.mem.startsWith(u8, output, "(the MCP server marked this result an error)");
}

/// The room the note below is held back from the cap before the cut rather
/// than measured after it, so the note survives the caller's own `clamp` with
/// the cap and the true size it names. It is a cap on the text `kept` is cut
/// to, not a bound on the note, which is at most a few dozen bytes of digits
/// at any size a run can reach.
pub const truncation_note_room: usize = 128;

/// The note a tool result past the cap carries: the cap and the size the whole
/// text would have had, after what the cut kept.
///
/// `pub` because an MCP result is a tool result the model reads the same way,
/// and the MCP module builds one under the cap above rather than after it, so it needs
/// the note spelled here and not a second time beside the other one. A parser
/// that reads the two figures out of a result — the MCP module's own tests do — reads
/// whichever spelling this one is, so the two paths cannot drift apart.
pub fn truncationNote(arena: std.mem.Allocator, kept: []const u8, cap: usize, total: usize) ![]const u8 {
    const fmt = "{s}\n... [tool output truncated at {d} of {d} bytes]";
    const args = .{ kept, cap, total };
    return std.mem.print(try arena.alloc(u8, std.fmt.count(fmt, args)), fmt, args);
}

pub const ChatResult = struct {
    content: std.ArrayList(u8) = .empty,
    /// Replayed on assistant messages for interleaved thinking/tool calls.
    reasoning_content: std.ArrayList(u8) = .empty,
    has_reasoning_content: bool = false,
    calls: std.ArrayList(ToolCall) = .empty,
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    /// Whether a frame carried `prompt_tokens` or `completion_tokens`, so a
    /// count the provider never sent is not read as zero.
    prompt_reported: bool = false,
    completion_reported: bool = false,
    reasoning_tokens: u64 = 0,
    total_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    /// Whether the provider ever sent a `total_tokens` of its own. Until it
    /// does, the total is the sum of the parts, and a stream that spreads its
    /// usage over several frames re-sums it as each part lands rather than
    /// keeping the first frame's partial sum.
    total_from_provider: bool = false,
    /// Why the provider stopped generating, as the last frame spells it, or the
    /// empty slice when the stream carried none. `length` is the one that
    /// matters: it means the response was cut at `max_tokens`, so the turn is a
    /// prefix of what the model meant to say. Standard values (`stop`,
    /// `tool_calls`, `length`, `content_filter`, etc.) are interned into a
    /// static pool to avoid a heap allocation and free on every turn.
    finish_reason: []const u8 = &.{},
    /// The model the provider says answered, as the last frame that carried it
    /// spells it, or the empty slice when the stream carried none. Not the
    /// model the request named: a gateway routes a name like
    /// `deepseek/deepseek-v4-flash` to whichever snapshot it holds this week,
    /// so the name in the request is what was asked for and this is what ran.
    /// Two runs of one command are only comparable if the record says which of
    /// the two answered, and it is the session log that outlives both.
    served_model: []u8 = &.{},
    /// The provider's own fingerprint for the weights behind this response, or
    /// the empty slice when it sent none. The field that moves when the weights
    /// move behind a served name that does not.
    fingerprint: []u8 = &.{},
    /// What the provider said went wrong in the middle of the stream, in one
    /// line the caller can print, or the empty slice when no frame reported a
    /// failure. A provider that fails after the first tokens has no way to say
    /// so in a status line, so it puts an `error` object in a frame and stops:
    /// the frames around it carry choices, and a turn read on their own is a
    /// turn the provider finished. What it said before it gave up is on stdout
    /// by then, so a stream that reported a failure and one that ran to its end
    /// have to be told apart, and this is the field that tells them apart.
    stream_error: []u8 = &.{},
    /// Bytes charged to this response: visible text, reasoning and every call's
    /// arguments, including rejected calls. `max_response_bytes` bounds a response, not
    /// each stream in it, and the streams are not one: a provider that streams
    /// the full allowance of arguments for each of `max_tool_calls` calls holds
    /// a gigabyte of a single turn in memory, which is why the ceiling is one
    /// budget for the whole response rather than one per stream.
    streamed: usize = 0,
    /// Whether a fragment arrived that `clamp` would not take, because the
    /// response ceiling had no room left for a whole character of it.
    ///
    /// The counter alone cannot say so. `clamp` cuts on a codepoint boundary,
    /// so a response that arrives with one, two or three bytes of room under
    /// the ceiling and a character of two, three or four bytes to add keeps
    /// none of it and leaves `streamed` short of the ceiling by exactly that
    /// residue. A turn that lost its tail that way is as incomplete as one cut
    /// mid-character, and the run's notice is what says the turn is not the
    /// whole of what the model meant to send.
    dropped: bool = false,
    /// Tool-call fragments at an index past the parallel-call ceiling. Their
    /// arguments consume the byte allowance even though the calls are dropped.
    over_cap_fragments: usize = 0,
    /// Calls removed for missing ids/names or malformed arguments. The loop
    /// must recover the missing work even when no runnable call remains.
    unusable_calls: usize = 0,
    http_status: u16 = 0,
    attempts: u32 = 0,
    /// When the attempt that answered was sent, on the run's model clock, so a
    /// response's model time leaves out retry waits and refused attempts.
    attempt_started_ns: i96 = 0,
    tool_records: std.ArrayList(ToolRecord) = .empty,

    /// Whether the provider sent any token count for this response.
    pub fn usageReported(self: *const ChatResult) bool {
        return self.prompt_reported or self.completion_reported or self.total_from_provider or
            self.reasoning_tokens != 0 or self.cached_tokens != 0;
    }

    /// The token counters, status, attempts and start time alone, owning
    /// nothing: what a response that then failed still reports.
    pub fn usageOnly(self: *const ChatResult) ChatResult {
        return .{
            .prompt_tokens = self.prompt_tokens,
            .completion_tokens = self.completion_tokens,
            .prompt_reported = self.prompt_reported,
            .completion_reported = self.completion_reported,
            .reasoning_tokens = self.reasoning_tokens,
            .total_tokens = self.total_tokens,
            .cached_tokens = self.cached_tokens,
            .total_from_provider = self.total_from_provider,
            .http_status = self.http_status,
            .attempts = self.attempts,
            .attempt_started_ns = self.attempt_started_ns,
        };
    }

    /// The response outlives the turn's arena, so what a turn keeps is
    /// allocated here and released with the turn rather than at process exit.
    /// The name and the id of a call are as much of the response as its
    /// arguments are, so they go with them. Every field it releases is one
    /// `ownString` copied for this run, on `release`'s rule.
    pub fn deinit(self: *ChatResult, gpa: std.mem.Allocator) void {
        deinitCalls(gpa, &self.calls);
        self.content.deinit(gpa);
        self.reasoning_content.deinit(gpa);
        releaseConst(gpa, &self.finish_reason);
        for (&[_]*[]u8{
            &self.served_model,
            &self.fingerprint,
            &self.stream_error,
        }) |field| release(gpa, field);
    }
};

/// Contiguous static pool of standard `finish_reason` values so `isInternedFinishReason`
/// is a single O(1) pointer range check (heap-duped copies of the same text lie outside
/// this pool and are still freed normally, preventing leaks).
const finish_reason_literals = [_][]const u8{
    "stop",
    "tool_calls",
    "length",
    "content_filter",
    "function_call",
    "end_turn",
    "max_tokens",
    "stop_sequence",
};

const finish_reason_pool = blk: {
    var total: usize = 0;
    for (finish_reason_literals) |s| total += s.len;
    var buf: [total]u8 = undefined;
    var off: usize = 0;
    for (finish_reason_literals) |s| {
        @memcpy(buf[off..][0..s.len], s);
        off += s.len;
    }
    break :blk buf;
};

const finish_reason_offsets = blk: {
    var offs: [finish_reason_literals.len]usize = undefined;
    var off: usize = 0;
    for (finish_reason_literals, 0..) |s, i| {
        offs[i] = off;
        off += s.len;
    }
    break :blk offs;
};

fn internFinishReason(text: []const u8) ?[]const u8 {
    inline for (finish_reason_literals, 0..) |lit, i| {
        if (text.len == lit.len and std.mem.eql(u8, text, lit)) {
            return finish_reason_pool[finish_reason_offsets[i]..][0..lit.len];
        }
    }
    return null;
}

fn isInternedFinishReason(s: []const u8) bool {
    if (s.len == 0) return false;
    const base = @intFromPtr(&finish_reason_pool[0]);
    const ptr = @intFromPtr(s.ptr);
    return ptr >= base and ptr < base + finish_reason_pool.len;
}

/// Releases a string field this run copied, and leaves it pointing at the
/// shared empty slice.
///
/// A field is freed only when it has bytes: the empty slice every field starts
/// at is shared and not this run's to free, and a copied one is a leak if it
/// is kept. A caller that replaces one field mid-stream releases it through
/// this before writing the new value over it; the frame the old copy was read
/// from is gone by then, so the copy is what has to be released.
fn release(gpa: std.mem.Allocator, field: *[]u8) void {
    if (field.*.len != 0) gpa.free(field.*);
    field.* = &.{};
}

fn releaseConst(gpa: std.mem.Allocator, field: *[]const u8) void {
    if (field.*.len != 0 and !isInternedFinishReason(field.*)) gpa.free(field.*);
    field.* = &.{};
}

/// Replaces an owned field with what a frame carried, and copies only when the
/// value changed. The copy is taken before the old one is released, so an
/// allocation that fails leaves the field holding what it held. For `*[]const u8`
/// fields (such as `ChatResult.finish_reason`), standard literal values are
/// interned into `finish_reason_pool` with zero heap allocations.
pub fn keepChanged(gpa: std.mem.Allocator, current: anytype, next: ?[]const u8) !void {
    const T = @TypeOf(current);
    comptime {
        if (T != *[]u8 and T != *[]const u8) {
            @compileError("keepChanged expects *[]u8 or *[]const u8");
        }
    }
    const value = next orelse return;
    if (std.mem.eql(u8, current.*, value)) return;
    if (T == *[]const u8) {
        if (value.len == 0) {
            releaseConst(gpa, current);
            return;
        }
        if (internFinishReason(value)) |interned| {
            releaseConst(gpa, current);
            current.* = interned;
            return;
        }
        const owned = try ownString(gpa, value);
        releaseConst(gpa, current);
        current.* = owned;
        return;
    }
    const owned = try ownString(gpa, value);
    if (current.*.len != 0) gpa.free(current.*);
    current.* = owned;
}

/// Records what a frame said answered, in the two fields the session log reads.
/// A field whose value did not change is left alone: a provider repeats `model`
/// and `system_fingerprint` on every chunk of a stream, so a copy per frame is
/// an allocation per chunk to hold bytes that did not move. A frame that
/// carried no value leaves what an earlier one said.
pub fn recordServed(gpa: std.mem.Allocator, result: *ChatResult, served: ?[]const u8, fingerprint: ?[]const u8) !void {
    try keepChanged(gpa, &result.served_model, served);
    try keepChanged(gpa, &result.fingerprint, fingerprint);
}

/// Releases the strings and the argument buffers a list of calls owns. A slot
/// the frame parser filled to reach a later index holds nothing to release.
pub fn deinitCalls(gpa: std.mem.Allocator, calls: *std.ArrayList(ToolCall)) void {
    for (calls.items) |*call| {
        if (call.id.len != 0) gpa.free(call.id);
        if (call.name.len != 0) gpa.free(call.name);
        call.args.deinit(gpa);
    }
    calls.deinit(gpa);
}

/// A byte buffer that hands out an `Io.Writer` (the std ArrayList lost its
/// `writer` method in 0.16, so the adapter lives here once).
pub const JsonBuf = struct {
    allocating: Io.Writer.Allocating,

    pub fn init(allocator: std.mem.Allocator) JsonBuf {
        return .{ .allocating = .init(allocator) };
    }

    /// A buffer that already has room for `capacity` bytes. Use it where the
    /// size is known before the first write, so a record of a few hundred
    /// bytes does not walk the whole doubling ladder to get there, reallocating
    /// and copying at every step.
    pub fn initCapacity(allocator: std.mem.Allocator, capacity: usize) JsonBuf {
        return .{ .allocating = Io.Writer.Allocating.initCapacity(allocator, capacity) catch .init(allocator) };
    }

    pub fn deinit(self: *JsonBuf) void {
        self.allocating.deinit();
    }

    pub fn writer(self: *JsonBuf) *Io.Writer {
        return &self.allocating.writer;
    }

    /// Borrows the written bytes until the next write or `deinit`.
    pub fn items(self: *JsonBuf) []u8 {
        return self.allocating.written();
    }
};

/// The bytes that are copied through a JSON string exactly as they are, or
/// the inverse: a byte false here is one the escaper can step over without
/// looking at anything but itself.
///
/// It is one table rather than the pair of tests it replaces, because this is
/// the loop every byte of a turn passes through: a tool result, a file's
/// contents and up to `max_response_bytes` of the model's own text are all
/// written through here once per turn, and each byte was costing a C0
/// comparison, a quote test, a backslash test and an ASCII test before the
/// answer it already had in a table. Measured on ordinary source text that is
/// 2.1x the instructions per byte.
///
/// The rule the table encodes is the two tests it replaces, exactly: a C0
/// control, a quote and a backslash need an escape, a byte at or above 0x80
/// needs the UTF-8 check, and every other ASCII byte is copied. DEL (0x7f) is
/// one of those others, as it was before: JSON does not require it escaped.
const json_literal_byte = blk: {
    var table: [256]bool = @splat(false);
    for (0x20..0x80) |c| table[c] = true;
    table['"'] = false;
    table['\\'] = false;
    break :blk table;
};

const word_bytes = @sizeOf(u64);
const lane_ones: u64 = 0x0101010101010101;
const lane_highs: u64 = lane_ones * 0x80;

/// Whether all eight bytes of `word` are ones `json_literal_byte` copies as they are: none below
/// 0x20, none at or above 0x80, and no quote or backslash. Each test is the exact "does any byte
/// match" bit trick, so a word with one special byte is refused whole.
fn allLiteral(word: u64) bool {
    const below_space = (word -% lane_ones * 0x20) & ~word;
    const quote = ((word ^ lane_ones * '"') -% lane_ones) & ~word;
    const backslash = ((word ^ lane_ones * '\\') -% lane_ones) & ~word;
    return ((below_space | word | quote | backslash) & lane_highs) == 0;
}

/// Whether all eight bytes of `word` are printable ASCII (`0x20..0x7f`): none
/// below space, none DEL or above. This is `allLiteral` without the quote and
/// backslash refusals, spelled once here because `safeText` and
/// `terminalSafeAnswer` each carried the same two SWAR tests inline, so a
/// changed constant in one copy left the other agreeing with neither and no
/// test held the pair to the scalar rule.
fn allPrintable(word: u64) bool {
    const below_space = (word -% lane_ones * 0x20) & ~word;
    const del = ((word ^ lane_ones * 0x7f) -% lane_ones) & ~word;
    return ((below_space | word | del) & lane_highs) == 0;
}

/// Whether the word at `i` in `s` is printable ASCII, read whole. This
/// spells `allPrintable(readInt(...s[i..][0..word_bytes]))` once, so a
/// per-byte loop's word step names one test rather than repeating the
/// slice and the read at every caller.
fn wordAllPrintable(s: []const u8, i: usize) bool {
    return allPrintable(std.mem.readInt(u64, s[i..][0..word_bytes], .little));
}

const simd_len: usize = std.simd.suggestVectorLength(u8) orelse 16;
const Vec = @Vector(simd_len, u8);
const IVec = @Vector(simd_len, i8);
const VecMask = @Int(.unsigned, simd_len);

/// Index of the first byte at or after `start` in `s` that `json_literal_byte`
/// cannot copy verbatim (control < 0x20, quote, backslash, or non-ASCII >= 0x80).
inline fn firstNonJsonLiteral(s: []const u8, start: usize) usize {
    const ctrl_v: IVec = @splat(0x20);
    const quote_v: Vec = @splat('"');
    const slash_v: Vec = @splat('\\');
    var i = start;
    while (i + simd_len * 4 <= s.len) : (i += simd_len * 4) {
        const v0: Vec = s[i..][0..simd_len].*;
        const v1: Vec = s[i + simd_len ..][0..simd_len].*;
        const v2: Vec = s[i + simd_len * 2 ..][0..simd_len].*;
        const v3: Vec = s[i + simd_len * 3 ..][0..simd_len].*;
        const b0 = (@as(IVec, @bitCast(v0)) < ctrl_v) | (v0 == quote_v) | (v0 == slash_v);
        const b1 = (@as(IVec, @bitCast(v1)) < ctrl_v) | (v1 == quote_v) | (v1 == slash_v);
        const b2 = (@as(IVec, @bitCast(v2)) < ctrl_v) | (v2 == quote_v) | (v2 == slash_v);
        const b3 = (@as(IVec, @bitCast(v3)) < ctrl_v) | (v3 == quote_v) | (v3 == slash_v);
        const any: VecMask = @bitCast((b0 | b1) | (b2 | b3));
        if (any != 0) {
            const m0: VecMask = @bitCast(b0);
            if (m0 != 0) return i + @ctz(m0);
            const m1: VecMask = @bitCast(b1);
            if (m1 != 0) return i + simd_len + @as(usize, @ctz(m1));
            const m2: VecMask = @bitCast(b2);
            if (m2 != 0) return i + simd_len * 2 + @as(usize, @ctz(m2));
            const m3: VecMask = @bitCast(b3);
            return i + simd_len * 3 + @as(usize, @ctz(m3));
        }
    }
    while (i + simd_len <= s.len) {
        const v: Vec = s[i..][0..simd_len].*;
        // Signed i8 < 0x20 matches both C0 controls (0x00..0x1f -> 0..31)
        // and non-ASCII bytes (0x80..0xff -> -128..-1) in a single pcmpgtb.
        const sv: IVec = @bitCast(v);
        const bad = (sv < ctrl_v) | (v == quote_v) | (v == slash_v);
        const mask: VecMask = @bitCast(bad);
        if (mask != 0) return i + @ctz(mask);
        i += simd_len;
    }
    while (i < s.len and json_literal_byte[s[i]]) i += 1;
    return i;
}

/// Index of the first byte in `s[start..limit]` that is not printable ASCII (`0x20..0x7f`).
inline fn firstNonPrintable(s: []const u8, start: usize, limit: usize) usize {
    const one_v: Vec = @splat(1);
    const thresh_v: IVec = @splat(0x21);
    var i = start;
    while (i + simd_len * 4 <= limit) : (i += simd_len * 4) {
        const v0: Vec = s[i..][0..simd_len].*;
        const v1: Vec = s[i + simd_len ..][0..simd_len].*;
        const v2: Vec = s[i + simd_len * 2 ..][0..simd_len].*;
        const v3: Vec = s[i + simd_len * 3 ..][0..simd_len].*;
        const b0 = @as(IVec, @bitCast(v0 +% one_v)) < thresh_v;
        const b1 = @as(IVec, @bitCast(v1 +% one_v)) < thresh_v;
        const b2 = @as(IVec, @bitCast(v2 +% one_v)) < thresh_v;
        const b3 = @as(IVec, @bitCast(v3 +% one_v)) < thresh_v;
        const any: VecMask = @bitCast((b0 | b1) | (b2 | b3));
        if (any != 0) {
            const m0: VecMask = @bitCast(b0);
            if (m0 != 0) return i + @ctz(m0);
            const m1: VecMask = @bitCast(b1);
            if (m1 != 0) return i + simd_len + @as(usize, @ctz(m1));
            const m2: VecMask = @bitCast(b2);
            if (m2 != 0) return i + simd_len * 2 + @as(usize, @ctz(m2));
            const m3: VecMask = @bitCast(b3);
            return i + simd_len * 3 + @as(usize, @ctz(m3));
        }
    }
    while (i + simd_len <= limit) {
        const v: Vec = s[i..][0..simd_len].*;
        // Adding 1 maps 0x20..0x7e -> 0x21..0x7f (signed 33..127), while
        // 0x00..0x1f -> 1..32, 0x7f -> -128, and 0x80..0xff -> -127..0:
        // all non-printable bytes are strictly < 0x21 as signed i8.
        const sv: IVec = @bitCast(v +% one_v);
        const mask: VecMask = @bitCast(sv < thresh_v);
        if (mask != 0) return i + @ctz(mask);
        i += simd_len;
    }
    while (i < limit) : (i += 1) {
        const d = s[i];
        if (d < 0x20 or d >= 0x7f) break;
    }
    return i;
}

/// Index of the first byte at or after `start` in `s` that `terminalSafeAnswer`
/// cannot pass through as safe ASCII (printable ASCII plus `\n`, `\t`, `\r`).
inline fn firstNonAnswerSafe(s: []const u8, start: usize) usize {
    const one_v: Vec = @splat(1);
    const thresh_v: IVec = @splat(0x21);
    const nl_v: Vec = @splat('\n');
    const tb_v: Vec = @splat('\t');
    const cr_v: Vec = @splat('\r');
    var i = start;
    while (i + simd_len * 4 <= s.len) : (i += simd_len * 4) {
        const v0: Vec = s[i..][0..simd_len].*;
        const v1: Vec = s[i + simd_len ..][0..simd_len].*;
        const v2: Vec = s[i + simd_len * 2 ..][0..simd_len].*;
        const v3: Vec = s[i + simd_len * 3 ..][0..simd_len].*;
        const np0 = @as(IVec, @bitCast(v0 +% one_v)) < thresh_v;
        const np1 = @as(IVec, @bitCast(v1 +% one_v)) < thresh_v;
        const np2 = @as(IVec, @bitCast(v2 +% one_v)) < thresh_v;
        const np3 = @as(IVec, @bitCast(v3 +% one_v)) < thresh_v;
        const any: VecMask = @bitCast((np0 | np1) | (np2 | np3));
        if (any != 0) {
            inline for (.{ .{ v0, np0, 0 }, .{ v1, np1, simd_len }, .{ v2, np2, simd_len * 2 }, .{ v3, np3, simd_len * 3 } }) |item| {
                const v = item[0];
                const np_mask: VecMask = @bitCast(item[1]);
                if (np_mask != 0) {
                    const ws = (v == nl_v) | (v == tb_v) | (v == cr_v);
                    const mask = np_mask & ~@as(VecMask, @bitCast(ws));
                    if (mask != 0) return i + item[2] + @as(usize, @ctz(mask));
                }
            }
        }
    }
    while (i + simd_len <= s.len) {
        const v: Vec = s[i..][0..simd_len].*;
        const sv: IVec = @bitCast(v +% one_v);
        const np_mask: VecMask = @bitCast(sv < thresh_v);
        if (np_mask != 0) {
            const ws = (v == nl_v) | (v == tb_v) | (v == cr_v);
            const mask = np_mask & ~@as(VecMask, @bitCast(ws));
            if (mask != 0) return i + @ctz(mask);
        }
        i += simd_len;
    }
    while (i < s.len) : (i += 1) {
        const d = s[i];
        if ((d >= 0x20 and d < 0x7f) or d == '\n' or d == '\t' or d == '\r') continue;
        break;
    }
    return i;
}

/// Writes `s` as a JSON string. Text reaching here came from outside the
/// process: a tool result, a file's bytes, a working directory, an argv entry.
/// Bytes above ASCII are copied when they form a UTF-8 sequence and become
/// U+FFFD when they do not, because a lone byte is not a JSON string and one
/// invalid sequence in a tool result fails the whole request with a 400.
pub fn writeJsonString(w: *Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    _ = try writeJsonContent(w, s);
    try w.writeByte('"');
}

/// Return the decoded byte length, including replacements for invalid UTF-8.
pub fn writeJsonContent(w: *Io.Writer, s: []const u8) !usize {
    var decoded = s.len;
    var i: usize = 0;
    var start: usize = 0;
    while (i < s.len) {
        i = firstNonJsonLiteral(s, i);
        if (i >= s.len) break;
        const c = s[i];
        // `firstNonJsonLiteral` only stops on ASCII bytes that require escaping
        // (< 0x20, '"', '\\') or non-ASCII bytes (>= 0x80).
        if (c < 0x80) {
            try w.writeAll(s[start..i]);
            switch (c) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                0x08 => try w.writeAll("\\b"),
                0x0c => try w.writeAll("\\f"),
                // The generic formatter is a lot of machinery to emit six fixed
                // bytes, and this is the per-byte arm of the loop every byte of
                // a turn passes through: a binary file or a control-heavy tool
                // result pays it once per byte. The byte is below 0x20 here, so
                // the high nibble is zero and the escape is always `\u00xx`.
                else => try w.writeAll(&.{ '\\', 'u', '0', '0', hex_digits[c >> 4], hex_digits[c & 0x0f] }),
            }
            i += 1;
            start = i;
            continue;
        }
        // Only a byte at or above 0x80 reaches here, so every one of them is
        // measured rather than most of them being ruled out first.
        const len = utf8SequenceLen(s, i);
        if (len == 0) {
            try w.writeAll(s[start..i]);
            try w.writeAll("\u{fffd}");
            decoded += 2;
            i += 1;
            start = i;
            continue;
        }
        i += len;
    }
    try w.writeAll(s[start..i]);
    return decoded;
}

fn jsonNeedsEscape(c: u8) bool {
    return c < 0x20 or c == '"' or c == '\\';
}

/// The most bytes one UTF-8 character is made of, which bounds how far back
/// from the end of a string the search for an unfinished character looks.
const utf8_max_sequence_bytes = 4;

/// The length of the UTF-8 sequence starting at `i`, or 0 where the bytes are
/// not one: a bad lead byte, a truncated tail, or an overlong or surrogate
/// encoding all read as a replacement rather than being copied through.
pub fn utf8SequenceLen(s: []const u8, i: usize) usize {
    const decoded = utf8DecodeAt(s, i) orelse return 0;
    return decoded.len;
}

/// The length and code point of the sequence starting at `i`, or null where
/// the bytes are not one, on the same terms `utf8SequenceLen` gives. One
/// decode serves both answers: a loop that needs the code point as well as
/// the length used to decode here to measure the sequence and then decode
/// the same bytes again for the character, which is the call every
/// non-ASCII byte of a turn pays twice.
fn utf8DecodeAt(s: []const u8, i: usize) ?struct { len: usize, cp: u21 } {
    const want = std.unicode.utf8ByteSequenceLength(s[i]) catch return null;
    const end = i + want;
    if (end > s.len) return null;
    // One decode replaces a whole-slice validation per character: the decoders
    // reject the same overlong, surrogate and over-ceiling encodings
    // `utf8ValidateSlice` does (checked exhaustively over short sequences).
    const cp = std.unicode.utf8Decode(s[i..end]) catch return null;
    return .{ .len = want, .cp = cp };
}

/// How many bytes at the end of `s` are the start of a sequence `s` cuts in
/// half, and 0 when it ends on a character boundary.
///
/// The transport chunks a completion body wherever it likes, which is a byte
/// boundary rather than a character one: `\xe6\x97\xa5` arriving as `\xe6\x97`
/// then `\xa5` is a legal chunking of a legal answer. Writing the first half
/// out as it arrives puts a replacement glyph and then a broken byte on the
/// operator's screen, and a reader validating each write as text sees two
/// fragments where there is one character. A caller that writes `s` as it grows
/// holds this many bytes back until the next chunk completes them.
///
/// Bytes that are not a sequence at all are not half of one: a lead byte
/// nothing follows, and a run of continuation bytes with no lead, are what
/// they are on their own, and holding them back would stall the output behind
/// text that will never be completed.
pub fn partialTailLen(s: []const u8) usize {
    var n: usize = 1;
    while (n <= utf8_max_sequence_bytes and n <= s.len) : (n += 1) {
        const c = s[s.len - n];
        if (c & 0xc0 != 0x80) {
            const want = std.unicode.utf8ByteSequenceLength(c) catch return 0;
            return if (want > n) n else 0;
        }
    }
    return 0;
}

/// The code points that change what a terminal shows without contributing a
/// glyph of their own: the bidi controls that reorder or mirror everything
/// around them, the zero-width characters, and the soft hyphen. Each of them is
/// well-formed UTF-8 and none of them is a C0 or C1 control, so the byte tests
/// every escaper here already has pass them through, and the result is a
/// diagnostic that names a different thing than the one it quotes:
/// `deploy/\u{202e}gnp.exe` reaches the screen as `deploy/exe.png`, so a reader
/// who copies what they were shown types a name that is not the name the tool
/// was asked for. Whether that is a name a filesystem allowed or a trick
/// played on the reader is not this function's question; what belongs to it is
/// that no byte reaches a terminal without being written out first.
///
/// U+200D is deliberately not in the set: it is the joiner an emoji sequence is
/// built from, and escaping it splits `\u{1f469}\u{200d}\u{1f4bb}` into three
/// glyphs where there was one. It has no display effect on its own, so it
/// carries nothing that can be hidden behind it. The same reason keeps out the
/// characters that only change the picture of the base before them (the
/// variation selectors U+FE00..U+FE0F and U+E0100..U+E01EF, the Mongolian free
/// variation selectors) and the tag characters a subdivision flag spells its
/// letters with (`\u{1f3f4}\u{e0067}\u{e0062}\u{e0065}\u{e006e}\u{e0067}\u{e007f}`),
/// which is why only U+E0001 is below.
///
/// What is left of Unicode's default-ignorable characters is here, because a
/// set built from the handful that are commonly seen is a set a name can be
/// spelled around: `deploy/\u{3164}gnp.exe` and `deploy/\u{fffa}gnp.exe` are
/// names that read as `deploy/gnp.exe` on the terminal, and neither carries a
/// byte any other test in this file refuses.
pub fn isInvisibleFormat(cp: u21) bool {
    if (cp < 0x034f) return cp == 0x00ad;
    if ((cp > 0x3164 and cp < 0xfeff) or (cp > 0x1d17a and cp != 0xe0001)) return false;
    return switch (cp) {
        // SOFT HYPHEN, ZERO WIDTH SPACE, ZERO WIDTH NON-JOINER, LEFT-TO-RIGHT
        // MARK, RIGHT-TO-LEFT MARK, ARABIC LETTER MARK.
        0x00ad, 0x200b, 0x200c, 0x200e, 0x200f, 0x061c => true,
        // COMBINING GRAPHEME JOINER, the mark that has no picture at all: it
        // exists to keep two characters apart that would otherwise join, so
        // `a\u{034f}b` and `ab` are one string on the screen and two to
        // whatever compares them.
        0x034f => true,
        // LRE, RLE, PDF, LRO, RLO: the embeddings and overrides, which are how
        // a file name is spelled backwards.
        0x202a...0x202e => true,
        // WORD JOINER, then FUNCTION APPLICATION, INVISIBLE TIMES, INVISIBLE
        // SEPARATOR and INVISIBLE PLUS, then the isolates LRI, RLI, FSI and
        // PDI, then the deprecated format characters the Unicode standard
        // withdrew. The four in the middle are arithmetic operators the
        // standard reserved and never gave a glyph, so `a\u{2062}b` and `ab`
        // are one string on the screen and two strings to whatever compares
        // them.
        0x2060...0x2064, 0x2066...0x206f => true,
        // ZERO WIDTH NO-BREAK SPACE, a byte order mark inside a value rather
        // than ahead of it.
        0xfeff => true,
        // MONGOLIAN VOWEL SEPARATOR, a format character in every Unicode
        // version from 3.2 to 6.3 and a spacing character now. A tree that
        // still spells a name with it, a copy of a file name out of a
        // rendering from before, is text that prints as nothing.
        0x180e => true,
        // HANGUL CHOSEONG FILLER and HANGUL JUNGSEONG FILLER, then KHMER VOWEL
        // INHERENT AQ and AA: marks for a syllable that is not there, which is
        // how a name is padded with nothing in front of a reader.
        0x115f, 0x1160, 0x17b4, 0x17b5 => true,
        // HANGUL FILLER and HALFWIDTH HANGUL FILLER: a character whose whole
        // job is to hold a blank cell, and the two a name is spelled with when
        // whoever wrote it wanted it to look like another name.
        0x3164, 0xffa0 => true,
        // MUSICAL SYMBOL BEGIN BEAM through MUSICAL SYMBOL END TIE: the
        // formatting of a score, which prints as nothing outside one.
        0x1d173...0x1d17a => true,
        // INTERLINEAR ANNOTATION ANCHOR, SEPARATOR and TERMINATOR: they bracket
        // text a reader is not shown wherever annotations are rendered, so a
        // name holding `\u{fff9}...\u{fffb}` is a name with text behind it that
        // no copy of the name carries.
        0xfff9...0xfffb => true,
        // LANGUAGE TAG, the format character that labels the run of text around
        // it, which no reader sees.
        0xe0001 => true,
        else => false,
    };
}

/// The escape of one code point: `\uXXXX` for the three-byte-and-under
/// characters, six bytes, and `\UXXXXXXXX` for the astral ones, ten. Longer
/// than the `\xNN` escape of a control, and only a code point above ASCII needs
/// it.
///
/// The two spellings are not interchangeable: four hex digits cannot name
/// U+1D173, and writing its low sixteen bits alone hands the reader a
/// different character in the private use area instead of the one that was
/// quoted. `\UXXXXXXXX` is the spelling the config reader already takes for the
/// same reason, so a reader who has met one escape in this program has met both.
fn appendCodepointEscape(out: *std.ArrayList(u8), arena: std.mem.Allocator, cp: u21) !void {
    var buf: [10]u8 = undefined;
    buf[0] = '\\';
    if (cp > 0xffff) {
        const wide: u32 = cp;
        buf[1] = 'U';
        inline for (0..8) |k| {
            buf[2 + k] = hex_digits[@intCast((wide >> @intCast(28 - k * 4)) & 0xf)];
        }
        try out.appendSlice(arena, buf[0..10]);
        return;
    }
    buf[1] = 'u';
    inline for (0..4) |k| {
        buf[2 + k] = hex_digits[@intCast((cp >> @intCast(12 - k * 4)) & 0xf)];
    }
    try out.appendSlice(arena, buf[0..6]);
}

/// How many bytes the escape above is for this code point, which the budget in
/// `safeText` needs before it spends them.
fn codepointEscapeBytes(cp: u21) usize {
    return if (cp > 0xffff) 10 else 6;
}

/// A JSON string, and nothing else. A number, a `number_string` or a container
/// is not one, so a call carrying a bare number reads as one that left the
/// argument out; `maybeNum` is the reader that accepts both spellings of a
/// number.
pub fn str(v: ?std.json.Value) ?[]const u8 {
    const value = v orelse return null;
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

/// A count a JSON value spells, or null when it spells no count at all. This is
/// the one reader of a count the tree shares: `num` answers zero for what it
/// cannot read, the usage folding has to answer null instead, and the model-
/// supplied counts want null as well, and three copies of this switch drifted
/// into disagreeing about whether `" 5 "` is five.
///
/// A number spelled as a string is a number a provider or a model meant, so it
/// is read as one, and the whitespace around it is part of the spelling rather
/// than part of the number. A value of some other JSON type is a count nobody
/// sent.
///
/// A negative or over-ceiling integer spelled as a string is no count, not a
/// huge one: saturating it the way the float arm below saturates would read
/// `"-5"` as a limit of every line and an over-long digit string as a bill at
/// the ceiling, where the count meant was unreadable. The bare-integer
/// spelling of the same value cannot reach the ceiling (`std.json` keeps one
/// that does not fit an `i64` as a `number_string`), so this arm is the only
/// spelling that can, and it answers null for it on purpose.
pub fn countArg(v: ?std.json.Value) ?u64 {
    const value = v orelse return null;
    return switch (value) {
        // A negative count is no count, the same case as NaN below: answering
        // zero for it folds `-1` into slot 0 (a streamed call index lands on
        // the first call) and reads a negative limit as one line, where the
        // count meant was unreadable and the caller's default was wanted.
        // Callers that default on null already handle this; `numOrZero`
        // spells it zero for the counters that start at zero.
        .integer => |n| if (n >= 0) @intCast(n) else null,
        // NaN is no count, not a zero one: `lossyCast` answers 0 for it, and a
        // caller that defaults on null (a git limit) would take that 0 for a
        // count the model sent and clamp it to one line, where the count it
        // meant to send was unreadable. -0.0 is zero (`-0.0 >= 0` holds) and a
        // large float saturates; a negative float is no count, as above.
        .float => |f| if (f >= 0) std.math.lossyCast(u64, f) else null,
        .number_string, .string => |s| std.fmt.parseInt(u64, std.mem.trim(u8, s, " \t\r\n"), 10) catch null,
        else => null,
    };
}

/// `countArg` with the absent answer spelled zero, for the caller that
/// answers a total a frame left out as no count at all.
fn numOrZero(v: ?std.json.Value) u64 {
    return countArg(v) orelse 0;
}

/// A count a frame carried, or null when the frame left it out. `numOrZero` answers 0
/// for both, which is the right answer for a counter that starts at zero and
/// the wrong one for folding one frame into a total another frame already set:
/// a frame that carries `cached_tokens` alone must not read as a run that spent
/// no prompt tokens. A declared field the provider omitted parses as JSON
/// `null` rather than as an absent optional, so both are null here.
///
/// A count the frame spelled as a string is read as the number it spells, the
/// way the model-supplied counts in `tool` are: a provider that quotes
/// `prompt_tokens` meant a prompt-token count, and reading the quotes as zero
/// is a run whose usage line reports it spent nothing.
///
/// A string that is not a number is the same case as an omitted field rather
/// than the case of a zero count: the frame carried no count, and folding `0`
/// in would erase the count an earlier frame set. It is counted in
/// `unparsable` rather than folded in, because a counter the run read as zero
/// is a bill that comes up short with nothing on the operator's screen to say
/// why.
pub fn maybeNum(v: ?std.json.Value, unparsable: ?*usize) ?u64 {
    const value = v orelse return null;
    // Only the quoted spelling is counted when it is not a number; every
    // other shape is `countArg`'s answer, which is null for a negative, NaN,
    // boolean, container or JSON null alike. Folding any of those in as the
    // zero `countArg` refuses would erase what an earlier frame billed, and
    // `usage.total` is what `spendCeilingReached` reads.
    switch (value) {
        .string, .number_string => {
            if (countArg(value)) |n| return n;
            if (unparsable) |n| n.* += 1;
            return null;
        },
        else => return countArg(value),
    }
}

/// A count the model sent, as a `usize`. `numOrZero` saturates at the `u64` ceiling,
/// which a 32-bit build cannot hold, so the cast clamps instead of trapping:
/// a number too large to be a line count is a number that means "all of them".
pub fn numCount(v: ?std.json.Value) usize {
    return std.math.cast(usize, numOrZero(v)) orelse std.math.maxInt(usize);
}

/// A streamed call index, as a `usize`. A negative, NaN or unreadable index
/// is no slot at all, so it saturates to the ceiling `applyCallDelta` caps
/// against and the fragment is counted over-cap rather than landing on slot
/// zero and gluing its arguments onto the first call. A missing index
/// (`null`, JSON `null`) keeps the historical slot zero: providers that omit
/// `index` on a single-call stream mean the first call, and the absent
/// spelling is the one that carries that meaning.
pub fn numIndex(v: ?std.json.Value) usize {
    const value = v orelse return 0;
    if (value == .null) return 0;
    const n = countArg(value) orelse return std.math.maxInt(usize);
    return std.math.cast(usize, n) orelse std.math.maxInt(usize);
}

/// A provider string this run will own, or the shared empty slice when the
/// provider sent nothing.
///
/// Ownership here is carried by emptiness: `release` and `deinitCalls`
/// free a field only when it has bytes, because that is the test for a copy
/// this run made. Duping an empty string anyway breaks the test in the middle of
/// a stream: the field keeps its length of zero, so the next frame overwrites
/// it without releasing it, and the result's own deinit skips it as well. One
/// allocation per empty field, for every field the stream empties.
pub fn ownString(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    if (text.len == 0) return &.{};
    return try gpa.dupe(u8, text);
}

// Every Mn/Mc/Me code point in Unicode 16 (from `unicodedata`), so a cut
// never strands a base apart from a mark a Latin-only table would miss:
// a Devanagari vowel sign (U+093E, Mc), a Hebrew point (U+05B0, Mn) and a
// Thai vowel (U+0E31, Mn) all attach to the base before them and render as a
// different syllable without it. Variation selectors (U+FE00..U+FE0F,
// U+E0100..U+E01EF) are left out here on purpose: they are cluster
// continuations below, which keep the base when the cut takes the selector,
// where a combining mark takes the base with it.
// ponytail: Mn/Mc/Me plus ZWNJ and Hangul jamo vowels/trails, not full
// UAX #29 grapheme breaks (no GB9c linker+consonant or GB12/13 pair parity);
// use a Unicode segmenter for full clusters.
fn isCombiningMark(cp: u21) bool {
    return switch (cp) {
        0x200c => true, // ZERO WIDTH NON-JOINER: no break before it (GB9).
        // HANGUL JUNGSEONG and JONGSEONG: no break inside a syllable
        // (GB6..GB8), so a vowel or trail after the cut takes its lead
        // jamo with it, the way a combining mark takes its base.
        0x1160...0x11ff, 0xd7b0...0xd7ff => true,
        0x300...0x36f, 0x483...0x489, 0x591...0x5bd, 0x5bf...0x5bf, 0x5c1...0x5c2, 0x5c4...0x5c5 => true,
        0x5c7...0x5c7, 0x610...0x61a, 0x64b...0x65f, 0x670...0x670, 0x6d6...0x6dc, 0x6df...0x6e4 => true,
        0x6e7...0x6e8, 0x6ea...0x6ed, 0x711...0x711, 0x730...0x74a, 0x7a6...0x7b0, 0x7eb...0x7f3 => true,
        0x7fd...0x7fd, 0x816...0x819, 0x81b...0x823, 0x825...0x827, 0x829...0x82d, 0x859...0x85b => true,
        0x897...0x89f, 0x8ca...0x8e1, 0x8e3...0x903, 0x93a...0x93c, 0x93e...0x94f, 0x951...0x957 => true,
        0x962...0x963, 0x981...0x983, 0x9bc...0x9bc, 0x9be...0x9c4, 0x9c7...0x9c8, 0x9cb...0x9cd => true,
        0x9d7...0x9d7, 0x9e2...0x9e3, 0x9fe...0x9fe, 0xa01...0xa03, 0xa3c...0xa3c, 0xa3e...0xa42 => true,
        0xa47...0xa48, 0xa4b...0xa4d, 0xa51...0xa51, 0xa70...0xa71, 0xa75...0xa75, 0xa81...0xa83 => true,
        0xabc...0xabc, 0xabe...0xac5, 0xac7...0xac9, 0xacb...0xacd, 0xae2...0xae3, 0xafa...0xaff => true,
        0xb01...0xb03, 0xb3c...0xb3c, 0xb3e...0xb44, 0xb47...0xb48, 0xb4b...0xb4d, 0xb55...0xb57 => true,
        0xb62...0xb63, 0xb82...0xb82, 0xbbe...0xbc2, 0xbc6...0xbc8, 0xbca...0xbcd, 0xbd7...0xbd7 => true,
        0xc00...0xc04, 0xc3c...0xc3c, 0xc3e...0xc44, 0xc46...0xc48, 0xc4a...0xc4d, 0xc55...0xc56 => true,
        0xc62...0xc63, 0xc81...0xc83, 0xcbc...0xcbc, 0xcbe...0xcc4, 0xcc6...0xcc8, 0xcca...0xccd => true,
        0xcd5...0xcd6, 0xce2...0xce3, 0xcf3...0xcf3, 0xd00...0xd03, 0xd3b...0xd3c, 0xd3e...0xd44 => true,
        0xd46...0xd48, 0xd4a...0xd4d, 0xd57...0xd57, 0xd62...0xd63, 0xd81...0xd83, 0xdca...0xdca => true,
        0xdcf...0xdd4, 0xdd6...0xdd6, 0xdd8...0xddf, 0xdf2...0xdf3, 0xe31...0xe31, 0xe34...0xe3a => true,
        0xe47...0xe4e, 0xeb1...0xeb1, 0xeb4...0xebc, 0xec8...0xece, 0xf18...0xf19, 0xf35...0xf35 => true,
        0xf37...0xf37, 0xf39...0xf39, 0xf3e...0xf3f, 0xf71...0xf84, 0xf86...0xf87, 0xf8d...0xf97 => true,
        0xf99...0xfbc, 0xfc6...0xfc6, 0x102b...0x103e, 0x1056...0x1059, 0x105e...0x1060, 0x1062...0x1064 => true,
        0x1067...0x106d, 0x1071...0x1074, 0x1082...0x108d, 0x108f...0x108f, 0x109a...0x109d, 0x135d...0x135f => true,
        0x1712...0x1715, 0x1732...0x1734, 0x1752...0x1753, 0x1772...0x1773, 0x17b4...0x17d3, 0x17dd...0x17dd => true,
        0x180b...0x180d, 0x180f...0x180f, 0x1885...0x1886, 0x18a9...0x18a9, 0x1920...0x192b, 0x1930...0x193b => true,
        0x1a17...0x1a1b, 0x1a55...0x1a5e, 0x1a60...0x1a7c, 0x1a7f...0x1a7f, 0x1ab0...0x1ace, 0x1b00...0x1b04 => true,
        0x1b34...0x1b44, 0x1b6b...0x1b73, 0x1b80...0x1b82, 0x1ba1...0x1bad, 0x1be6...0x1bf3, 0x1c24...0x1c37 => true,
        0x1cd0...0x1cd2, 0x1cd4...0x1ce8, 0x1ced...0x1ced, 0x1cf4...0x1cf4, 0x1cf7...0x1cf9, 0x1dc0...0x1dff => true,
        0x20d0...0x20f0, 0x2cef...0x2cf1, 0x2d7f...0x2d7f, 0x2de0...0x2dff, 0x302a...0x302f, 0x3099...0x309a => true,
        0xa66f...0xa672, 0xa674...0xa67d, 0xa69e...0xa69f, 0xa6f0...0xa6f1, 0xa802...0xa802, 0xa806...0xa806 => true,
        0xa80b...0xa80b, 0xa823...0xa827, 0xa82c...0xa82c, 0xa880...0xa881, 0xa8b4...0xa8c5, 0xa8e0...0xa8f1 => true,
        0xa8ff...0xa8ff, 0xa926...0xa92d, 0xa947...0xa953, 0xa980...0xa983, 0xa9b3...0xa9c0, 0xa9e5...0xa9e5 => true,
        0xaa29...0xaa36, 0xaa43...0xaa43, 0xaa4c...0xaa4d, 0xaa7b...0xaa7d, 0xaab0...0xaab0, 0xaab2...0xaab4 => true,
        0xaab7...0xaab8, 0xaabe...0xaabf, 0xaac1...0xaac1, 0xaaeb...0xaaef, 0xaaf5...0xaaf6, 0xabe3...0xabea => true,
        0xabec...0xabed, 0xfb1e...0xfb1e, 0xfe20...0xfe2f, 0x101fd...0x101fd, 0x102e0...0x102e0, 0x10376...0x1037a => true,
        0x10a01...0x10a03, 0x10a05...0x10a06, 0x10a0c...0x10a0f, 0x10a38...0x10a3a, 0x10a3f...0x10a3f, 0x10ae5...0x10ae6 => true,
        0x10d24...0x10d27, 0x10d69...0x10d6d, 0x10eab...0x10eac, 0x10efc...0x10eff, 0x10f46...0x10f50, 0x10f82...0x10f85 => true,
        0x11000...0x11002, 0x11038...0x11046, 0x11070...0x11070, 0x11073...0x11074, 0x1107f...0x11082, 0x110b0...0x110ba => true,
        0x110c2...0x110c2, 0x11100...0x11102, 0x11127...0x11134, 0x11145...0x11146, 0x11173...0x11173, 0x11180...0x11182 => true,
        0x111b3...0x111c0, 0x111c9...0x111cc, 0x111ce...0x111cf, 0x1122c...0x11237, 0x1123e...0x1123e, 0x11241...0x11241 => true,
        0x112df...0x112ea, 0x11300...0x11303, 0x1133b...0x1133c, 0x1133e...0x11344, 0x11347...0x11348, 0x1134b...0x1134d => true,
        0x11357...0x11357, 0x11362...0x11363, 0x11366...0x1136c, 0x11370...0x11374, 0x113b8...0x113c0, 0x113c2...0x113c2 => true,
        0x113c5...0x113c5, 0x113c7...0x113ca, 0x113cc...0x113d0, 0x113d2...0x113d2, 0x113e1...0x113e2, 0x11435...0x11446 => true,
        0x1145e...0x1145e, 0x114b0...0x114c3, 0x115af...0x115b5, 0x115b8...0x115c0, 0x115dc...0x115dd, 0x11630...0x11640 => true,
        0x116ab...0x116b7, 0x1171d...0x1172b, 0x1182c...0x1183a, 0x11930...0x11935, 0x11937...0x11938, 0x1193b...0x1193e => true,
        0x11940...0x11940, 0x11942...0x11943, 0x119d1...0x119d7, 0x119da...0x119e0, 0x119e4...0x119e4, 0x11a01...0x11a0a => true,
        0x11a33...0x11a39, 0x11a3b...0x11a3e, 0x11a47...0x11a47, 0x11a51...0x11a5b, 0x11a8a...0x11a99, 0x11c2f...0x11c36 => true,
        0x11c38...0x11c3f, 0x11c92...0x11ca7, 0x11ca9...0x11cb6, 0x11d31...0x11d36, 0x11d3a...0x11d3a, 0x11d3c...0x11d3d => true,
        0x11d3f...0x11d45, 0x11d47...0x11d47, 0x11d8a...0x11d8e, 0x11d90...0x11d91, 0x11d93...0x11d97, 0x11ef3...0x11ef6 => true,
        0x11f00...0x11f01, 0x11f03...0x11f03, 0x11f34...0x11f3a, 0x11f3e...0x11f42, 0x11f5a...0x11f5a, 0x13440...0x13440 => true,
        0x13447...0x13455, 0x1611e...0x1612f, 0x16af0...0x16af4, 0x16b30...0x16b36, 0x16f4f...0x16f4f, 0x16f51...0x16f87 => true,
        0x16f8f...0x16f92, 0x16fe4...0x16fe4, 0x16ff0...0x16ff1, 0x1bc9d...0x1bc9e, 0x1cf00...0x1cf2d, 0x1cf30...0x1cf46 => true,
        0x1d165...0x1d169, 0x1d16d...0x1d172, 0x1d17b...0x1d182, 0x1d185...0x1d18b, 0x1d1aa...0x1d1ad, 0x1d242...0x1d244 => true,
        0x1da00...0x1da36, 0x1da3b...0x1da6c, 0x1da75...0x1da75, 0x1da84...0x1da84, 0x1da9b...0x1da9f, 0x1daa1...0x1daaf => true,
        0x1e000...0x1e006, 0x1e008...0x1e018, 0x1e01b...0x1e021, 0x1e023...0x1e024, 0x1e026...0x1e02a, 0x1e08f...0x1e08f => true,
        0x1e130...0x1e136, 0x1e2ae...0x1e2ae, 0x1e2ec...0x1e2ef, 0x1e4ec...0x1e4ef, 0x1e5ee...0x1e5ef, 0x1e8d0...0x1e8d6 => true,
        0x1e944...0x1e94a => true,
        else => false,
    };
}

/// A code point that carries no glyph of its own and renders only as part of a
/// cluster with a base: the joiner that glues a ZWJ emoji sequence together, a
/// variation selector that picks the emoji or text picture for the base before
/// it, an emoji modifier (skin tone) that recolors a base, the regional
/// indicators a flag is a pair of, and the tag characters a flag subdivision
/// spells its letters with. Left at the end of a clamped prefix they read as
/// nothing, so the model is shown an emoji that has silently lost the face,
/// the tone, or half of its flag. The combining marks above are the same kind
/// of character for a script that writes with them; these are the ones an
/// emoji sequence is written with, and they are exactly the set a run of them
/// leaves the cluster joined to rather than the base itself.
fn isClusterContinuation(cp: u21) bool {
    return switch (cp) {
        // ZERO WIDTH JOINER, the glue in 👩‍👩‍👧, and its non-joiner twin,
        // which keeps the characters either side of it apart.
        0x200c, 0x200d => true,
        // VARIATION SELECTORS, which pick the text or emoji picture for the
        // base before them (❤ with, ❤ without): the whole BMP set, not only
        // -15/-16, and the astral set after them.
        0xfe00...0xfe0f, 0xe0100...0xe01ef => true,
        // PREPEND characters, which take their glyph from the character
        // after them (GB9b): left at the end of a cut they join to nothing
        // that follows.
        0x0600...0x0605, 0x06dd, 0x070f, 0x0890...0x0891, 0x08e2, 0x0d4e, 0x110bd, 0x110cd, 0x111c2...0x111c3, 0x111c5, 0x1bca0...0x1bca3, 0x1d173...0x1d182 => true,
        // EMOJI MODIFIER FITZPATRICK TYPE-1-2..TYPE-6, the skin tones 👍🏻.
        0x1f3fb...0x1f3ff => true,
        // REGIONAL INDICATOR SYMBOL LETTER A..Z, the halves a flag is made of.
        0x1f1e6...0x1f1ff => true,
        // TAG characters, the ASCII a subdivision flag (🏴󠁧󠁢󠁥󠁮󠁧󠁿) spells with.
        0xe0020...0xe007f => true,
        // COMBINING ENCLOSING KEYCAP, the mark after 1️⃣.
        0x20e3 => true,
        else => false,
    };
}

/// A UTF-8 prefix under `max`, keeping the combining marks and cluster
/// continuations above with the base they attach to. Every caller sends the
/// result in a JSON request body.
pub fn clamp(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
    // If the next codepoint is a mark, remove the preceding codepoint,
    // walking its own bytes rather than subtracting the next mark's width.
    // A CR/LF pair is one grapheme (GB3): a cut between them keeps neither,
    // or the kept prefix ends on a bare carriage return.
    while (end > 0) {
        const decoded = utf8DecodeAt(s, end) orelse break;
        const cp = decoded.cp;
        if (cp == '\n' and s[end - 1] == '\r') {
            end -= 1;
            continue;
        }
        if (!isCombiningMark(cp)) break;
        end -= 1;
        while (end > 0 and s[end] & 0xc0 == 0x80) end -= 1;
    }
    // The kept prefix may end on a cluster continuation whose base is just
    // before it (a woman then a joiner, a thumb then a skin tone). That base is
    // present, so the forward walk above, which only looks at what comes after
    // the cut, does not see it: without this the prefix keeps a dangling
    // joiner or a tone that renders as nothing. Step back over any run of them
    // so the cut never leaves a continuation with nothing for it to join.
    while (end > 0) {
        // The last code point of the kept prefix.
        var start = end - 1;
        while (start > 0 and s[start] & 0xc0 == 0x80) start -= 1;
        const decoded = utf8DecodeAt(s, start) orelse break;
        const len = decoded.len;
        if (start + len != end) break; // not the whole last code point
        const cp = decoded.cp;
        if (!isClusterContinuation(cp)) break;
        // A regional indicator keeps a pair: two at the end of the kept
        // prefix are one flag, so only an odd trailing run loses its last
        // letter. Counting back over the run (GB12/13: no break between a
        // pair) instead of stepping over both letters is what keeps a
        // complete flag a `max` cut lands on from being dropped whole.
        if (cp >= 0x1f1e6 and cp <= 0x1f1ff) {
            var run: usize = 1;
            var back = start;
            while (back > 0) {
                var prev = back - 1;
                while (prev > 0 and s[prev] & 0xc0 == 0x80) prev -= 1;
                const decoded_prev = utf8DecodeAt(s, prev) orelse break;
                const plen = decoded_prev.len;
                if (prev + plen != back) break;
                const pcp = decoded_prev.cp;
                if (pcp < 0x1f1e6 or pcp > 0x1f1ff) break;
                run += 1;
                back = prev;
            }
            if (run % 2 == 0) break;
            // Odd: dropping this letter leaves the rest of the run even,
            // which the outer walk would recount letter by letter only to
            // break keeping it whole. Keep that even remainder now — it is
            // a whole number of flags — and stop, exactly as the recount
            // would: only a run of one falls through to the `end = start`
            // below, where the letter before the run is judged next.
            if (run > 1) return s[0..start];
        }
        end = start;
    }
    return s[0..end];
}

const hex_digits = "0123456789abcdef";

/// The UTF-8 byte order mark, which is not text: it says what the encoding is
/// and belongs to no value. Editors on Windows, and older ones elsewhere, write
/// it at the head of a file they save as UTF-8, so a config or a key file
/// arrives with it whether or not anybody asked for one.
pub const bom = "\u{feff}";

/// `text` without a leading byte order mark, and unchanged when there is none.
/// Every text file this program reads on the operator's behalf goes through
/// here: the mark is invisible in an editor, so a key file carrying one sent a
/// U+FEFF ahead of the key to the provider, and a config carrying one put the
/// mark inside its first key, which then matched no key this program knows.
pub fn stripBom(text: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, bom)) text[bom.len..] else text;
}

/// A percent-encoded URI component, as the bytes it stands for: every `%XY`
/// followed by two hex digits becomes the byte `XY`, and every other byte is
/// copied as it is.
///
/// A URI is the one form in which a path arrives here already encoded: RFC
/// 3986 reserves `%` for escapes and sends a space as `%20` and an `é` as
/// `%C3%A9`, because a request line and a header carry no other spelling. The
/// filesystem knows none of that, so a `file:///tmp/caf%C3%A9.txt` a client
/// links names a file the tools could not open until the escapes were read
/// back: the path they were handed was `caf%C3%A9` spelled out, a name no
/// directory holds.
///
/// A `%` that two hex digits do not follow is copied rather than dropped or
/// refused: a file name may carry a literal `%` the sender never encoded, and
/// the decoder has no way to tell that `%` from a broken escape, so it keeps
/// what it was given. `+` is copied as well: a path is not a form-encoded
/// query, and reading `+` as a space turns the name of `a+b.txt` into
/// `a b.txt`.
const hex_val_table: [256]u8 = blk: {
    var tbl: [256]u8 = @splat(0xff);
    for ('0'..'9' + 1) |c| tbl[c] = @intCast(c - '0');
    for ('a'..'f' + 1) |c| tbl[c] = @intCast(c - 'a' + 10);
    for ('A'..'F' + 1) |c| tbl[c] = @intCast(c - 'A' + 10);
    break :blk tbl;
};

pub fn percentDecode(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    const first = std.mem.indexOfScalar(u8, s, '%') orelse return s;
    var out: std.ArrayList(u8) = .empty;
    // Decoded output never exceeds `s.len`, so one reservation covers every append.
    try out.ensureTotalCapacity(arena, s.len);
    out.appendSliceAssumeCapacity(s[0..first]);
    const total = s.len;
    var i: usize = first;
    while (i < total) {
        if (s[i] == '%' and total - i > 2) {
            const hi = hex_val_table[s[i + 1]];
            const lo = hex_val_table[s[i + 2]];
            if ((hi | lo) != 0xff) {
                out.appendAssumeCapacity((hi << 4) | lo);
                i += 3;
                continue;
            }
            out.appendAssumeCapacity('%');
            i += 1;
            continue;
        }
        const next = std.mem.indexOfScalarPos(u8, s, i + 1, '%') orelse total;
        out.appendSliceAssumeCapacity(s[i..next]);
        i = next;
    }
    return out.items;
}

/// Text from outside the process, as an operator reads it on one line: at most
/// `max` bytes, every C0 control, DEL and C1 control written as `\xNN` so it
/// cannot end the line or move the cursor, every invisible and bidi control
/// written as `\uXXXX` (or `\UXXXXXXXX` above the BMP) so it cannot reorder or
/// hide what is around it, and
/// every byte that is not part of a valid UTF-8 sequence written as U+FFFD so
/// it does not reach the screen as mojibake.
///
/// The C1 range is escaped as well as C0 because UTF-8 spells it `C2 80..9F`,
/// which is above the `c < 0x20` test below, and a terminal acts on U+009B
/// (CSI) exactly as it does on ESC `[`. `terminalSafe` has always escaped
/// it for that reason; a value quoted through here reached the
/// same screen with the escape sequence intact.
///
/// What the value quotes is not this program's to choose: a config key is a
/// line a reviewed repository committed and a flag is whatever the caller
/// typed, so neither is guaranteed to be text. The other untrusted-byte paths
/// normalize in their own way, the request body by `writeJsonString` and an
/// error body by `terminalSafe`; this is the one every value
/// on its way to a diagnostic passes through: a tool name and detail, a config
/// key and path, a release tag and an asset name.
///
/// The result is a prefix of the escaped text, never cut inside a character or
/// inside an escape, and the budget bounds what comes out rather than what
/// goes in: a control character costs four bytes, so the same `max` holds fewer
/// of them.
pub fn safeText(arena: std.mem.Allocator, s: []const u8, max: usize) []const u8 {
    // Only the first `max` input bytes can reach the output: every output
    // byte costs at least one budget byte, so nothing past `max` is ever
    // quoted. Printable ASCII that fills `limit` is its own escaping: one
    // copy replaces the ArrayList setup and loop below (keeping a copy so
    // callers outliving the input's arena never alias freed memory).
    const limit = @min(s.len, max);
    const clean_prefix = firstNonPrintable(s, 0, limit);
    if (clean_prefix == limit) return arena.dupe(u8, s[0..limit]) catch return s[0..limit];
    var out: std.ArrayList(u8) = .empty;
    // Every byte that reaches the output costs at least one, so the input
    // length and the budget bound the result, and one reservation replaces the
    // walk up the growth ladder a diagnostic's worth of bytes otherwise takes.
    out.ensureTotalCapacityPrecise(arena, limit) catch {};
    var i: usize = 0;
    if (clean_prefix > 0) {
        out.appendSlice(arena, s[0..clean_prefix]) catch return out.items;
        i = clean_prefix;
    }
    while (i < limit) {
        const c = s[i];
        // The printable ASCII a diagnostic is mostly made of, and the only
        // ASCII that reaches either branch below. A run of them is copied whole,
        // the way `writeJsonString` copies one, rather than byte by byte.
        if (c >= 0x20 and c < 0x7f) {
            const room = max -| out.items.len;
            if (room == 0) break;
            const end = firstNonPrintable(s, i + 1, limit);
            const run_end = @min(end, i + room);
            out.appendSlice(arena, s[i..run_end]) catch break;
            // A run the budget cut short ends the value, exactly as the
            // byte-at-a-time budget test did.
            if (run_end < end) break;
            i = end;
            continue;
        }
        if (c < 0x20 or c == 0x7f) {
            if (out.items.len + 4 > max) break;
            out.appendSlice(arena, &.{ '\\', 'x', hex_digits[c >> 4], hex_digits[c & 0x0f] }) catch break;
            i += 1;
            continue;
        }
        const decoded = utf8DecodeAt(s, i) orelse {
            if (out.items.len + 3 > max) break;
            out.appendSlice(arena, "\u{fffd}") catch break;
            i += 1;
            continue;
        };
        const len = decoded.len;
        // A C1 control is a valid two-byte sequence, so it arrives here rather
        // than on the invalid-byte path above, and it is written as the escape
        // of the code point rather than of the two bytes UTF-8 spells it with.
        // The lead byte alone does not say C1: C2 80..9F is the range, and C2
        // A0..BF is U+00A0..U+00BF, which is text and passes through below.
        if (len == 2 and c == 0xc2 and s[i + 1] <= 0x9f) {
            if (out.items.len + 4 > max) break;
            out.appendSlice(arena, &.{ '\\', 'x', hex_digits[s[i + 1] >> 4], hex_digits[s[i + 1] & 0x0f] }) catch break;
            i += len;
            continue;
        }
        // The characters that reorder a line without a glyph of their own are
        // well-formed text, so the byte tests above hand them on, and a
        // diagnostic quoting one names a different thing than the value it
        // quotes. They are written as the code point they are, which is what
        // makes the difference visible: the reader sees the override that was
        // there rather than the file name it reversed.
        const cp = decoded.cp;
        if (isInvisibleFormat(cp)) {
            if (out.items.len + codepointEscapeBytes(cp) > max) break;
            appendCodepointEscape(&out, arena, cp) catch break;
            i += len;
            continue;
        }
        if (out.items.len + len > max) break;
        // Copy a run of ordinary multi-byte text whole, validating each
        // character once and keeping the per-character budget test, rather
        // than one append per character. The run stops where the next
        // character is ASCII (the run branch above copies it), invalid, a
        // C1 control, invisible, or past the budget; each of those is then
        // decided by its own branch on the next iteration, exactly as the
        // per-character append decided it here. Output is byte for byte
        // the per-character form: every character in the run passed the
        // same C1, invisible and budget tests, in the same order.
        var run_end = i + len;
        while (run_end < limit) {
            const rc = s[run_end];
            if (rc < 0x80) break;
            const rdecoded = utf8DecodeAt(s, run_end) orelse break;
            const rlen = rdecoded.len;
            if (rlen == 2 and rc == 0xc2 and s[run_end + 1] <= 0x9f) break;
            if (isInvisibleFormat(rdecoded.cp)) break;
            if (out.items.len + (run_end + rlen - i) > max) break;
            run_end += rlen;
        }
        out.appendSlice(arena, s[i..run_end]) catch break;
        i = run_end;
    }
    return out.items;
}

/// The longest `safeText` can be for a byte of input. A C0 control is one byte
/// and becomes four. The shortest code point `isInvisibleFormat` names is two
/// bytes and becomes six, which is three per input byte, and the widest is four
/// bytes and becomes the ten of `\UXXXXXXXX`, two and a half, both below the
/// four a control costs. A value a reader has
/// to be able to recognize in full (a path they will copy, a url they will
/// paste) is escaped under a budget no escaping can overrun, and this is the
/// multiplier that spells it. The quote budget the other callers pass is for a
/// value quoted inside a sentence, where a truncated tail is still a shorter
/// sentence rather than a path that no longer names anything.
pub const safe_text_widening: usize = 4;

/// `s` escaped whole, for a diagnostic a reader has to be able to use: a
/// directory to look in, a url to paste, a model id to retype. The budget is
/// `safe_text_widening` per input byte, so the escaping cannot be cut short
/// part way through a path.
pub fn safeTextAll(arena: std.mem.Allocator, s: []const u8) []const u8 {
    return safeText(arena, s, s.len *| safe_text_widening);
}
/// Streamed model text made safe to write to a terminal, or the text itself
/// when there is nothing in it to escape.
///
/// `safeText` escapes every C0 control, which is right for the one-line
/// diagnostics it serves and wrong here: an answer's newlines and tabs are
/// the answer. So the three controls an answer is made of — newline, tab
/// and carriage return — pass through, and every other byte a terminal acts
/// on is escaped the same way `safeText` escapes it: the remaining C0
/// controls and DEL as `\xNN` (ESC among them, which is what turns a
/// smuggled `\x1b]8;;…` hyperlink or CSI sequence back into visible text),
/// C1 controls as the code point they are, and the invisible-format code
/// points `isInvisibleFormat` names. Multi-byte text, emoji included, passes
/// byte for byte; an invalid byte becomes U+FFFD, as `safeText` writes it.
/// Nothing is dropped and nothing is reordered, so a reader can still copy
/// the answer off the screen — what was a control on the wire shows as its
/// escape rather than acting.
///
/// The whole text is returned unallocated when it is already safe, which is
/// the ordinary case: a streamed answer is budgeted in `AnswerWriter`'s
/// arena and allocating a second whole copy per chunk would double it.
pub fn terminalSafeAnswer(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    var needs: ?usize = null;
    var i: usize = 0;
    while (i < s.len) {
        i = firstNonAnswerSafe(s, i);
        if (i >= s.len) break;
        const c = s[i];
        if (c < 0x20 or c == 0x7f) {
            needs = i;
            break;
        }
        const decoded = utf8DecodeAt(s, i) orelse {
            needs = i;
            break;
        };
        const len = decoded.len;
        if (len == 2 and c == 0xc2 and s[i + 1] <= 0x9f) {
            needs = i;
            break;
        }
        const cp = decoded.cp;
        if (isInvisibleFormat(cp)) {
            needs = i;
            break;
        }
        i += len;
    }
    const start = needs orelse return s;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    // Reserve for the common case (mostly plain text with sparse escapes)
    // rather than 4x the whole chunk, while letting the list grow if heavily escaped.
    try out.ensureTotalCapacity(arena, s.len +| (s.len / 8) +| 64);
    try out.appendSlice(arena, s[0..start]);
    i = start;
    while (i < s.len) {
        const end = firstNonAnswerSafe(s, i);
        if (end > i) {
            try out.appendSlice(arena, s[i..end]);
            i = end;
            if (i >= s.len) break;
        }
        const c = s[i];
        if (c < 0x20 or c == 0x7f) {
            try out.appendSlice(arena, &.{ '\\', 'x', hex_digits[c >> 4], hex_digits[c & 0x0f] });
            i += 1;
            continue;
        }
        const decoded = utf8DecodeAt(s, i) orelse {
            try out.appendSlice(arena, "\u{fffd}");
            i += 1;
            continue;
        };
        const len = decoded.len;
        if (len == 2 and c == 0xc2 and s[i + 1] <= 0x9f) {
            try out.appendSlice(arena, &.{ '\\', 'x', hex_digits[s[i + 1] >> 4], hex_digits[s[i + 1] & 0x0f] });
            i += len;
            continue;
        }
        const cp = decoded.cp;
        if (isInvisibleFormat(cp)) {
            try appendCodepointEscape(&out, arena, cp);
            i += len;
            continue;
        }
        // Copy a run of ordinary multi-byte text whole, validating each
        // character once, rather than one append per character.
        var run_end = i + len;
        while (run_end < s.len) {
            const rc = s[run_end];
            if (rc < 0x80) break;
            const rdecoded = utf8DecodeAt(s, run_end) orelse break;
            const rcp = rdecoded.cp;
            const rlen = rdecoded.len;
            if (rlen == 2 and rc == 0xc2 and s[run_end + 1] <= 0x9f) break;
            if (isInvisibleFormat(rcp)) break;
            run_end += rlen;
        }
        try out.appendSlice(arena, s[i..run_end]);
        i = run_end;
    }
    return out.items;
}

/// Bytes a terminal acts on rather than prints: the C0 controls, DEL, the C1
/// range, which UTF-8 spells as C2 80..9F, the invisible and bidi characters,
/// and every byte that is not part of a valid UTF-8 sequence. A tool argument
/// is whatever the model decided to send, and the model decides that from files
/// in the tree, so a repository can put an escape sequence on the operator's
/// screen through the gutter line, and a provider can put a broken byte in an
/// error body. A diagnostic note replaces each control with a `.`, one byte for
/// one byte, so a two-byte C1 sequence becomes two dots; the model's own output
/// on stdout is left alone, because that is the answer the run was asked for.
/// An allocation that fails yields no text rather than the text unescaped,
/// which is the input this exists to remove.
///
/// A byte that is not text is shown as a dot rather than written through. The
/// body is the provider's own bytes, so a lone `0xff`, a continuation byte with
/// no lead, or the `\xe6\x97` half of a character the cap cut in two reach this
/// verbatim under a byte-at-a-time pass, and the terminal shows the run's
/// diagnostic as mojibake. `safeText` writes U+FFFD for the same bytes and
/// `writeJsonString` does the same in a request body; this keeps the
/// length the rest of the caller's assertions are written against, and a dot
/// is what this function already shows for a byte it cannot render. A whole
/// sequence is copied byte for byte, so the pass is a fixed point: what comes
/// out has no control and no invalid byte left in it for a second pass to find.
///
/// The invisible and bidi characters are the third kind of byte a terminal
/// acts on, and the only one no byte test can rule out: they are well-formed
/// UTF-8 with no control in them, and a body carrying one reads as a different
/// string than it is. `isInvisibleFormat` is the set, and the bytes go the
/// way a C1 control's do rather than being named, because this pass keeps the
/// length the caller's assertions are written against.
pub fn terminalSafe(arena: std.mem.Allocator, s: []const u8) []const u8 {
    // Clean text is its own escaping, so the common case copies nothing and
    // allocates nothing. A first bad byte, if any, is where the copy starts.
    var needs: ?usize = null;
    var i: usize = 0;
    while (i < s.len) {
        i = firstNonPrintable(s, i, s.len);
        if (i >= s.len) break;
        const c = s[i];
        if (c < 0x80) {
            needs = i;
            break;
        }
        const decoded = utf8DecodeAt(s, i) orelse {
            needs = i;
            break;
        };
        const len = decoded.len;
        // A C1 control is a valid two-byte sequence, so the byte test above
        // cannot see it, and the lead byte alone does not say C1: C2 80..9F
        // is the range, and C2 A0..BF is U+00A0..U+00BF, which is text.
        if (len == 2 and c == 0xc2 and s[i + 1] <= 0x9f) {
            needs = i;
            break;
        }
        const cp = decoded.cp;
        if (isInvisibleFormat(cp)) {
            needs = i;
            break;
        }
        i += len;
    }
    const start = needs orelse return s;
    const out = arena.alloc(u8, s.len) catch return s[0..0];
    @memcpy(out[0..start], s[0..start]);
    i = start;
    while (i < s.len) {
        const end = firstNonPrintable(s, i, s.len);
        if (end > i) {
            @memcpy(out[i..end], s[i..end]);
            i = end;
            if (i >= s.len) break;
        }
        const c = s[i];
        if (c < 0x80) {
            out[i] = '.';
            i += 1;
            continue;
        }
        const decoded = utf8DecodeAt(s, i) orelse {
            out[i] = '.';
            i += 1;
            continue;
        };
        const len = decoded.len;
        // A C1 control is a valid two-byte sequence, so the test above cannot
        // see it, and the lead byte alone does not say C1: C2 80..9F is the
        // range, and C2 A0..BF is U+00A0..U+00BF, which is text.
        if (len == 2 and c == 0xc2 and s[i + 1] <= 0x9f) {
            out[i] = '.';
            out[i + 1] = '.';
            i += len;
            continue;
        }
        // The invisible and bidi characters are valid sequences that a byte
        // test cannot rule out, and they reach a terminal as a different
        // string than the one that was quoted: an error body naming
        // `deploy/\u{202e}gnp.exe` reads as `deploy/exe.png`. A dot per byte is
        // what this function already writes for a byte it cannot render, and
        // one dot per byte is what keeps the fields lined up.
        const cp = decoded.cp;
        if (isInvisibleFormat(cp)) {
            @memset(out[i .. i + len], '.');
        } else {
            @memcpy(out[i .. i + len], s[i .. i + len]);
        }
        i += len;
    }
    return out;
}

test "streamed answer text is made terminal-safe without touching plain text" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    // Plain answer: returned as-is, no allocation, newlines/tabs/CR kept.
    const plain = "line one\n\tindented\r\n done \u{65e5}\u{1f600}";
    try std.testing.expectEqualStrings(plain, try terminalSafeAnswer(arena, plain));

    // ESC (hyperlink/CSI smuggle), BEL, DEL, a C1 control (NEL U+0085), a
    // bidi override, and an invalid byte all become visible escapes.
    const hostile = "a\x1b]8;;http://evil\x07b\x7fc\u{0085}\u{202e}\xffd";
    const shown = try terminalSafeAnswer(arena, hostile);
    try std.testing.expect(std.mem.indexOfScalar(u8, shown, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, shown, 0x07) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, shown, 0x7f) == null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "\\x1b]8;;http://evil\\x07b\\x7fc") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "\\x85") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "\\u202e") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "\u{fffd}d") != null);

    // A hostile head followed by a long printable run: the escaping pass's
    // run branch steps a word at a time over that run, so pin the whole
    // output byte for byte on a run longer than a word, with escapes and
    // invalid bytes after it. A word step that swallowed a special byte, or
    // stopped a word early, changes these bytes.
    const long_run = "0123456789abcdef0123456789ABCDEF\x07\xffend";
    const long_shown = try terminalSafeAnswer(arena, "\x1b" ++ long_run);
    try std.testing.expectEqualStrings("\\x1b" ++ long_run[0 .. long_run.len - 5] ++ "\\x07\u{fffd}end", long_shown);
    // A \n, \t or \r inside the long run after the hostile head: the word
    // step refuses any word holding one, and the byte step keeps it.
    const control_run = "0123456789abcdef\n\t0123456789\rXYZ\x7f!";
    const control_shown = try terminalSafeAnswer(arena, "\x1b" ++ control_run);
    try std.testing.expectEqualStrings("\\x1b" ++ control_run[0 .. control_run.len - 2] ++ "\\x7f!", control_shown);
}

test "a tool argument cannot repaint the operator's terminal" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // ESC, the C1 CSI (C2 9B), and BEL are all shown as dots; the rest of the
    // line, including a multibyte character, is untouched.
    const got = terminalSafe(arena, "ls\x1b[2Jrm -rf /\u{009b}31m\x07 caf\u{00e9}");
    try std.testing.expectEqualStrings("ls.[2Jrm -rf /..31m. caf\u{00e9}", got);
    try std.testing.expectEqualStrings("plain text", terminalSafe(arena, "plain text"));

    // Bytes that are not text are dots rather than written through, so an
    // error body the provider spelled with a broken sequence reaches the
    // screen as a mark and not as mojibake. Every one of these is a byte a
    // provider or a cap can really produce: a body that is not UTF-8 at all,
    // a continuation byte with no lead, the two-byte half of a character the
    // response cap cut, and the lone lead byte a body ends on.
    const cases = [_]struct { raw: []const u8, want: []const u8 }{
        .{ .raw = "\xff\xfe", .want = ".." },
        .{ .raw = "a\x80b", .want = "a.b" },
        .{ .raw = "\xe6\x97", .want = ".." },
        .{ .raw = "\xf0\x9f", .want = ".." },
        .{ .raw = "rate \xff limit", .want = "rate . limit" },
        // A whole character is copied, however wide, and the text around an
        // invalid byte is not moved: the pass is byte for byte.
        .{ .raw = "caf\u{00e9} \u{65e5}\u{8a00} \u{1f600}", .want = "caf\u{00e9} \u{65e5}\u{8a00} \u{1f600}" },
        // C2 A0 is U+00A0, which is text, where C2 9B is a control.
        .{ .raw = "\u{00a0}\u{009b}", .want = "\u{00a0}.." },
        // A bidi override is well-formed text with no control in it, and the
        // only way it changes what is on the screen: this name reads as
        // `deploy/exe.png` on a terminal that takes the override. Dots, one
        // per byte, because the pass is byte for byte.
        .{ .raw = "deploy/\u{202e}gnp.exe", .want = "deploy/...gnp.exe" },
        .{ .raw = "\u{200b}\u{200e}\u{2066}\u{feff}", .want = "............" },
        // U+200D is how an emoji sequence is spelled, and escaping or dotting
        // it would split one glyph into three.
        .{ .raw = "\u{1f469}\u{200d}\u{1f4bb}", .want = "\u{1f469}\u{200d}\u{1f4bb}" },
    };
    inline for (cases) |c| try std.testing.expectEqualStrings(c.want, terminalSafe(arena, c.raw));
}

// An error body the provider sent is quoted onto the operator's screen, and it
// reached this program over the network, so its bytes are the provider's to
// choose. `terminalSafe` is the whole of what stands between them and a
// terminal, and the provider picks a value the harness cannot guess: an
// escape sequence split across a read boundary, a CSI spelled as C2 9B, a
// lone 0xC2 followed by nothing. `std.testing.fuzz` runs this corpus on every
// `zig build test`, and through the fuzzer's mutations when the test binary is
// built in fuzz mode.
const terminal_corpus = [_][]const u8{
    "",
    "a",
    "plain text",
    " \x1b[2Jrm -rf /",
    "\x07\x08\x0a\x0d\x1b",
    "\x00",
    "\x1f\x7f",
    "\u{009b}31m",
    "\u{0080}\u{009f}\u{00a0}",
    "\xc2",
    "\xc2\x9b",
    "\xc2\x9f",
    "\xc2\xa0",
    "caf\u{00e9} \u{65e5}\u{8a00} \u{1f600}",
    "deploy/\u{202e}gnp.exe",
    "\u{200b}\u{200c}\u{200e}\u{200f}\u{202a}\u{2066}\u{feff}\u{00ad}",
    "\u{1f469}\u{200d}\u{1f4bb}",
    "\xe6\x97",
    "\xf0\x9f",
    "\xed\xa0\x80",
    "\xff\xfe",
    "{\"error\":{\"message\":\"rate limit\"}}",
    "<html>\n<head><title>502</title></head>\n</html>",
    repeat(20, "\x1b[31m"),
    repeat(20, "\u{009b}"),
    repeat(8, "mixed \xff caf\u{00e9} \u{009b} \n text"),
};

test "a fuzzed error body leaves nothing a terminal acts on" {
    try std.testing.fuzz({}, fuzzTerminalSafe, .{ .corpus = &terminal_corpus });
}

fn fuzzTerminalSafe(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var raw: [4 * 1024]u8 = undefined;
    const text: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];

    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const safe = terminalSafe(state.allocator(), text);

    // The escaper replaces bytes rather than dropping them, so a diagnostic
    // still lines its fields up no matter what the body held.
    try std.testing.expectEqual(text.len, safe.len);

    var i: usize = 0;
    while (i < safe.len) {
        const c = safe[i];
        try std.testing.expect(c >= 0x20 and c != 0x7f);
        if (c < 0x80) {
            i += 1;
            continue;
        }
        // Every byte above ASCII left in the result is the whole of a valid
        // sequence, and none of it is a C1 control or an invisible one, so a
        // body the provider spelled with a broken sequence has no mojibake on
        // the screen and none of it can reorder what is around it.
        const len = utf8SequenceLen(safe, i);
        try std.testing.expect(len > 0);
        try std.testing.expect(!(len == 2 and c == 0xc2 and safe[i + 1] <= 0x9f));
        try std.testing.expect(!isInvisibleFormat(std.unicode.utf8Decode(safe[i..][0..len]) catch unreachable));
        i += len;
    }

    // A byte that was already text is left exactly as it was, so the provider
    // cannot have text rewritten around a sequence it wanted hidden. A byte
    // that was not text is the one thing this pass does replace, and it is
    // replaced by a dot rather than dropped, so the fields still line up.
    i = 0;
    while (i < text.len) {
        const c = text[i];
        if (c < 0x80) {
            if (c >= 0x20 and c != 0x7f) try std.testing.expectEqual(c, safe[i]);
            i += 1;
            continue;
        }
        const len = utf8SequenceLen(text, i);
        if (len == 0) {
            try std.testing.expectEqual('.', safe[i]);
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(text[i..][0..len]) catch unreachable;
        if ((len == 2 and c == 0xc2 and text[i + 1] <= 0x9f) or isInvisibleFormat(cp)) {
            var want: [utf8_max_sequence_bytes]u8 = undefined;
            @memset(want[0..len], '.');
            try std.testing.expectEqualStrings(want[0..len], safe[i..][0..len]);
            i += len;
            continue;
        }
        try std.testing.expectEqualStrings(text[i..][0..len], safe[i..][0..len]);
        i += len;
    }

    // The result is its own fixed point: a second pass has nothing left to
    // replace, so a value printed twice reads the same both times.
    const again = terminalSafe(state.allocator(), safe);
    try std.testing.expectEqualStrings(safe, again);
}

test "a capped tool result says how much was dropped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const whole = try toolResult(arena, "one line");
    try std.testing.expectEqualStrings("one line", whole);

    const big = repeat((max_tool_output + 500), "x");
    const cut = try toolResult(arena, big);
    try std.testing.expect(std.mem.startsWith(u8, cut, repeat(max_tool_output, "x")));
    try std.testing.expect(std.mem.endsWith(u8, cut, "truncated at 24576 of 25076 bytes]"));
}

test "the note an MCP result carries is this one, and it survives its own cut" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // the MCP module builds a result under the same cap with the same note rather than
    // a second format string beside this one, so a change to either moves both
    // paths. The room the note is held back from is what keeps the note intact
    // when the text beside it was cut first, which is the order `mcp` uses and
    // the order `toolResult` does not, so the note is checked both ways here.
    const big = repeat((max_tool_output + 500), "y");
    const note = "... [tool output truncated at 24576 of 25076 bytes]";
    const capped = try truncationNote(arena, clamp(big, max_tool_output - truncation_note_room), max_tool_output, big.len);
    try std.testing.expect(std.mem.startsWith(u8, capped, repeat((max_tool_output - truncation_note_room), "y")));
    try std.testing.expect(std.mem.endsWith(u8, capped, note));
    // The path `toolResult` takes: the text clamped to the cap, then the note
    // appended past it, so the two spellings are read off the same two results.
    const whole = try toolResult(arena, big);
    try std.testing.expect(std.mem.endsWith(u8, whole, note));
}

test "a cut inside a character still names the cap it was cut at" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Filler to put a three-byte character across the cap, so the cut has to
    // back up past it and the kept length is below the cap it applied.
    var raw: [max_tool_output + 8]u8 = undefined;
    @memset(raw[0 .. max_tool_output - 1], 'x');
    @memcpy(raw[max_tool_output - 1 ..][0..3], "\u{20ac}");
    raw[max_tool_output + 2] = 'z';

    const cut = try toolResult(arena, &raw);
    try std.testing.expectEqual(max_tool_output - 1, clamp(&raw, max_tool_output).len);
    const marker = try arena.print(
        "\n... [tool output truncated at {d} of {d} bytes]",
        .{ max_tool_output, raw.len },
    );
    try std.testing.expect(std.mem.endsWith(u8, cut, marker));
    // What the result itself kept, read off the result rather than off a
    // second call to `clamp`: the marker is formatted from the cap and the
    // input length, never from the slice, so a cut that kept too much or too
    // little leaves both assertions above saying the same thing.
    const kept = cut[0 .. cut.len - marker.len];
    try std.testing.expectEqual(max_tool_output - 1, kept.len);
    try std.testing.expect(std.mem.startsWith(u8, kept, repeat((max_tool_output - 1), "x")));
    // The euro sign straddles the cap, so the kept bytes stop before its lead
    // byte and the `z` behind it is dropped with the rest.
    try std.testing.expect(std.unicode.utf8ValidateSlice(kept));
    try std.testing.expect(std.mem.indexOfScalar(u8, cut, 'z') == null);
}

test "toolResultHeadTail preserves head and tail under max_tool_output with UTF-8 safety" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Short input passes through zero-copy.
    const short = "hello world";
    const same = try toolResultHeadTail(arena, short);
    try std.testing.expectEqual(short.ptr, same.ptr);

    // Long ASCII input keeps head, omission marker, and tail, total <= max_tool_output.
    const head_tag = "HEAD_START:";
    const tail_tag = ":TAIL_END";
    var big = try arena.alloc(u8, max_tool_output + 10_000);
    @memset(big, 'm');
    @memcpy(big[0..head_tag.len], head_tag);
    @memcpy(big[big.len - tail_tag.len ..], tail_tag);
    const ht = try toolResultHeadTail(arena, big);
    try std.testing.expect(ht.len <= max_tool_output);
    try std.testing.expect(std.mem.startsWith(u8, ht, head_tag));
    try std.testing.expect(std.mem.endsWith(u8, ht, tail_tag));
    try std.testing.expect(std.mem.indexOf(u8, ht, "bytes omitted] ...") != null);

    // Multi-byte UTF-8 straddling both head and tail cuts remains valid UTF-8.
    const utf8_big = repeat((max_tool_output / 3) + 2000, "\u{20ac}");
    const utf8_ht = try toolResultHeadTail(arena, utf8_big);
    try std.testing.expect(utf8_ht.len <= max_tool_output);
    try std.testing.expect(std.unicode.utf8ValidateSlice(utf8_ht));
    try std.testing.expect(std.mem.indexOf(u8, utf8_ht, "bytes omitted] ...") != null);
}

test "a result that failed is named whatever shape its failure took" {
    // A call an operator cannot tell from one that worked is a blind spot:
    // everything these spellings say lives in the conversation, which goes to
    // the provider and nowhere an operator reads. Each spelling below is one
    // this module produces, and a result the tools wrote is not one of them.
    try std.testing.expect(resultFailed("error: missing path"));
    try std.testing.expect(resultFailed("refused: path 'x' is outside the sandbox writable roots"));
    // The two shapes the tool module's capture writes a child's status in: beside the
    // output a failing child produced, and on its own when it printed nothing.
    // Which one is written depends on whether the child printed anything, and
    // the second is written for a clean exit too, which is what the case below
    // that is not a failure exists for.
    try std.testing.expect(resultFailed("(exit: 7)"));
    try std.testing.expect(resultFailed("(no output, exited 7)"));
    try std.testing.expect(resultFailed("(no output, signalled 9)"));
    try std.testing.expect(resultFailed("(the MCP server marked this result an error)\ntext"));

    // The ordinary results: a tool that found something, one that found
    // nothing, one whose own answer carries an exit note as data rather than at
    // the front of the result, and the empty one a tool that ran no bytes.
    try std.testing.expect(!resultFailed(""));
    try std.testing.expect(!resultFailed("no matches found"));
    // A child that ran and printed nothing and exited cleanly is the case the
    // exit status inside the note has to be read for: the note is written for
    // it exactly as it is written for a failure.
    try std.testing.expect(!resultFailed("(no output, exited 0)"));
    try std.testing.expect(!resultFailed("the exit note is data here:\n(exit: 0)"));
    try std.testing.expect(!resultFailed("src/main.zig\n"));
}

// The whole-value form is what every diagnostic quoting a path, a model id or a
// variable's value now uses, so what it guarantees is pinned here: the escaping
// is complete (nothing past the input is invented, nothing in it is dropped) and
// nothing a terminal acts on survives. The budget is what makes completeness
// possible, so the two are asserted against the same input rather than
// separately.

// What `safeTextAll` quoted, read back: a `\xNN` escape is the byte it names, a
// `\uXXXX` escape is the code point it names, a `\UXXXXXXXX` escape is the
// astral one it names, and every other byte is the byte it was. The escaper
// never writes a bare backslash, because `\` is printable ASCII and is copied
// rather than escaped, so the forms do not collide.
fn unescapeSafeText(gpa: std.mem.Allocator, quoted: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < quoted.len) {
        if (quoted[i] == '\\' and i + 3 < quoted.len and quoted[i + 1] == 'x') {
            const hi = std.fmt.charToDigit(quoted[i + 2], 16) catch return error.MalformedEscape;
            const lo = std.fmt.charToDigit(quoted[i + 3], 16) catch return error.MalformedEscape;
            try out.append(gpa, hi * 16 + lo);
            i += 4;
            continue;
        }
        if (quoted[i] == '\\' and i + 5 < quoted.len and quoted[i + 1] == 'u') {
            var cp: u21 = 0;
            for (quoted[i + 2 ..][0..4]) |d| {
                cp = cp * 16 + (std.fmt.charToDigit(d, 16) catch return error.MalformedEscape);
            }
            var buf: [4]u8 = undefined;
            // A surrogate half (`\ud800`..`\udfff`) is four hex digits, so it
            // parses above and is no character: `utf8Encode` refuses it, and
            // so does this reader — the same refusal the `\x` arm gives a
            // non-hex digit, rather than an unreachable that fires on input
            // this function is only ever handed by a test round-trip that
            // could spell one.
            const n = std.unicode.utf8Encode(cp, &buf) catch return error.MalformedEscape;
            try out.appendSlice(gpa, buf[0..n]);
            i += 6;
            continue;
        }
        if (quoted[i] == '\\' and i + 9 < quoted.len and quoted[i + 1] == 'U') {
            var wide: u64 = 0;
            for (quoted[i + 2 ..][0..8]) |d| {
                wide = wide * 16 + (std.fmt.charToDigit(d, 16) catch return error.MalformedEscape);
            }
            const astral: u21 = std.math.cast(u21, wide) orelse return error.MalformedEscape;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(astral, &buf) catch return error.MalformedEscape;
            try out.appendSlice(gpa, buf[0..n]);
            i += 10;
            continue;
        }
        try out.append(gpa, quoted[i]);
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

// The value the escaper was given, written out the way its own documentation
// says it reads: whole characters keep their bytes and a byte that begins none
// is U+FFFD. A quoted value that decodes to this is one that dropped nothing
// and invented nothing. An invisible or bidi character decodes back to the
// code point it was written from, so it is the same reference for the two
// escapers even though only one of them spells it as an escape.
fn safeTextInputAsQuoted(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < raw.len) {
        const len = std.unicode.utf8ByteSequenceLength(raw[i]) catch {
            try out.appendSlice(gpa, "\u{fffd}");
            i += 1;
            continue;
        };
        const end = i + len;
        if (end > raw.len or !std.unicode.utf8ValidateSlice(raw[i..end])) {
            try out.appendSlice(gpa, "\u{fffd}");
            i += 1;
            continue;
        }
        try out.appendSlice(gpa, raw[i..end]);
        i = end;
    }
    return out.toOwnedSlice(gpa);
}

test "a value quoted whole is escaped whole, and nothing in it is a control" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][]const u8{
        "",
        "/home/me/.microagent/sessions",
        "/home/me\x1b[2J",
        "/home/\x9b31m/sessions",
        "/home/me/\xff\xfe",
        "/home/me/\u{00e5}\u{4e2d}\u{6587}/sessions",
        "model-with-a-\u{1f600}-in-it",
        "\x00\x01\x02\x7f",
        "a back\\slash and an \x01 escape",
        "deploy/\u{202e}gnp.exe",
        "\u{200b}\u{200e}\u{202a}hidden\u{202c}\u{2066}isolate",
    };
    inline for (cases) |raw| {
        const quoted = safeTextAll(arena, raw);
        // Every character that reaches a terminal through this value is
        // printable ASCII, a whole character that neither acts on the terminal
        // nor reorders it, or U+FFFD: the C0 controls, DEL, the C1 range and
        // the invisible and bidi characters are all written as escapes, and a
        // byte that is not text is U+FFFD. The C1 range and the invisible
        // characters are checked as characters rather than bytes, because UTF-8
        // spells them `C2 80..9F` and `E2 80..8F` and every one of those bytes
        // passes a per-byte test.
        var i: usize = 0;
        while (i < quoted.len) {
            const len = std.unicode.utf8ByteSequenceLength(quoted[i]) catch unreachable;
            const cp = std.unicode.utf8Decode(quoted[i..][0..len]) catch unreachable;
            const control = cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f);
            try std.testing.expect(!control);
            try std.testing.expect(!isInvisibleFormat(cp));
            i += len;
        }
        // Whole: the budget is four bytes per input byte and no escape is
        // longer than that, so nothing was cut, and unquoting what came out
        // gives back the value that went in, with every byte that is not text
        // as the U+FFFD it was quoted for.
        try std.testing.expect(quoted.len <= raw.len *| safe_text_widening);
        const back = try unescapeSafeText(gpa, quoted);
        defer gpa.free(back);
        const want = try safeTextInputAsQuoted(gpa, raw);
        defer gpa.free(want);
        try std.testing.expectEqualStrings(want, back);
    }
    // The two forms differ exactly where the escaping does, so a test that
    // pins one does not silently pass on the other.
    try std.testing.expectEqualStrings("/home/me/.microagent/sessions", safeTextAll(arena, "/home/me/.microagent/sessions"));
    try std.testing.expectEqualStrings("/home/me\\x1b[2J", safeTextAll(arena, "/home/me\x1b[2J"));
}

// The escaper decides per byte between three outcomes, and the table it reads
// is the decision. Every one of the 256 values is pinned to the rule the table
// claims to encode, because a byte on the wrong side of it is either escaped
// as text or dropped from the request body, and neither shows up in the round
// trip the other tests assert.
test "the literal-byte table is the escape and ASCII rules it replaces" {
    for (0..256) |n| {
        const c: u8 = @intCast(n);
        const escaped = c < 0x20 or c == '"' or c == '\\';
        // Above ASCII a byte is never copied without the UTF-8 check, and
        // below it a byte is copied when nothing else sends it elsewhere.
        const needs_check = c >= 0x80;
        try std.testing.expectEqual(!escaped and !needs_check, json_literal_byte[c]);
        // The escaper does not read the table: it asks the rule. Two spellings
        // of one decision drift apart the moment one of them is edited, and the
        // bytes that go wrong are a request body, so the rule is held to the
        // table here rather than restated beside it.
        try std.testing.expectEqual(escaped, jsonNeedsEscape(c));
    }
}

test "JSON buffers release their allocation when any write fails" {
    const Check = struct {
        fn run(gpa: std.mem.Allocator, capacity: usize) !void {
            var buf = JsonBuf.initCapacity(gpa, capacity);
            defer buf.deinit();
            writeJsonString(buf.writer(), "before") catch return error.OutOfMemory;
            writeJsonString(buf.writer(), repeat(4096, "x")) catch return error.OutOfMemory;
            writeJsonString(buf.writer(), repeat(16384, "y")) catch return error.OutOfMemory;
            try std.testing.expect(buf.items().len > 20_000);
        }
    };
    for ([_]usize{ 0, 8 }) |capacity| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{capacity});
    }
}

test "json string escaping" {
    var buf = JsonBuf.init(std.testing.allocator);
    try writeJsonString(buf.writer(), "a\"b\\c\nd\t\u{7}");
    defer buf.deinit();
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\t\\u0007\"", buf.items());
}

// Escaping copies unescaped runs in bulk, so every byte has to survive that
// path: a byte that is neither escaped nor copied comes back short. The
// range is the ASCII one, which is what the escaper is responsible for; bytes
// above it are passed through as written, and a lone one is not valid JSON.
test "every ASCII byte survives escaping" {
    var all: [128]u8 = undefined;
    for (&all, 0..) |*c, i| c.* = @intCast(i);

    var buf = JsonBuf.init(std.testing.allocator);
    defer buf.deinit();
    try writeJsonString(buf.writer(), &all);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buf.items(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualSlices(u8, &all, parsed.value.string);
}

// The word-at-a-time skip must refuse a word holding a special byte at any lane, and accept one
// that holds none, so each special sits at every offset of a string longer than three words. The
// reference is std's own escaper, which spells these bytes the same way.
test "a special byte at any offset escapes the way std.json escapes it" {
    const specials = [_]u8{ 0x00, 0x08, 0x1f, 0x20, '"', '\\', '/', 0x7e, 0x7f };
    var text: [40]u8 = undefined;
    for (specials) |special| {
        for (0..text.len) |at| {
            @memset(&text, 'a');
            text[at] = special;

            var ours = JsonBuf.init(std.testing.allocator);
            defer ours.deinit();
            try writeJsonString(ours.writer(), &text);

            var reference: Io.Writer.Allocating = .init(std.testing.allocator);
            defer reference.deinit();
            try std.json.Stringify.value(@as([]const u8, &text), .{}, &reference.writer);

            std.testing.expectEqualStrings(reference.written(), ours.items()) catch |err| {
                std.debug.print("byte {x:0>2} at offset {d}\n", .{ special, at });
                return err;
            };
        }
    }
}

// `allLiteral` is the word-at-a-time predicate itself, so it is held to the
// scalar rule it replaces byte by byte and lane by lane: a word is accepted
// only when every one of its eight bytes would be copied as it is, and one
// special byte at any lane refuses the whole word. The escaper test above
// puts only bytes below 0x80 at each offset; a byte at or above it is the
// one refusal that comes from the `| word` term joining the three SWAR
// tests, and dropping that term would copy a non-ASCII byte into the
// request body without the UTF-8 check `writeJsonString` owes it.
test "the word predicate agrees with the scalar rule at every lane" {
    try std.testing.expect(allLiteral(lane_ones * 'a'));
    for (0..8) |lane| {
        const shift: u6 = @intCast(lane * 8);
        // A high byte in one lane of an otherwise literal word is refused.
        for ([_]u8{ 0x80, 0xc3, 0xff }) |high| {
            var word = lane_ones * 'a';
            word &= ~(@as(u64, 0xff) << shift);
            word |= @as(u64, high) << shift;
            try std.testing.expect(!allLiteral(word));
        }
        // Every byte value in one lane, the other seven literal: accepted
        // exactly when the scalar table copies that byte as it is.
        for (0..256) |n| {
            const c: u8 = @intCast(n);
            var word = lane_ones * 'a';
            word &= ~(@as(u64, 0xff) << shift);
            word |= @as(u64, c) << shift;
            try std.testing.expectEqual(json_literal_byte[c], allLiteral(word));
        }
    }
}

// `allPrintable` is the same word-at-a-time shape with the quote and backslash
// refusals dropped, and both callers lean on the difference: `safeText` and
// `terminalSafeAnswer` quote a quote or a backslash as text, so a word holding
// one has to pass here while `allLiteral` refuses it. Held to the scalar
// printable rule at every lane and every byte value, the way `allLiteral` is
// held to its table above, so a changed constant in the one helper fails here
// rather than letting one caller quote a control as clean.
test "the printable word predicate agrees with the scalar rule at every lane" {
    try std.testing.expect(allPrintable(lane_ones * 'a'));
    try std.testing.expect(allPrintable(lane_ones * '"'));
    try std.testing.expect(allPrintable(lane_ones * '\\'));
    for (0..8) |lane| {
        const shift: u6 = @intCast(lane * 8);
        for (0..256) |n| {
            const c: u8 = @intCast(n);
            var word = lane_ones * 'a';
            word &= ~(@as(u64, 0xff) << shift);
            word |= @as(u64, c) << shift;
            try std.testing.expectEqual(c >= 0x20 and c < 0x7f, allPrintable(word));
        }
    }
}

// The tests above vary one lane against an all-'a' word, so every other lane
// is one known-good byte and no subtraction borrow can arrive from a
// neighbour. The SWAR terms subtract a whole word at once (`word -% lane_ones
// * 0x20` and the `-% lane_ones` equality terms), where a lane below the
// constant borrows from the next lane up; a borrow a neighbouring special
// sets up or absorbs is the case a one-lane test cannot reach, and it is what
// the `& ~word` masks and the `| word` term exist to contain. Held here
// against the scalar rules with two varying lanes at every lane pair (including
// the top lane, where a borrow out of the word is dropped) and with
// deterministic pseudo-random words, so a change that lets a borrow set or
// clear a neighbour's high bit fails here rather than quoting a control as
// clean or refusing a clean word.
test "the word predicates agree with the scalar rules when a borrow crosses lanes" {
    // Every byte that sits on a boundary of either rule, plus the values a
    // borrow is made of (a lane at zero or one underflows any constant).
    const interesting = [_]u8{ 0x00, 0x01, 0x02, 0x1f, 0x20, 0x21, 0x22, 0x5c, 0x61, 0x7e, 0x7f, 0x80, 0x81, 0xff };
    for (0..7) |lane| {
        const shift: u6 = @intCast(lane * 8);
        const next: u6 = @intCast((lane + 1) * 8);
        for (interesting) |lo| {
            for (interesting) |hi| {
                var word = lane_ones * 'a';
                word &= ~(@as(u64, 0xff) << shift);
                word &= ~(@as(u64, 0xff) << next);
                word |= @as(u64, lo) << shift;
                word |= @as(u64, hi) << next;
                var lit = true;
                var printable = true;
                for (0..8) |k| {
                    const b: u8 = @intCast((word >> @intCast(k * 8)) & 0xff);
                    lit = lit and json_literal_byte[b];
                    printable = printable and b >= 0x20 and b < 0x7f;
                }
                try std.testing.expectEqual(lit, allLiteral(word));
                try std.testing.expectEqual(printable, allPrintable(word));
            }
        }
    }
    // Untried combinations no hand-picked list names: a fixed-seed xorshift
    // word at a time, each lane still judged by the scalar rule it replaces.
    var state: u64 = 0x9e37_79b9_7f4a_7c15;
    for (0..4096) |_| {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        var lit = true;
        var printable = true;
        for (0..8) |k| {
            const b: u8 = @intCast((state >> @intCast(k * 8)) & 0xff);
            lit = lit and json_literal_byte[b];
            printable = printable and b >= 0x20 and b < 0x7f;
        }
        try std.testing.expectEqual(lit, allLiteral(state));
        try std.testing.expectEqual(printable, allPrintable(state));
    }
}

// The predicates above are held to their scalar rules as values, but a
// caller can still step a word it must not, or stop a word short where the
// short tail belongs to the byte loop: a word step that runs one lane too
// far copies the special byte it swallowed, and one that stops one lane
// early leaves a printable byte to a tail that may never reach it. Held
// here at every offset of a string longer than three words and in a short
// tail after a long run, against scalar twins that spell each escaper's
// rule a byte at a time, so the word step and its byte tail are one
// decision rather than a predicate proved beside the loops that use it.
test "every lane reaches the scalar answer at every offset, short tail included" {
    const specials = [_]u8{ 0x00, 0x1f, 0x20, 0x7e, 0x7f, '"', '\\', 0x80, 0xff };
    const spans = [_]usize{ 0, 1, 7, 8, 9, 15, 16, 17, 23, 24, 25 };
    for (spans) |span| {
        for (specials) |special| {
            for (0..span) |at| {
                var text: [25]u8 = undefined;
                @memset(&text, 'a');
                text[at] = special;
                const input = text[0..span];
                // writeJsonString: a literal byte is copied, an escaped byte
                // is spelled, and a byte above ASCII goes through the UTF-8
                // check, so a lone high byte in a run of 'a' is a replacement.
                {
                    var buf = JsonBuf.init(std.testing.allocator);
                    defer buf.deinit();
                    try writeJsonString(buf.writer(), input);
                    var want: std.ArrayList(u8) = .empty;
                    defer want.deinit(std.testing.allocator);
                    try want.append(std.testing.allocator, '"');
                    for (input) |c| {
                        if (json_literal_byte[c]) {
                            try want.append(std.testing.allocator, c);
                        } else if (jsonNeedsEscape(c)) {
                            switch (c) {
                                '"' => try want.appendSlice(std.testing.allocator, "\\\""),
                                '\\' => try want.appendSlice(std.testing.allocator, "\\\\"),
                                '\n' => try want.appendSlice(std.testing.allocator, "\\n"),
                                '\r' => try want.appendSlice(std.testing.allocator, "\\r"),
                                '\t' => try want.appendSlice(std.testing.allocator, "\\t"),
                                0x08 => try want.appendSlice(std.testing.allocator, "\\b"),
                                0x0c => try want.appendSlice(std.testing.allocator, "\\f"),
                                else => {
                                    try want.appendSlice(std.testing.allocator, "\\u00");
                                    try want.append(std.testing.allocator, hex_digits[c >> 4]);
                                    try want.append(std.testing.allocator, hex_digits[c & 0x0f]);
                                },
                            }
                        } else {
                            try want.appendSlice(std.testing.allocator, "\u{fffd}");
                        }
                    }
                    try want.append(std.testing.allocator, '"');
                    std.testing.expectEqualStrings(want.items, buf.items()) catch |err| {
                        std.debug.print("writeJsonString span {d} byte {x:0>2} at {d}\n", .{ span, special, at });
                        return err;
                    };
                }
                // terminalSafeAnswer: printable ASCII and \n, \t, \r pass,
                // every other ASCII control is a \xNN escape, and a lone high
                // byte is a replacement.
                {
                    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
                    defer state.deinit();
                    const arena = state.allocator();
                    const got = try terminalSafeAnswer(arena, input);
                    var want: std.ArrayList(u8) = .empty;
                    defer want.deinit(std.testing.allocator);
                    for (input) |c| {
                        if ((c >= 0x20 and c < 0x7f) or c == '\n' or c == '\t' or c == '\r') {
                            try want.append(std.testing.allocator, c);
                        } else if (c < 0x80) {
                            try want.appendSlice(std.testing.allocator, &.{ '\\', 'x', hex_digits[c >> 4], hex_digits[c & 0x0f] });
                        } else {
                            try want.appendSlice(std.testing.allocator, "\u{fffd}");
                        }
                    }
                    std.testing.expectEqualStrings(want.items, got) catch |err| {
                        std.debug.print("terminalSafeAnswer span {d} byte {x:0>2} at {d}\n", .{ span, special, at });
                        return err;
                    };
                }
                // terminalSafe: printable ASCII passes, every other ASCII
                // byte is a dot, and a lone high byte is a dot.
                {
                    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
                    defer state.deinit();
                    const arena = state.allocator();
                    const got = terminalSafe(arena, input);
                    var want: std.ArrayList(u8) = .empty;
                    defer want.deinit(std.testing.allocator);
                    for (input) |c| {
                        try want.append(std.testing.allocator, if (c >= 0x20 and c < 0x7f) c else '.');
                    }
                    std.testing.expectEqualStrings(want.items, got) catch |err| {
                        std.debug.print("terminalSafe span {d} byte {x:0>2} at {d}\n", .{ span, special, at });
                        return err;
                    };
                }
                // safeText, quoted whole: printable ASCII passes, a C0
                // control or DEL is a \xNN escape, and a lone high byte is a
                // replacement. Quoted whole, so no budget cut decides it.
                {
                    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
                    defer state.deinit();
                    const arena = state.allocator();
                    const got = safeTextAll(arena, input);
                    var want: std.ArrayList(u8) = .empty;
                    defer want.deinit(std.testing.allocator);
                    for (input) |c| {
                        if (c >= 0x20 and c < 0x7f) {
                            try want.append(std.testing.allocator, c);
                        } else if (c < 0x80) {
                            try want.appendSlice(std.testing.allocator, &.{ '\\', 'x', hex_digits[c >> 4], hex_digits[c & 0x0f] });
                        } else {
                            try want.appendSlice(std.testing.allocator, "\u{fffd}");
                        }
                    }
                    std.testing.expectEqualStrings(want.items, got) catch |err| {
                        std.debug.print("safeTextAll span {d} byte {x:0>2} at {d}\n", .{ span, special, at });
                        return err;
                    };
                }
            }
        }
    }
}

// The caller tests above put one special byte in a clean run, so a refused
// word is retried byte by byte from a word holding a single refusal. Two
// specials in one word are the case the word predicates' borrow test proves
// only as a value: a caller that steps over the first special, or that
// leaves the second to the wrong tail, still passes every one-special case
// above. Held here byte for byte against the same scalar twins, with two
// specials sharing a word across every lane pair and in a short tail.
test "two specials in one word each reach the scalar answer" {
    const specials = [_]u8{ 0x00, 0x1f, 0x7f, '"', '\\', 0x80, 0xff };
    const spans = [_]usize{ 9, 16, 17 };
    for (spans) |span| {
        for (specials) |first| {
            for (specials) |second| {
                for (0..8) |lane| {
                    const at = lane;
                    // The pair shares the word at `at`; `second` sits in the
                    // next lane, the neighbour a subtraction borrow reaches.
                    const next = lane + 1;
                    if (next >= span) continue;
                    var text: [17]u8 = undefined;
                    @memset(&text, 'a');
                    text[at] = first;
                    text[next] = second;
                    const input = text[0..span];
                    {
                        var buf = JsonBuf.init(std.testing.allocator);
                        defer buf.deinit();
                        try writeJsonString(buf.writer(), input);
                        var want: std.ArrayList(u8) = .empty;
                        defer want.deinit(std.testing.allocator);
                        try want.append(std.testing.allocator, '"');
                        for (input) |c| {
                            if (json_literal_byte[c]) {
                                try want.append(std.testing.allocator, c);
                            } else if (jsonNeedsEscape(c)) {
                                switch (c) {
                                    '"' => try want.appendSlice(std.testing.allocator, "\\\""),
                                    '\\' => try want.appendSlice(std.testing.allocator, "\\\\"),
                                    else => {
                                        try want.appendSlice(std.testing.allocator, "\\u00");
                                        try want.append(std.testing.allocator, hex_digits[c >> 4]);
                                        try want.append(std.testing.allocator, hex_digits[c & 0x0f]);
                                    },
                                }
                            } else {
                                try want.appendSlice(std.testing.allocator, "\u{fffd}");
                            }
                        }
                        try want.append(std.testing.allocator, '"');
                        std.testing.expectEqualStrings(want.items, buf.items()) catch |err| {
                            std.debug.print("writeJsonString span {d} bytes {x:0>2},{x:0>2} at {d}\n", .{ span, first, second, at });
                            return err;
                        };
                    }
                    {
                        var state = std.heap.ArenaAllocator.init(std.testing.allocator);
                        defer state.deinit();
                        const arena = state.allocator();
                        const got = try terminalSafeAnswer(arena, input);
                        var want: std.ArrayList(u8) = .empty;
                        defer want.deinit(std.testing.allocator);
                        for (input) |c| {
                            if ((c >= 0x20 and c < 0x7f) or c == '\n' or c == '\t' or c == '\r') {
                                try want.append(std.testing.allocator, c);
                            } else if (c < 0x80) {
                                try want.appendSlice(std.testing.allocator, &.{ '\\', 'x', hex_digits[c >> 4], hex_digits[c & 0x0f] });
                            } else {
                                try want.appendSlice(std.testing.allocator, "\u{fffd}");
                            }
                        }
                        std.testing.expectEqualStrings(want.items, got) catch |err| {
                            std.debug.print("terminalSafeAnswer span {d} bytes {x:0>2},{x:0>2} at {d}\n", .{ span, first, second, at });
                            return err;
                        };
                    }
                    {
                        var state = std.heap.ArenaAllocator.init(std.testing.allocator);
                        defer state.deinit();
                        const arena = state.allocator();
                        const got = terminalSafe(arena, input);
                        var want: std.ArrayList(u8) = .empty;
                        defer want.deinit(std.testing.allocator);
                        for (input) |c| {
                            try want.append(std.testing.allocator, if (c >= 0x20 and c < 0x7f) c else '.');
                        }
                        std.testing.expectEqualStrings(want.items, got) catch |err| {
                            std.debug.print("terminalSafe span {d} bytes {x:0>2},{x:0>2} at {d}\n", .{ span, first, second, at });
                            return err;
                        };
                    }
                    {
                        var state = std.heap.ArenaAllocator.init(std.testing.allocator);
                        defer state.deinit();
                        const arena = state.allocator();
                        const got = safeTextAll(arena, input);
                        var want: std.ArrayList(u8) = .empty;
                        defer want.deinit(std.testing.allocator);
                        for (input) |c| {
                            if (c >= 0x20 and c < 0x7f) {
                                try want.append(std.testing.allocator, c);
                            } else if (c < 0x80) {
                                try want.appendSlice(std.testing.allocator, &.{ '\\', 'x', hex_digits[c >> 4], hex_digits[c & 0x0f] });
                            } else {
                                try want.appendSlice(std.testing.allocator, "\u{fffd}");
                            }
                        }
                        std.testing.expectEqualStrings(want.items, got) catch |err| {
                            std.debug.print("safeTextAll span {d} bytes {x:0>2},{x:0>2} at {d}\n", .{ span, first, second, at });
                            return err;
                        };
                    }
                }
            }
        }
    }
    // A printable `"\n\t\r"` run sharing one word with a control and DEL:
    // `allPrintable` refuses the word whole, and the caller must let the
    // control escapes stand while the three controls pass through, rather
    // than copying the word or dropping the refusals the word test made.
    {
        const input = "aaaaaaaa\x00\n\t\r\x7fbbbbbbbb";
        var state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer state.deinit();
        const arena = state.allocator();
        const got = try terminalSafeAnswer(arena, input);
        try std.testing.expectEqualStrings("aaaaaaaa\\x00\n\t\r\\x7fbbbbbbbb", got);
    }
}

test "a string that is not UTF-8 still serializes as valid JSON" {
    const cases = [_]struct { name: []const u8, bytes: []const u8 }{
        .{ .name = "lone lead byte", .bytes = "\xff" },
        .{ .name = "latin-1 e-acute", .bytes = "caf\xe9" },
        .{ .name = "truncated two-byte sequence", .bytes = "\xc3" },
        .{ .name = "truncated three-byte sequence", .bytes = "\xe6\x97" },
        .{ .name = "surrogate half", .bytes = "\xed\xa0\x80" },
        .{ .name = "overlong encoding", .bytes = "\xc0\x80" },
        .{ .name = "bad bytes between valid text", .bytes = "ok\xff\xe6\x97\xa5ok" },
    };
    for (cases) |case| {
        const raw = case.bytes;
        const gpa = std.testing.allocator;
        var buf = JsonBuf.init(gpa);
        defer buf.deinit();
        try writeJsonString(buf.writer(), raw);

        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, buf.items(), .{});
        defer parsed.deinit();
        std.testing.expect(std.unicode.utf8ValidateSlice(parsed.value.string)) catch |err| {
            std.debug.print("{s}: the value parsed back is not UTF-8\n", .{case.name});
            return err;
        };
        // The valid text either side of a bad byte survives unchanged, and a
        // bad byte becomes the one replacement character it is written as, so
        // the value parses to the input with each undecodable byte named.
        const want = try safeTextInputAsQuoted(gpa, raw);
        defer gpa.free(want);
        std.testing.expectEqualStrings(want, parsed.value.string) catch |err| {
            std.debug.print("{s}\n", .{case.name});
            return err;
        };
    }
}

test "valid multibyte text passes through the escaper unchanged" {
    const text = "日本語 \u{1f1e8}\u{1f1ed} \u{1f469}\u{200d}\u{1f4bb}";
    var buf = JsonBuf.init(std.testing.allocator);
    defer buf.deinit();
    try writeJsonString(buf.writer(), text);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buf.items(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(text, parsed.value.string);
}

test "an empty provider string is the shared slice, not a copy this run owns" {
    // A field's length is what tells the deinit that it owns the bytes behind
    // it, so an empty value has to stay the shared slice: a zero-length copy
    // reads as unowned and is never released. Comparing the text cannot tell
    // the two apart, since both are empty, so the allocator is the witness: a
    // copy is an allocation, and this one refuses the first.
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectEqualStrings("", try ownString(failing.allocator(), ""));

    // A value with bytes in it is the one copy, and it is the run's to free.
    const owned = try ownString(std.testing.allocator, "stop");
    defer std.testing.allocator.free(owned);
    try std.testing.expectEqualStrings("stop", owned);
}

test "a value quoted back is text the terminal can be shown" {
    // A config key is whatever bytes the line held, a flag whatever the caller
    // typed. Both reach a diagnostic, so both are bounded and made printable
    // here rather than by each caller.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("caf\u{00e9} \u{1f600}", safeText(arena, "caf\u{00e9} \u{1f600}", 40));
    // The C0 controls a config line or an argument can carry, and an invalid
    // byte, are neither printed nor dropped.
    try std.testing.expectEqualStrings("bad\\x00key\\x1b[31m\u{fffd}", safeText(arena, "bad\x00key\x1b[31m\xff", 40));
    // A backslash is the one printable byte the escapes are built from, so one
    // the value already carries is left alone rather than made ambiguous.
    try std.testing.expectEqualStrings("a\\b", safeText(arena, "a\\b", 40));
    // The C1 controls UTF-8 spells as C2 80..9F. A terminal acts on U+009B (CSI)
    // as it does on ESC `[`, so the sequence is shown as the escape of the code
    // point rather than passed through. U+00A0 is the first code point above the
    // range and is ordinary text, so it passes through as its own two bytes.
    try std.testing.expectEqualStrings("ls\\x9b31m caf\u{00a0}", safeText(arena, "ls\u{009b}31m caf\u{00a0}", 40));
}

// A name carrying a bidi override is well-formed UTF-8 and passes every byte
// test the escaper had, so it reached the terminal as a different name than the
// one the tool was asked for: `deploy/` followed by U+202E and `gnp.exe` reads
// as `deploy/exe.png`. The override is written out as the code point it is, so
// the reader sees it instead of the result of it.
test "a value quoting a bidi override names the override, not the name it reverses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "deploy/\\u202egnp.exe",
        safeTextAll(arena, "deploy/\u{202e}gnp.exe"),
    );
    // The embedding, isolate and zero-width characters are the same rule, and
    // the soft hyphen and a mark inside a value are the two-byte spellings of
    // it, which is the case the widening budget has to cover.
    try std.testing.expectEqualStrings("\\u202a\\u2066", safeText(arena, "\u{202a}\u{2066}", 40));
    try std.testing.expectEqualStrings("\\u00ad\\ufeff", safeText(arena, "\u{00ad}\u{feff}", 40));
    // ZWJ is not one of them: it is how an emoji sequence is spelled, and
    // escaping it would split one glyph into three.
    try std.testing.expectEqualStrings("\u{1f469}\u{200d}\u{1f4bb}", safeText(arena, "\u{1f469}\u{200d}\u{1f4bb}", 40));
    // Both sides of every range the set carries, because the escaping above
    // only ever reaches three of its code points and an off-by-one at an edge
    // would leave the neighbouring character readable in a file name.
    const edges = [_]struct { cp: u21, invisible: bool }{
        .{ .cp = 0x00ac, .invisible = false },
        .{ .cp = 0x00ad, .invisible = true },
        .{ .cp = 0x00ae, .invisible = false },
        .{ .cp = 0x061b, .invisible = false },
        .{ .cp = 0x061c, .invisible = true },
        .{ .cp = 0x061d, .invisible = false },
        // 0x2029 is the paragraph separator, which is not an embedding and has
        // a visible line break of its own.
        .{ .cp = 0x2029, .invisible = false },
        .{ .cp = 0x202a, .invisible = true },
        .{ .cp = 0x202e, .invisible = true },
        .{ .cp = 0x202f, .invisible = false },
        .{ .cp = 0x200a, .invisible = false },
        .{ .cp = 0x200b, .invisible = true },
        .{ .cp = 0x200c, .invisible = true },
        .{ .cp = 0x200d, .invisible = false },
        .{ .cp = 0x200e, .invisible = true },
        .{ .cp = 0x200f, .invisible = true },
        .{ .cp = 0x2060, .invisible = true },
        .{ .cp = 0x2061, .invisible = true },
        .{ .cp = 0x2064, .invisible = true },
        // U+2065 is reserved and carries no character, so it is not one of
        // the format characters and has no display effect to escape.
        .{ .cp = 0x2065, .invisible = false },
        .{ .cp = 0x180e, .invisible = true },
        .{ .cp = 0x2066, .invisible = true },
        .{ .cp = 0x206f, .invisible = true },
        .{ .cp = 0x2070, .invisible = false },
        .{ .cp = 0xfeff, .invisible = true },
        .{ .cp = 0xfffe, .invisible = false },
        // COMBINING GRAPHEME JOINER, the one combining mark with no ink at all.
        .{ .cp = 0x034e, .invisible = false },
        .{ .cp = 0x034f, .invisible = true },
        .{ .cp = 0x0350, .invisible = false },
        // The Hangul and Khmer fillers: marks for a syllable that is not
        // written.
        .{ .cp = 0x115e, .invisible = false },
        .{ .cp = 0x115f, .invisible = true },
        .{ .cp = 0x1161, .invisible = false },
        .{ .cp = 0x1160, .invisible = true },
        .{ .cp = 0x17b3, .invisible = false },
        .{ .cp = 0x17b4, .invisible = true },
        .{ .cp = 0x17b5, .invisible = true },
        .{ .cp = 0x17b6, .invisible = false },
        .{ .cp = 0x3163, .invisible = false },
        .{ .cp = 0x3164, .invisible = true },
        .{ .cp = 0x3165, .invisible = false },
        .{ .cp = 0xff9f, .invisible = false },
        .{ .cp = 0xffa0, .invisible = true },
        .{ .cp = 0xffa1, .invisible = false },
        // The musical format controls: a score's beams and ties, which are not
        // drawn outside a score.
        .{ .cp = 0x1d172, .invisible = false },
        .{ .cp = 0x1d173, .invisible = true },
        .{ .cp = 0x1d17a, .invisible = true },
        .{ .cp = 0x1d17b, .invisible = false },
        // The interlinear annotation anchors and the language tag, then the one
        // code point past the tag a subdivision flag needs kept as it is.
        .{ .cp = 0xfff8, .invisible = false },
        .{ .cp = 0xfff9, .invisible = true },
        .{ .cp = 0xfffa, .invisible = true },
        .{ .cp = 0xfffb, .invisible = true },
        .{ .cp = 0xfffc, .invisible = false },
        .{ .cp = 0xe0000, .invisible = false },
        .{ .cp = 0xe0001, .invisible = true },
        .{ .cp = 0xe0002, .invisible = false },
        // U+E0041 is the letter A of a subdivision flag's tag, which a real
        // flag is spelled with, so it is left to the glyph it belongs to for
        // the reason U+200D is.
        .{ .cp = 0xe0041, .invisible = false },
    };
    for (edges) |edge| {
        std.testing.expectEqual(edge.invisible, isInvisibleFormat(edge.cp)) catch |err| {
            std.debug.print("U+{X:0>4}\n", .{edge.cp});
            return err;
        };
    }
    // The two-byte spellings cost six bytes each and the budget bounds what
    // comes out rather than what went in, so a cut lands between the escapes
    // and never inside one.
    for (0.."\u{00ad}\u{00ad}\u{00ad}".len * safe_text_widening + 1) |max| {
        const quoted = safeText(arena, "\u{00ad}\u{00ad}\u{00ad}", max);
        try std.testing.expect(quoted.len <= max);
        try std.testing.expect(std.unicode.utf8ValidateSlice(quoted));
    }
}

// The set above is what stands between a name in a diagnostic and the name the
// reader sees, and a set is only as good as its edges: a name padded with a
// character the table does not carry reads as the name without it. `deploy/`
// and `gnp.exe` with a Hangul filler between them are one file, and the reader
// who copies what they were shown asks for `deploy/gnp.exe`, which is another.
test "a name padded with a blank character names the padding" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A blank that holds a cell: three bytes, and the escape of the code point
    // in six.
    try std.testing.expectEqualStrings("deploy/\\u3164gnp.exe", safeTextAll(arena, "deploy/\u{3164}gnp.exe"));
    try std.testing.expectEqualStrings("deploy/\\uffa0gnp.exe", safeTextAll(arena, "deploy/\u{ffa0}gnp.exe"));
    // An annotation anchor is a format character whose whole purpose is text a
    // reader is not shown, so the anchor and not the anchored text is what the
    // diagnostic names.
    try std.testing.expectEqualStrings("deploy/\\ufff9gnp.exe", safeTextAll(arena, "deploy/\u{fff9}gnp.exe"));
    // A code point above the BMP does not fit in four hex digits, and the four
    // that would hold its low half name a private use character instead: the
    // escape is the eight-digit spelling, which is the one the config reader
    // already takes.
    try std.testing.expectEqualStrings("a\\U0001d173b", safeTextAll(arena, "a\u{1d173}b"));
    try std.testing.expectEqualStrings("a\\U000e0001b", safeTextAll(arena, "a\u{e0001}b"));

    // What was escaped reads back as the code point it was written from, astral
    // ones included, so the two spellings are one value and not two.
    for ([_][]const u8{
        "deploy/\u{3164}gnp.exe",
        "deploy/\u{fffa}gnp.exe",
        "a\u{1d173}b",
        "a\u{e0001}b",
        "a\u{034f}b",
    }) |raw| {
        const back = try unescapeSafeText(std.testing.allocator, safeTextAll(arena, raw));
        defer std.testing.allocator.free(back);
        try std.testing.expectEqualStrings(raw, back);
    }
}

test "a leading byte order mark is not part of the value it precedes" {
    // An editor that saves UTF-8 with a BOM writes one ahead of the first byte
    // of the value, and it is invisible in that editor, so nothing on the way
    // here looks like an error to strip.
    try std.testing.expectEqualStrings("skills = []\n", stripBom(bom ++ "skills = []\n"));
    // A mark anywhere else is content: a file whose second line opens with one
    // has a first line that is genuinely empty.
    try std.testing.expectEqualStrings("a\n" ++ bom ++ "b\n", stripBom("a\n" ++ bom ++ "b\n"));
    try std.testing.expectEqualStrings("", stripBom(""));
    try std.testing.expectEqualStrings("", stripBom(bom));
    // A truncated mark is not a mark, and a lone lead byte is still invalid.
    try std.testing.expectEqualStrings("\xef", stripBom("\xef"));
    try std.testing.expectEqualStrings("\xff\xfe", stripBom("\xff\xfe"));
}

test "percent escapes read back as the bytes they stand for" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A path a URI carries: the space and the é the sender had to escape,
    // read back as one é is spelled in UTF-8 and as the space itself.
    try std.testing.expectEqualStrings("/tmp/caf\u{e9} r\u{e9}sum\u{e9}.txt", try percentDecode(arena, "/tmp/caf%C3%A9%20r%C3%A9sum%C3%A9.txt"));
    // Both hex spellings of one value, in one escape and across two.
    try std.testing.expectEqualStrings("\xff\x00", try percentDecode(arena, "%ff%00"));
    try std.testing.expectEqualStrings("\x0a", try percentDecode(arena, "%0A"));
    // A `%` two hex digits do not follow is a byte the sender left alone,
    // whether the digits are missing, not hex, or cut off by the end.
    try std.testing.expectEqualStrings("100%.txt", try percentDecode(arena, "100%.txt"));
    try std.testing.expectEqualStrings("%G1%2", try percentDecode(arena, "%G1%2"));
    try std.testing.expectEqualStrings("%", try percentDecode(arena, "%"));
    // `+` is a byte of a path, not the space a form-encoded query spells with
    // it, and a string with nothing to read back is handed through as it is.
    try std.testing.expectEqualStrings("a+b.txt", try percentDecode(arena, "a+b.txt"));
    try std.testing.expectEqualStrings("/tmp/a", try percentDecode(arena, "/tmp/a"));
}

// A path arrives percent-encoded over ACP as a `file://` link, and the bytes
// this reads back are a name the run's own tools then open: an escape it drops
// names a different file, and a byte it invents names a file nobody linked.
// The inverse worth asserting on is the spelling such a path would be sent in,
// so the harness writes the decoded bytes back out with every `%` escaped and
// holds the decoder to returning them unchanged. `std.testing.fuzz` runs this
// corpus on every `zig build test`, and through the fuzzer's mutations when the
// test binary is built in fuzz mode. The corpus is every way a `%` can arrive —
// one escape, both hex spellings of a value, an escape of an escape, a `%` with
// one digit or none, digits that are not hex, a tail cut short — beside the
// bytes a path really holds: a space, a literal `+`, both scripts, NUL, and a
// byte no text carries.
const percent_corpus = [_][]const u8{
    "",
    "/tmp/a.txt",
    "%",
    "%%",
    "%2",
    "%25",
    "%2525",
    "%2f%2F",
    "%41%42%43",
    "%ff%00%0a",
    "%G1%2",
    "100%.txt",
    "a+b.txt",
    "/tmp/caf%C3%A9%20r%C3%A9sum%C3%A9.txt",
    "\u{65e5}\u{8a00}/%e6%97%a5",
    "/tmp/%%41%",
    "\x00%\x00",
    "\xff\xfe",
    "%FF%fF",
    "%" ++ repeat(8, "41").*,
};

test "a fuzzed percent escape reads back as the bytes it stands for" {
    try std.testing.fuzz({}, fuzzPercentDecode, .{ .corpus = &percent_corpus });

    // The corpus has to reach both halves, or the properties above are held
    // against neither: a name with nothing to read back, and one whose escapes
    // are consumed.
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try std.testing.expectEqualStrings("/tmp/a", try percentDecode(arena, "/tmp/a"));
    try std.testing.expectEqualStrings("AB", try percentDecode(arena, "%41%42"));
}

fn fuzzPercentDecode(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var scratch: [8 * 1024]u8 = undefined;
    const text: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];

    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    const got = try percentDecode(arena, text);

    // Nothing to read back is the text as it arrived: the caller's own name for
    // a file, not a copy of it that could be a different name.
    if (std.mem.indexOfScalar(u8, text, '%') == null) {
        try std.testing.expectEqualStrings(text, got);
        return;
    }

    // A decoder never invents bytes: each escape costs three bytes of the input
    // and comes out as one, and every other byte comes through as itself. The
    // count is taken here rather than read off the decoder, so a `%48` read as
    // one byte and a `%G1` read as three cancel out only if both are right.
    var escapes: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '%' or text.len - i <= 2) continue;
        _ = std.fmt.charToDigit(text[i + 1], 16) catch continue;
        _ = std.fmt.charToDigit(text[i + 2], 16) catch continue;
        escapes += 1;
        i += 2;
    }
    try std.testing.expectEqual(text.len - 2 * escapes, got.len);

    // The spelling a URI carries is the decoder's inverse: escape the `%` this
    // produced and nothing else, and the same bytes have to come back. A byte
    // copied from the wrong place, or an escape consumed twice, is a path that
    // names something the client never linked.
    var quoted: std.ArrayList(u8) = .empty;
    for (got) |c| {
        if (c == '%') try quoted.appendSlice(arena, "%25") else try quoted.append(arena, c);
    }
    try std.testing.expectEqualStrings(got, try percentDecode(arena, quoted.items));
}

test "a quoted value never exceeds its budget" {
    // The budget bounds the bytes that come out, so a line of control
    // characters cannot be four times the length it was given.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "a\nb\nc\nd\ne\nf\n", "\x01\x02\x03\x04\x05", repeat(10, "日本語"), "ok\xff\xff\xff" }) |raw| {
        for (0..raw.len + 1) |max| {
            const quoted = safeText(arena, raw, max);
            try std.testing.expect(quoted.len <= max);
            try std.testing.expect(std.unicode.utf8ValidateSlice(quoted));
        }
    }
    // A character the value did not carry is never cut in half, whatever the
    // budget: each of these is three or four bytes and the cuts land between
    // them. The escaped length is not a multiple of anything: it depends on
    // which characters the budget left inside an escape, so a length rule
    // would only be a statement about this fixture.
    const wide = repeat(10, "日本語");
    for (0..wide.len + 1) |max| {
        const quoted = safeText(arena, wide, max);
        try std.testing.expect(quoted.len <= max);
        try std.testing.expect(std.mem.startsWith(u8, wide, quoted));
    }
    // A budget that lands inside a run of printable ASCII keeps the part of the
    // run that fits and stops there, which is what copying the run whole has to
    // preserve.
    for (0.."plain".len + 1) |max| {
        try std.testing.expectEqualStrings("plain"[0..max], safeText(arena, "plain", max));
    }
    try std.testing.expectEqualStrings("plain", safeText(arena, "plain", 5));
}

// The budget test above holds the word-stepped `safeText` path only to its
// length and prefix properties: a word step that runs one lane too far past
// `limit` would copy a special byte whole yet stay inside `max`, and the
// property checks would pass it. Held here byte for byte against the scalar
// twin the lane test spells for `safeTextAll` (the same escaping, cut whole
// at the budget), over a special at every offset of a multi-word run and
// every budget, so the word step bounded by `limit` and the budget cut
// `room` are one decision rather than a length beside the code that sets it.
test "a budgeted quote matches the scalar escape cut at its budget, word step included" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const specials = [_]u8{ 0x00, 0x1f, 0x7f, '"', '\\', 0x80, 0xff };
    const spans = [_]usize{ 9, 16, 17, 25 };
    for (spans) |span| {
        for (specials) |special| {
            for (0..span) |at| {
                var text: [25]u8 = undefined;
                @memset(&text, 'a');
                text[at] = special;
                const input = text[0..span];
                // The scalar twin: `safeTextAll`'s escaping spelled a byte
                // at a time, then cut whole at the budget exactly as
                // `safeText` cuts it -- a control's four-byte escape, a
                // replacement, or a printable byte that no longer fits
                // ends the quote rather than a partial escape surviving.
                var want: std.ArrayList(u8) = .empty;
                defer want.deinit(std.testing.allocator);
                for (input) |c| {
                    if (c >= 0x20 and c < 0x7f) {
                        try want.append(std.testing.allocator, c);
                    } else if (c < 0x80) {
                        try want.appendSlice(std.testing.allocator, &.{ '\\', 'x', hex_digits[c >> 4], hex_digits[c & 0x0f] });
                    } else {
                        try want.appendSlice(std.testing.allocator, "\u{fffd}");
                    }
                }
                for (0..want.items.len + 1) |max| {
                    // Cut only at a whole escape: every append above is one
                    // unit, so the wanted prefix is the longest whole-unit
                    // prefix inside `max`, rebuilt from the units themselves.
                    var cut: usize = 0;
                    var used: usize = 0;
                    for (input) |c| {
                        const unit_len: usize = if (c >= 0x20 and c < 0x7f) 1 else if (c < 0x80) 4 else 3;
                        if (used + unit_len > max) break;
                        used += unit_len;
                        cut += unit_len;
                    }
                    const got = safeText(arena, input, max);
                    std.testing.expectEqualStrings(want.items[0..cut], got) catch |err| {
                        std.debug.print("safeText span {d} byte {x:0>2} at {d} budget {d}\n", .{ span, special, at, max });
                        return err;
                    };
                }
            }
        }
    }
}

// Every value a diagnostic quotes back came from outside the process: an
// `argv` entry, a config key, a config path. `safeText` is what makes those
// bytes printable, so it is the last thing between a repository's bytes and the
// operator's screen, and both halves of its job are properties a fuzzer can
// see. Nothing a terminal acts on survives it, and a budget cuts whole
// characters and whole escapes rather than the bytes of either.
const safe_text_corpus = [_][]const u8{
    "",
    "a",
    "plain text",
    "\n",
    "\r\n",
    "\t\x00",
    "\x01\x02\x03\x1f\x7f",
    "\x1b[2J\x1b[31m\x07",
    "ls\u{009b}31m",
    "\u{00a0}\u{00a1}\u{00bf}",
    "caf\u{00e9}",
    "\u{65e5}\u{8a00}\u{1f600}",
    "\u{2028}\u{2029}\u{fffd}",
    "a\\b\\x41",
    "deploy/\u{202e}gnp.exe",
    "\u{200b}\u{200c}\u{200e}\u{200f}\u{202a}\u{202e}\u{2066}\u{2069}\u{feff}",
    "\u{200d}",
    "\u{1f469}\u{200d}\u{1f4bb}",
    "\xc2",
    "\xc2\x9b",
    "\xc3",
    "\xe6\x97",
    "\xf0\x9f",
    "\xed\xa0\x80",
    "\xc0\xaf",
    "\xf8\x88\x80\x80\x80",
    "\xff\xfe",
    "\xc3\x28",
    "ok\xff",
    "{\"key\":\"value\"}",
    repeat(64, "\x00"),
    repeat(20, "\x1b[31m"),
    repeat(20, "\u{1f600}"),
    repeat(8, "mixed \xff caf\u{00e9} \u{009b} \n text"),
};

test "a fuzzed quoted value is printable, whole, and inside its budget" {
    try std.testing.fuzz({}, fuzzSafeText, .{ .corpus = &safe_text_corpus });
}

fn fuzzSafeText(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var raw: [4 * 1024]u8 = undefined;
    const text: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];
    // A budget the fuzzer picks, so the cuts land inside a character, inside
    // an escape and between them rather than only at the comfortable sizes a
    // fixed table would try.
    var budget_buf: [2]u8 = undefined;
    const max = smith.slice(&budget_buf);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const quoted = safeText(arena_state.allocator(), text, max);

    try std.testing.expect(quoted.len <= max);
    try std.testing.expect(std.unicode.utf8ValidateSlice(quoted));

    var i: usize = 0;
    while (i < quoted.len) : (i += 1) {
        const c = quoted[i];
        // A C0 control or DEL would move the cursor, clear the line or end it.
        try std.testing.expect(c >= 0x20 and c != 0x7f);
        // A C1 control is a valid two-byte sequence, so it passes a byte test
        // that only knows about C0.
        if (c == 0xc2) {
            try std.testing.expect(i + 1 >= quoted.len or quoted[i + 1] > 0x9f);
            i += 1;
        }
        // The invisible and bidi characters are valid sequences too, and they
        // are the ones that pass every byte test above: nothing a terminal acts
        // on survives, and nothing that reorders the line around it either.
        if (c == 0xe2) {
            const len = std.unicode.utf8ByteSequenceLength(c) catch continue;
            const end = @min(i + len, quoted.len);
            const cp = std.unicode.utf8Decode(quoted[i..end]) catch {
                i = end;
                continue;
            };
            try std.testing.expect(!isInvisibleFormat(cp));
            i = end - 1;
        }
    }

    // A larger budget can only add to what a smaller one wrote, so the shorter
    // quote is a prefix of the longer: a budget that cut a character or an
    // escape in half, or dropped one that fitted, shows up here.
    const roomier = safeText(arena_state.allocator(), text, max + 64);
    try std.testing.expect(roomier.len >= quoted.len);
    try std.testing.expect(std.mem.startsWith(u8, roomier, quoted));
    try std.testing.expect(std.unicode.utf8ValidateSlice(roomier));
}

// `clamp` cuts untrusted tool output and streamed text on the way into a
// request body, so the cut has to stay a prefix, stay inside the budget, and
// never end inside a code point, on a base stranded from its combining mark,
// or on a cluster continuation with nothing left to join. The tables above
// only say which code points those are; the cut arithmetic that walks them
// back is what a fuzzer has to reach at every byte of every shape, including
// the invalid sequences the hand-written cases never cut at. `std.testing.fuzz`
// runs this corpus on every `zig build test`, and through the fuzzer's
// mutations when the test binary is built in fuzz mode.
const clamp_corpus = [_][]const u8{
    "",
    "a",
    "plain text cut here",
    "caf\u{00e9} \u{65e5}\u{8a00}\u{1f600} fin",
    "cafe\u{0301} n",
    "\u{0915}\u{093e}\u{0916}",
    "\u{05d0}\u{05b0}\u{05d0}",
    "\u{0e01}\u{0e31}\u{0e01}",
    "\u{1100}\u{1161}\u{11a8}x",
    "a\r\nb\rc\nd",
    "x\u{200c}y\u{200d}z",
    "x\u{fe00}\u{fe0f}y",
    "\u{1f469}\u{200d}\u{1f469}\u{200d}\u{1f467}",
    "x\u{1f44d}\u{1f3fd}y",
    "x\u{2764}\u{fe0f}y",
    "\u{1f3f4}\u{e0067}\u{e0062}\u{e0065}\u{e006e}\u{e0067}\u{e007f}",
    "a\u{1f1e6}\u{1f1fa}b",
    "1\u{20e3}\u{0301}x",
    "\u{0301}ab",
    "\xc3\xa9",
    "\xe6\x97\xa5",
    "\xf0\x9f\x98\x80",
    "\xc2",
    "\xe6\x97",
    "\xf0\x9f",
    "\xed\xa0\x80",
    "\xc0\xaf",
    "\xf8\x88\x80\x80\x80",
    "\xff\xfe",
    "\xc3\x28",
    "ok\xff",
    "\x80\x80\x80\x80",
    repeat(8, "a\u{0301}"),
    repeat(8, "\x1f600"),
    repeat(16, "\u{200d}"),
};

test "a fuzzed cut stays a whole prefix inside its budget" {
    try std.testing.fuzz({}, fuzzClamp, .{ .corpus = &clamp_corpus });
}

fn fuzzClamp(_: void, smith: *std.testing.Smith) !void {
    var raw: [4 * 1024]u8 = undefined;
    const text: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];
    // A budget the fuzzer picks, so cuts land inside a code point, inside a
    // cluster and between them rather than only at whole lengths.
    var budget_buf: [2]u8 = undefined;
    const max = smith.slice(&budget_buf);
    const kept = clamp(text, max);

    // The result is a prefix of the input: the cut only ever gives bytes
    // back, never invents or reorders them.
    try std.testing.expect(kept.len <= @min(max, text.len));
    try std.testing.expect(std.mem.startsWith(u8, text, kept));
    // A budget at or past the whole text keeps it whole, whatever it holds.
    if (max >= text.len) try std.testing.expectEqualStrings(text, kept);
    // Whole text in, whole text out: no cut inside a code point. Invalid
    // input is kept byte for byte below the budget instead -- `clamp` only
    // walks back over bytes that are not another character's tail, so a cut
    // there is a byte cut, and a shorter budget may land inside a sequence
    // that was never valid text to begin with.
    if (std.unicode.utf8ValidateSlice(text)) {
        try std.testing.expect(std.unicode.utf8ValidateSlice(kept));
        if (kept.len != 0) {
            var start = kept.len - 1;
            while (start > 0 and kept[start] & 0xc0 == 0x80) start -= 1;
            try std.testing.expect(utf8SequenceLen(kept, start) == kept.len - start);
        }
    }
    // A larger budget only adds: the shorter cut is a prefix of the longer,
    // so a cut that dropped a base its mark needed, or kept a continuation
    // whose base it dropped, shows up as the prefix breaking.
    const roomier = clamp(text, max + 64);
    try std.testing.expect(roomier.len >= kept.len);
    try std.testing.expect(std.mem.startsWith(u8, roomier, kept));
    if (std.unicode.utf8ValidateSlice(text)) try std.testing.expect(std.unicode.utf8ValidateSlice(roomier));
    // `partialTailLen` answers the same transport question from the other
    // end: what it holds back is the start of one unfinished character, so
    // everything before it is whole text and the byte it starts on names a
    // character longer than what was held.
    const held = partialTailLen(text);
    try std.testing.expect(held <= utf8_max_sequence_bytes and held <= text.len);
    if (std.unicode.utf8ValidateSlice(text)) try std.testing.expect(std.unicode.utf8ValidateSlice(text[0 .. text.len - held]));
    if (held != 0) {
        const owed = std.unicode.utf8ByteSequenceLength(text[text.len - held]) catch 0;
        try std.testing.expect(owed > held);
    }
}

test "a cut keeps a base with a non-Latin mark, a jamo vowel and a CRLF whole" {
    // The mark tables were Latin-shaped blocks, so these cuts stranded the
    // base: a Devanagari vowel sign (Mc), a Hebrew point (Mn) and a Thai
    // vowel (Mn) each render as a different syllable without the consonant
    // before them, and the bytes after the cut were dropped with it.
    try std.testing.expectEqualStrings("", clamp("\u{0915}\u{093e}\u{0916}", 3));
    try std.testing.expectEqualStrings("", clamp("\u{05d0}\u{05b0}\u{05d0}", 2));
    try std.testing.expectEqualStrings("", clamp("\u{0e01}\u{0e31}\u{0e01}", 3));
    // Whole clusters survive whole.
    try std.testing.expectEqualStrings("\u{0915}\u{093e}", clamp("\u{0915}\u{093e}\u{0916}", 6));
    try std.testing.expectEqualStrings("\u{05d0}\u{05b0}", clamp("\u{05d0}\u{05b0}\u{05d0}", 4));
    // A Hangul syllable is lead + vowel + trail (GB6..GB8): a cut after the
    // lead or after the vowel drops the syllable rather than leaving a
    // jamo block standing alone, and a whole syllable is kept.
    try std.testing.expectEqualStrings("", clamp("\u{1100}\u{1161}\u{11a8}x", 3));
    try std.testing.expectEqualStrings("", clamp("\u{1100}\u{1161}\u{11a8}x", 6));
    try std.testing.expectEqualStrings("\u{1100}\u{1161}\u{11a8}", clamp("\u{1100}\u{1161}\u{11a8}x", 9));
    // CR/LF is one grapheme (GB3): a cut between them keeps neither half.
    try std.testing.expectEqualStrings("a", clamp("a\r\nb", 2));
    try std.testing.expectEqualStrings("a\r\n", clamp("a\r\nb", 3));
    // A variation selector outside -15/-16 is a continuation: a cut on it
    // keeps the base without the selector.
    try std.testing.expectEqualStrings("x", clamp("x\u{fe00}y", 4));
    // ZWNJ is no break before it and renders nothing after it: both sides
    // of the cut leave the base it was written against.
    try std.testing.expectEqualStrings("", clamp("x\u{200c}y", 1));
    try std.testing.expectEqualStrings("x", clamp("x\u{200c}y", 4));
}

test "clamp keeps short strings intact" {
    try std.testing.expectEqualStrings("abc", clamp("abc", 8));
    // A string exactly at the limit is kept whole, not cut to one byte short.
    try std.testing.expectEqualStrings("abc", clamp("abc", 3));
    try std.testing.expectEqualStrings("ab", clamp("abcd", 2));
    try std.testing.expectEqualStrings("", clamp("abc", 0));
}

test "a cut never leaves half a code point in the request body" {
    // The bytes go into the JSON body verbatim, so anything clamp keeps has to
    // be a whole character: source files are full of multi-byte text and a
    // cut lands in one often enough to matter.
    const text = "caf\u{00e9} \u{1f600} fin";
    var n: usize = 0;
    while (n <= text.len) : (n += 1) {
        const kept = clamp(text, n);
        try std.testing.expect(kept.len <= n);
        try std.testing.expect(std.unicode.utf8ValidateSlice(kept));
        try std.testing.expect(std.mem.startsWith(u8, text, kept));
    }
    // The cut is at the boundary, not somewhere short of it.
    try std.testing.expectEqualStrings("caf\u{00e9} ", clamp(text, 7));
    try std.testing.expectEqualStrings("caf\u{00e9} \u{1f600}", clamp(text, 10));
    try std.testing.expectEqualStrings("", clamp("\u{1f600}", 2));
}

test "a cut keeps a base and combining marks whole at UTF-8 boundaries" {
    const Case = struct { text: []const u8, boundaries: []const usize };
    for ([_]Case{
        .{ .text = "cafe\u{0301} n", .boundaries = &.{ 0, 1, 2, 3, 6, 7, 8 } },
        .{ .text = "x\u{20ac}\u{0301}b", .boundaries = &.{ 0, 1, 6, 7 } },
        .{ .text = "x\u{1f600}\u{0301}b", .boundaries = &.{ 0, 1, 7, 8 } },
        .{ .text = "a\u{0301}\u{20d0}b", .boundaries = &.{ 0, 6, 7 } },
        .{ .text = "\u{0301}ab", .boundaries = &.{ 0, 2, 3, 4 } },
    }) |case| {
        for (0..case.text.len + 2) |budget| {
            var end: usize = 0;
            for (case.boundaries) |boundary| {
                if (boundary <= budget) end = boundary;
            }
            const kept = clamp(case.text, budget);
            try std.testing.expect(std.unicode.utf8ValidateSlice(kept));
            try std.testing.expectEqualStrings(case.text[0..end], kept);
        }
    }
}

test "a cut never leaves an emoji cluster ending on a bare joiner or modifier" {
    // A joiner, a variation selector, a skin tone and a regional indicator all
    // render as nothing on their own: the model would be shown an emoji that
    // has silently lost the face, the tone, or half of its flag. So a cut that
    // lands on one falls back to the last base the cluster had rather than
    // keeping a base followed by a joiner that joins to nothing.
    const Case = struct { text: []const u8, at_each: []const usize, boundary: usize };
    for ([_]Case{
        // A family, three people joined: a cut on a joiner falls back to the
        // last whole person rather than keeping one followed by a joiner.
        .{ .text = "\u{1f469}\u{200d}\u{1f469}\u{200d}\u{1f467}", .at_each = &.{ 7, 10 }, .boundary = 4 },
        // A thumb in one skin tone: a cut on the tone keeps the plain thumb.
        .{ .text = "x\u{1f44d}\u{1f3fd}y", .at_each = &.{ 6, 9 }, .boundary = 5 },
        // A heart with a variation selector: the selector says which picture
        // of it to draw, so a cut that leaves it cannot keep it.
        .{ .text = "x\u{2764}\u{fe0f}y", .at_each = &.{ 5, 7 }, .boundary = 4 },
        // An England flag, whose tag characters spell the letters: a cut on
        // one of them is not a flag.
        .{ .text = "\u{1f3f4}\u{e0067}\u{e0062}\u{e0065}\u{e006e}\u{e0067}\u{e007f}", .at_each = &.{ 8, 12 }, .boundary = 4 },
        // A flag made of two regional indicators: a cut on the first letter
        // keeps neither, a cut on the second leaves a lone letter only
        // before a third, and with no third the pair is whole at its own end.
        .{ .text = "a\u{1f1e6}\u{1f1fa}b", .at_each = &.{6}, .boundary = 1 },
    }) |case| {
        // Whatever the budget, what is kept is whole text and a prefix of the
        // input: the cut never lands inside a character.
        for (0..case.text.len + 2) |budget| {
            const kept = clamp(case.text, budget);
            try std.testing.expect(std.unicode.utf8ValidateSlice(kept));
            try std.testing.expect(std.mem.startsWith(u8, case.text, kept));
            try std.testing.expect(kept.len <= @min(budget, case.text.len));
        }
        for (case.at_each) |at| {
            // The exact cut, so a change that stops trimming a dangling joiner
            // is a failure rather than something the loop above waves through.
            try std.testing.expectEqualStrings(case.text[0..case.boundary], clamp(case.text, at));
        }
    }
    // A complete pair at the cut is the flag, not a dangling letter: with a
    // third letter behind it the pair still stands, and a lone first letter
    // (an odd trailing run) still falls back to the base before it.
    try std.testing.expectEqualStrings("a\u{1f1e6}\u{1f1fa}", clamp("a\u{1f1e6}\u{1f1fa}b", 9));
    try std.testing.expectEqualStrings("a\u{1f1e6}\u{1f1fa}", clamp("a\u{1f1e6}\u{1f1fa}\u{1f1e8}b", 9));
    try std.testing.expectEqualStrings("a\u{1f1e6}\u{1f1fa}", clamp("a\u{1f1e6}\u{1f1fa}\u{1f1e8}b", 13));
}

// A transport splits a body wherever it likes, so the split lands inside a
// character as often as not: a run that writes each chunk as it arrives must be
// able to tell how much of the chunk it cannot write yet. What a writer must
// not do is lose bytes or cut a glyph in half, so the loop asks for the two
// properties that catch a wrong count at every one of the split points; the
// exact count for each is pinned by the test that follows.
test "a body split at any byte still joins into the text it was" {
    const text = "a\u{00e9}\u{65e5}\u{1f600}z";
    for (0..text.len + 1) |at| {
        const head = text[0..at];
        const held = partialTailLen(head);
        // What a writer keeps back is the half of one character and nothing
        // more, and everything it does write is whole text.
        try std.testing.expect(held <= utf8_max_sequence_bytes);
        try std.testing.expect(held <= head.len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(head[0 .. head.len - held]));
        // The character the split fell in can have its lead byte in this chunk
        // and its last bytes in the next, which is the case this is here for: a
        // three-byte head and a one-byte tail of a four-byte character.
        if (held != 0) {
            // A count that over-held swallowed whole characters, so the byte it
            // starts on is a continuation byte or the lead byte of a character
            // it already has all of. Either way the sequence that byte names is
            // no longer than the bytes held after it, which is the opposite of
            // what the count means.
            const owed = std.unicode.utf8ByteSequenceLength(head[head.len - held]) catch 0;
            try std.testing.expect(owed > held);
        }
    }
}

test "only half a character is held back" {
    // Whole characters and ASCII are written as they arrive.
    try std.testing.expectEqual(@as(usize, 0), partialTailLen(""));
    try std.testing.expectEqual(@as(usize, 0), partialTailLen("abc"));
    try std.testing.expectEqual(@as(usize, 0), partialTailLen("caf\u{00e9}"));
    try std.testing.expectEqual(@as(usize, 0), partialTailLen("\u{65e5}\u{1f600}"));
    // And the half that is a lead byte waiting for its tail is not.
    try std.testing.expectEqual(@as(usize, 1), partialTailLen("\u{65e5}"[0..1]));
    try std.testing.expectEqual(@as(usize, 2), partialTailLen("\u{65e5}"[0..2]));
    try std.testing.expectEqual(@as(usize, 1), partialTailLen("\u{1f600}"[0..1]));
    try std.testing.expectEqual(@as(usize, 2), partialTailLen("\u{1f600}"[0..2]));
    try std.testing.expectEqual(@as(usize, 3), partialTailLen("\u{1f600}"[0..3]));
    // Bytes no character is made of are not half of one, and holding them back
    // would stall the output behind text that is never coming.
    try std.testing.expectEqual(@as(usize, 0), partialTailLen("\xff"));
    try std.testing.expectEqual(@as(usize, 0), partialTailLen("\x80\x80\x80\x80"));
}

// Every byte the process holds that came from outside it goes out again
// through this escaper: a tool result, a file's bytes, a streamed fragment, an
// argv entry. A byte it does not cover is a request body the provider answers
// with a 400, and a byte it mangles is text the model reads back wrong, so the
// round trip is the property worth asserting on. `std.testing.fuzz` runs this
// corpus on every `zig build test`, and through the fuzzer's mutations when the
// test binary is built in fuzz mode. The corpus carries the shapes a file and a
// terminal carry: the escapes, DEL, NUL, text in several scripts, and the
// malformed sequences a latin-1 file or a cut codepoint leaves behind.
const json_string_corpus = [_][]const u8{
    "",
    "a",
    "\"",
    "\\",
    "\n",
    "\r\n",
    "\t",
    "\x08\x0c",
    "\u{0}\u{1}\u{1f}\u{7f}",
    "quote\" backslash\\ newline\n tab\t",
    "{\"content\":\"already a json string\"}",
    "caf\u{00e9}",
    "\u{65e5}\u{8a00}\u{1f600}",
    "\u{fffd}",
    "\u{2028}\u{2029}",
    "\xc3",
    "\xe6\x97",
    "\xf0\x9f",
    "\xed\xa0\x80",
    "\xc0\xaf",
    "\xf8\x88\x80\x80\x80",
    "\xc2",
    "\xff\xfe",
    "\xc3\x28",
    "ok\xff",
};

test "a fuzzed byte string leaves a JSON string that reads back as itself" {
    try std.testing.fuzz({}, fuzzJsonString, .{ .corpus = &json_string_corpus });
}

fn fuzzJsonString(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var scratch: [8 * 1024]u8 = undefined;
    const text: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];

    var buf = JsonBuf.init(gpa);
    defer buf.deinit();
    try writeJsonString(buf.writer(), text);
    const quoted = buf.items();

    // What the escaper wrote has to be a JSON string on its own, or the body
    // built around it is a request the provider rejects.
    try std.testing.expect(try std.json.validate(gpa, quoted));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, arena_state.allocator(), quoted, .{});
    const got = str(parsed.value) orelse return error.TestUnexpectedResult;
    if (std.unicode.utf8ValidateSlice(text)) {
        // Text that went in whole comes back whole: an escape the parser reads
        // as something else, or a character the escaper dropped, is text the
        // model never said.
        try std.testing.expectEqualStrings(text, got);
    } else {
        // A byte that is not a valid sequence became U+FFFD, so what comes
        // back is still text, and never longer than the three bytes each of
        // those replacements takes.
        try std.testing.expect(std.unicode.utf8ValidateSlice(got));
        try std.testing.expect(got.len <= text.len * 3);
    }
}

// `num` is the shared reader for every count a model or a provider supplies:
// the usage counters folded into a run total, the line limits `tool` applies.
// Every arm is pinned with a hand-written value, because the arms disagree
// about what a zero, a negative or a non-number means, and an arm read as zero
// is a run that reports it spent nothing.
test "a count is read from every shape a frame can spell it in" {
    const cases = .{
        .{ std.json.Value{ .null = {} }, 0 },
        .{ std.json.Value{ .integer = 0 }, 0 },
        .{ std.json.Value{ .integer = -5 }, 0 },
        .{ std.json.Value{ .integer = 7 }, 7 },
        .{ std.json.Value{ .float = 2.9 }, 2 },
        .{ std.json.Value{ .float = -1.0 }, 0 },
        .{ std.json.Value{ .float = 1e30 }, std.math.maxInt(u64) },
        .{ std.json.Value{ .number_string = "12" }, 12 },
        .{ std.json.Value{ .number_string = "twelve" }, 0 },
        .{ std.json.Value{ .string = "12" }, 12 },
        .{ std.json.Value{ .string = "twelve" }, 0 },
        .{ std.json.Value{ .bool = true }, 0 },
    };
    inline for (cases) |c| try std.testing.expectEqual(c[1], numOrZero(c[0]));
    // NaN is no count for the reader that can say so, and the zero `numOrZero`
    // answers for it is the absent answer, not a count of zero: a caller that
    // defaults on null takes its default rather than clamping to one line.
    try std.testing.expectEqual(@as(?u64, null), countArg(.{ .float = std.math.nan(f64) }));
    try std.testing.expectEqual(@as(u64, 0), numOrZero(.{ .float = std.math.nan(f64) }));
    // A container is not a count, and neither is it a zero to fold in.
    var items: std.json.Array = .init(std.testing.allocator);
    defer items.deinit();
    try std.testing.expectEqual(@as(u64, 0), numOrZero(.{ .array = items }));
    // An absent field is the same answer as an explicit null: the frame
    // carried no count either way.
    try std.testing.expectEqual(@as(u64, 0), numOrZero(null));
}

// `maybeNum` exists because folding an absent count in as zero would erase the
// count an earlier frame set, so "not a number" has to be distinguishable from
// "zero". The counter is how a run says which of the two it saw.
test "a count that is absent, null or not a number is left to the caller" {
    try std.testing.expectEqual(@as(?u64, null), maybeNum(null, null));
    try std.testing.expectEqual(@as(?u64, null), maybeNum(std.json.Value{ .null = {} }, null));

    // Spelled as a string, because providers quote these; whitespace around a
    // quoted number is still that number.
    try std.testing.expectEqual(@as(?u64, 12), maybeNum(.{ .string = "12" }, null));
    try std.testing.expectEqual(@as(?u64, 12), maybeNum(.{ .string = " 12 \r\n" }, null));

    var unparsable: usize = 0;
    try std.testing.expectEqual(@as(?u64, null), maybeNum(.{ .string = "many" }, &unparsable));
    try std.testing.expectEqual(@as(usize, 1), unparsable);
    // A second refusal adds to the count rather than resetting it.
    try std.testing.expectEqual(@as(?u64, null), maybeNum(.{ .string = "" }, &unparsable));
    try std.testing.expectEqual(@as(usize, 2), unparsable);
    // A real number never touches the counter, whichever arm read it.
    try std.testing.expectEqual(@as(?u64, 3), maybeNum(.{ .integer = 3 }, &unparsable));
    try std.testing.expectEqual(@as(usize, 2), unparsable);
    // A null counter is the "nobody is counting" case, and it must not trap.
    try std.testing.expectEqual(@as(?u64, null), maybeNum(.{ .string = "many" }, null));
}

// A count below zero, and a count spelled as a boolean or a container, are the
// case the whole function exists for: each of them used to read as a real zero
// and be folded over what an earlier frame had already billed, and
// `usage.total` is what the spend ceiling is checked against, so a run that had
// spent its budget read zero and kept going.
test "a usage count that is not a count is absent, not zero" {
    var unparsable: usize = 0;
    var items: std.json.Array = .init(std.testing.allocator);
    defer items.deinit();

    // None of these is a number, so none of them is a count, and none of them
    // is a mis-spelled one either: the counter stays where it was.
    try std.testing.expectEqual(@as(?u64, null), maybeNum(.{ .bool = true }, &unparsable));
    try std.testing.expectEqual(@as(?u64, null), maybeNum(.{ .array = items }, &unparsable));
    try std.testing.expectEqual(@as(?u64, null), maybeNum(.{ .integer = -1 }, &unparsable));
    // The same count spelled as a float reaches the other arm, so both
    // spellings are named here: a `-1.0` that read as zero would fold a zero
    // into the total the spend ceiling is checked against.
    try std.testing.expectEqual(@as(?u64, null), maybeNum(.{ .float = -1.0 }, &unparsable));
    try std.testing.expectEqual(@as(?u64, null), maybeNum(.{ .float = -0.5 }, &unparsable));
    // NaN fails every comparison, so it is absent here too rather than the
    // zero `lossyCast` would answer for it and fold over an earlier frame.
    try std.testing.expectEqual(@as(?u64, null), maybeNum(.{ .float = std.math.nan(f64) }, &unparsable));
    try std.testing.expectEqual(@as(usize, 0), unparsable);
    // A non-negative float truncates, the way the integer arm does.
    try std.testing.expectEqual(@as(?u64, 5), maybeNum(.{ .float = 5.9 }, &unparsable));

    // A count of zero is a count, and is folded in like any other.
    try std.testing.expectEqual(@as(?u64, 0), maybeNum(.{ .integer = 0 }, &unparsable));
    // The saturated float `numOrZero` is documented to answer stays a real number
    // here, so a provider quoting a huge count does not erase the total.
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), maybeNum(.{ .float = 1e30 }, &unparsable));

    // The `usize` reader over the same saturating value, whose whole reason to
    // exist is the 32-bit build that cannot hold the `u64` ceiling. The clamp
    // is the assertion there, and a build that trapped on it would be the bug
    // it prevents.
    try std.testing.expectEqual(@as(usize, 3), numCount(.{ .integer = 3 }));
    try std.testing.expectEqual(@as(usize, 0), numCount(null));
    try std.testing.expectEqual(@as(usize, 0), numCount(.{ .string = "many" }));
    const saturated: usize = std.math.cast(usize, std.math.maxInt(u64)) orelse std.math.maxInt(usize);
    try std.testing.expectEqual(saturated, numCount(.{ .float = 1e30 }));
}

// The three readers of a count answer differently on purpose, and agree on
// everything else: each of them had its own copy of the switch, and the copies
// disagreed about whether `" 5 "` was five.
test "every reader of a count reads a quoted number the same way" {
    const quoted: std.json.Value = .{ .string = " 5 \r\n" };
    try std.testing.expectEqual(@as(u64, 5), numOrZero(quoted));
    try std.testing.expectEqual(@as(?u64, 5), countArg(quoted));
    try std.testing.expectEqual(@as(?u64, 5), maybeNum(quoted, null));
    // A quoted number that is not one is null for the two that can say so, and
    // zero for the one that answers a total.
    const unquoted: std.json.Value = .{ .string = "many" };
    try std.testing.expectEqual(@as(u64, 0), numOrZero(unquoted));
    try std.testing.expectEqual(@as(?u64, null), countArg(unquoted));
    try std.testing.expectEqual(@as(?u64, null), maybeNum(unquoted, null));
}

// `numIndex` is the slot reader `applyCallDelta` sizes `calls` from, and its
// three answers are load-bearing in opposite directions: an absent or JSON
// null index means slot zero (providers omit it on a single-call stream),
// while a present-but-unusable index -- negative, fractional-negative, NaN,
// a bool, or past `usize` -- saturates to `maxInt(usize)` so the caller's
// `idx >= max_tool_calls` cap drops the fragment and counts it over-cap.
// Folding the second case into zero would land a bogus fragment's arguments
// on slot zero and glue them onto the first call; folding the first into
// saturation would drop every index-less single call. `countArg` is pinned
// above, but nothing pinned this dispatch itself, so swapping the two
// answers would pass every test that reads counts.
test "a call index that is absent means the first call; one that is unusable is over every cap" {
    try std.testing.expectEqual(@as(usize, 0), numIndex(null));
    try std.testing.expectEqual(@as(usize, 0), numIndex(.{ .null = {} }));
    try std.testing.expectEqual(@as(usize, 0), numIndex(.{ .integer = 0 }));
    try std.testing.expectEqual(@as(usize, 3), numIndex(.{ .integer = 3 }));
    try std.testing.expectEqual(@as(usize, 2), numIndex(.{ .string = "2" }));
    try std.testing.expectEqual(@as(usize, 5), numIndex(.{ .float = 5.9 }));
    const over = [_]std.json.Value{
        .{ .integer = -1 },
        .{ .float = -1.0 },
        .{ .float = -0.5 },
        .{ .float = std.math.nan(f64) },
        .{ .bool = true },
        .{ .string = "many" },
        .{ .string = "-1" },
        .{ .number_string = "18446744073709551616" },
    };
    for (over) |value| try std.testing.expectEqual(std.math.maxInt(usize), numIndex(value));
    // A huge but representable index stays huge: it is the cap in
    // `applyCallDelta`, not this reader, that refuses it.
    try std.testing.expectEqual(@as(usize, 1_000_000), numIndex(.{ .integer = 1_000_000 }));
}

// `keepChanged` owns the stream's repeated strings: an equal value keeps the
// existing allocation (providers repeat `model` on every chunk, so copying
// per frame is an allocation per chunk), a changed value copies before the
// old one is freed, and a frame that carried nothing leaves the field. The
// pointer assertions are the point: an implementation that copied on every
// call would still pass every value-only check in the stream tests while
// leaking the old allocation and paying the per-chunk copy, and one that
// freed before copying would leave a dangling field on allocation failure.
test "a repeated string keeps its copy; a changed one replaces it; an absent one leaves it" {
    const gpa = std.testing.allocator;
    var current: []u8 = &.{};
    defer if (current.len != 0) gpa.free(current);
    // Absent on an empty field: still empty, nothing allocated.
    try keepChanged(gpa, &current, null);
    try std.testing.expectEqual(@as(usize, 0), current.len);
    // First value: copied, and the copy is ours.
    try keepChanged(gpa, &current, "model-a");
    try std.testing.expectEqualStrings("model-a", current);
    const kept = current.ptr;
    // Same value again: the same allocation is kept.
    try keepChanged(gpa, &current, "model-a");
    try std.testing.expectEqualStrings("model-a", current);
    try std.testing.expectEqual(kept, current.ptr);
    // Absent again: left alone, allocation and all.
    try keepChanged(gpa, &current, null);
    try std.testing.expectEqual(kept, current.ptr);
    // A changed value replaces it.
    try keepChanged(gpa, &current, "model-b");
    try std.testing.expectEqualStrings("model-b", current);
    // An empty next is a real replacement (a blanked name), not an absence:
    // it releases the old copy, and `ownString` answers the shared empty
    // slice so the field reads empty without holding an allocation the
    // next change would leak.
    try keepChanged(gpa, &current, "");
    try std.testing.expectEqual(@as(usize, 0), current.len);
    try keepChanged(gpa, &current, "model-c");
    try std.testing.expectEqualStrings("model-c", current);
}

// A quoted count past the ceiling, or below zero, is no count: `std.json`
// keeps a bare integer that does not fit an `i64` as a `number_string`, so this
// arm is the only spelling that can carry one, and saturating it the way the
// float arm saturates would read `"-5"` (a line limit) as every line and an
// over-long digit string (a token total) as a bill at the ceiling.
test "a quoted count out of range is absent, not saturated" {
    try std.testing.expectEqual(@as(?u64, null), countArg(.{ .string = "-5" }));
    try std.testing.expectEqual(@as(?u64, null), countArg(.{ .number_string = "18446744073709551616" }));
    try std.testing.expectEqual(@as(?u64, null), maybeNum(.{ .string = "18446744073709551616" }, null));
    // In range, the quoted spelling still reads as the number it spells.
    try std.testing.expectEqual(@as(?u64, 5), countArg(.{ .string = "5" }));
}

// `str` backs every tool argument read, and a non-string there is a call that
// is missing the argument it needs, not a call whose argument is the number.
test "a string argument is read only from a string" {
    try std.testing.expectEqualStrings("x", str(.{ .string = "x" }).?);
    // An empty string is still the string the model sent, so a length check
    // that reads it as missing turns `""` into a refusal no path asked for.
    try std.testing.expectEqualStrings("", str(.{ .string = "" }).?);
    // Every other shape the wire can carry, including the two the string arm
    // is not the only candidate for: a number is what a bare `timeout` parses
    // to, and a container is what a nested argument arrives as.
    for ([_]std.json.Value{
        std.json.Value{ .integer = 3 },
        std.json.Value{ .float = 1.5 },
        std.json.Value{ .number_string = "3" },
        std.json.Value{ .bool = false },
        std.json.Value{ .null = {} },
        std.json.Value{ .array = std.json.Array.init(std.testing.allocator) },
        std.json.Value{ .object = .empty },
    }) |value| {
        try std.testing.expect(str(value) == null);
    }
    try std.testing.expect(str(null) == null);
}

// The escaper asks `utf8SequenceLen` what to copy, and 0 is the answer that
// turns a byte into U+FFFD. A bad lead byte, a truncated tail, an overlong
// encoding and a surrogate all have to read as 0 rather than as a length the
// copy would then trust.
test "a UTF-8 sequence is measured, or refused" {
    const cases = .{
        .{ "\x80", 0 },
        .{ "\xbf", 0 },
        .{ "\xc2", 0 },
        .{ "\xc2\x9b", 2 },
        .{ "\xe6\x97", 0 },
        .{ "\xe6\x97\xa5", 3 },
        .{ "\xf0\x9f", 0 },
        .{ "\xf0\x9f\x98", 0 },
        .{ "\xf0\x9f\x98\x80", 4 },
        // A lead byte promising five or six bytes is not a UTF-8 lead byte.
        .{ "\xf8\x88\x80\x80\x80", 0 },
        .{ "\xfc\x84\x80\x80\x80\x80", 0 },
        // Overlong: the same character spelled in more bytes than it needs.
        .{ "\xc0\xaf", 0 },
        .{ "\xe0\x80\xaf", 0 },
        // A surrogate half is not a character.
        .{ "\xed\xa0\x80", 0 },
    };
    inline for (cases) |c| try std.testing.expectEqual(c[1], utf8SequenceLen(c[0], 0));
}

// The usage line is read by name on a bill, so the five counters keep their
// positions: swapping any two of them reports one number under another's name
// and no other test here would notice.
test "the five usage counters are emitted in the order the wire names them" {
    var buf = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer buf.deinit();
    try buf.writer.print(usage_fields, .{ 1, 2, 3, 4, 5 });
    try std.testing.expectEqualStrings(
        "\"prompt_tokens\":1,\"cached_tokens\":2,\"completion_tokens\":3,\"reasoning_tokens\":4,\"total_tokens\":5",
        buf.written(),
    );
}

// The run total is what a session log and a status line report. A provider
// number beyond u64 saturates on the way in, and adding it to a total already
// near the ceiling must saturate too: a plain `+` would wrap to a small number
// and report a run that spent almost nothing.
test "a provider that reports no usage is priced by bytes for the spend ceiling" {
    // Reported total stands, whatever the byte count would say: estimating
    // over it would double-count.
    var reported: ChatResult = .{ .total_tokens = 42, .streamed = 9_000 };
    try std.testing.expectEqual(@as(u64, 42), Usage.billedTokens(&reported, 9_000));

    // No usage block: prompt bytes (the request as sent) plus response bytes,
    // at three bytes to a token, rounded up. Below the report it would
    // otherwise be zero and the ceiling would never fire.
    var silent: ChatResult = .{ .streamed = 300 };
    try std.testing.expectEqual(@as(u64, 100), Usage.billedTokens(&silent, 0));
    try std.testing.expectEqual(@as(u64, 200), Usage.billedTokens(&silent, 300));
    var two: ChatResult = .{ .streamed = 4 };
    try std.testing.expectEqual(@as(u64, 2), Usage.billedTokens(&two, 0));
    var tiny: ChatResult = .{ .streamed = 1 };
    try std.testing.expectEqual(@as(u64, 1), Usage.billedTokens(&tiny, 0));
    var nothing: ChatResult = .{};
    try std.testing.expectEqual(@as(u64, 0), Usage.billedTokens(&nothing, 0));
    // The ceiling division both estimates share: exact stays exact, a
    // remainder rounds up, and a zero divisor saturates instead of trapping.
    try std.testing.expectEqual(@as(u64, 2), ceilDiv(6, 3));
    try std.testing.expectEqual(@as(u64, 3), ceilDiv(7, 3));
    try std.testing.expectEqual(std.math.maxInt(u64), ceilDiv(7, 0));
}

test "a run total saturates instead of wrapping" {
    // Each counter in turn is taken to the ceiling and added ten more, because
    // a plain `+` on any one of them wraps to a small number and reports a run
    // that spent almost nothing. The four left alone have to come out as an
    // ordinary sum, so a saturating add that clamped every field fails here
    // rather than passing.
    const start = [5]u64{ 1, 10, 20, 30, 40 };
    const near = std.math.maxInt(u64) - 1;
    for (0..start.len) |over| {
        var before = start;
        before[over] = near;
        var usage: Usage = .{
            .prompt = before[0],
            .cached = before[1],
            .completion = before[2],
            .reasoning = before[3],
            .total = before[4],
        };
        var result: ChatResult = .{};
        switch (over) {
            0 => result.prompt_tokens = 10,
            1 => result.cached_tokens = 10,
            2 => result.completion_tokens = 10,
            3 => result.reasoning_tokens = 10,
            4 => result.total_tokens = 10,
            else => unreachable,
        }
        usage.add(&result);
        const got = [5]u64{ usage.prompt, usage.cached, usage.completion, usage.reasoning, usage.total };
        for (got, before) |value, was| {
            const expected: u64 = if (was == near) std.math.maxInt(u64) else was;
            try std.testing.expectEqual(expected, value);
        }
    }
}

test "standard finish_reason values intern with zero heap allocations and release cleanly" {
    const gpa = std.testing.allocator;
    // Standard literals must require zero heap allocations.
    var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    var res: ChatResult = .{};
    defer res.deinit(gpa);
    for (finish_reason_literals) |lit| {
        try keepChanged(failing.allocator(), &res.finish_reason, lit);
        try std.testing.expectEqualStrings(lit, res.finish_reason);
        try std.testing.expect(isInternedFinishReason(res.finish_reason));
    }
    // Transitioning interned -> custom heap-owned -> interned -> empty -> heap-duped standard literal.
    try keepChanged(gpa, &res.finish_reason, "custom_vendor_reason");
    try std.testing.expectEqualStrings("custom_vendor_reason", res.finish_reason);
    try std.testing.expect(!isInternedFinishReason(res.finish_reason));

    try keepChanged(failing.allocator(), &res.finish_reason, "stop");
    try std.testing.expectEqualStrings("stop", res.finish_reason);
    try std.testing.expect(isInternedFinishReason(res.finish_reason));

    try keepChanged(failing.allocator(), &res.finish_reason, "");
    try std.testing.expectEqual(@as(usize, 0), res.finish_reason.len);

    // Manually heap-duped "stop" lies outside the static pool and must be freed by deinit.
    res.finish_reason = try gpa.dupe(u8, "stop");
    try std.testing.expect(!isInternedFinishReason(res.finish_reason));
}

test "SIMD byte scanners agree with scalar predicates for every byte and lane position" {
    var buf: [simd_len * 2]u8 = undefined;
    for (0..256) |b_usize| {
        const b: u8 = @intCast(b_usize);
        for (0..simd_len) |pos| {
            @memset(&buf, 'a');
            buf[pos] = b;

            const want_json = if (json_literal_byte[b]) buf.len else pos;
            try std.testing.expectEqual(want_json, firstNonJsonLiteral(&buf, 0));

            const is_printable = b >= 0x20 and b < 0x7f;
            const want_print = if (is_printable) buf.len else pos;
            try std.testing.expectEqual(want_print, firstNonPrintable(&buf, 0, buf.len));

            const is_answer_safe = is_printable or b == '\n' or b == '\t' or b == '\r';
            const want_ans = if (is_answer_safe) buf.len else pos;
            try std.testing.expectEqual(want_ans, firstNonAnswerSafe(&buf, 0));
        }
    }
}
