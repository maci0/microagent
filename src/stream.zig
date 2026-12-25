//! Provider stream frames: the shapes a completion stream's `data:` payloads take, and the
//! folding of each one into the response a turn is built from, under the response and
//! tool-call ceilings. The network read loop that feeds it lives in `main.zig`.

const std = @import("std");

const chat_mod = @import("chat.zig");

/// Parallel tool calls accepted from one response; higher indices are dropped.
pub const max_tool_calls = 64;

/// Ceiling on what one response may add to the run: visible text, reasoning and the
/// arguments of its tool calls streamed in fragments. A provider that never
/// sends `[DONE]` would otherwise grow the run's memory for as long as it keeps
/// sending, and the caller chose the base url, not the server on the other end
/// of it. Well past any real completion. The argument half is one budget for
/// the whole response, not one per call: `max_tool_calls` calls at the ceiling
/// each is a gigabyte the run never asked for. A turn that reaches it is
/// reported on stderr, because the bytes past it are dropped rather than held.
pub const max_response_bytes = 16 * 1024 * 1024;

/// Why a stream that ended without `[DONE]` is not a finished turn, in the
/// words the operator reads. Null once the terminator has arrived, whatever the
/// turn holds. Separated from the stream loop so the rule is testable without
/// a provider on the other end of a socket.
pub fn truncatedNotice(
    arena: std.mem.Allocator,
    url: []const u8,
    done: bool,
    content_len: usize,
    calls_len: usize,
) ?[]const u8 {
    if (done) return null;
    return arena.print(
        "microagent: the completion stream from {s} ended without [DONE] after {d} byte(s) of " ++
            "content and {d} tool call(s); the turn is not complete",
        .{ url, content_len, calls_len },
    ) catch |err| blk: {
        // The fallback still names the truncation, but without its counts:
        // say on stderr that the detailed notice was not written, so the
        // short line cannot be read as the measured one.
        std.debug.print("microagent: the truncated-stream notice with its byte and tool-call counts could not be written ({s}); the short notice below decides the turn is incomplete but carries no counts\n", .{@errorName(err)});
        break :blk "microagent: the completion stream ended without [DONE]; the turn is not complete";
    };
}

/// What the filter below took out of one response, so the caller can say which
/// of the two reasons applied rather than reporting one number for both.
const DroppedCalls = struct {
    missing_id: usize = 0,
    missing_name: usize = 0,
    invalid_arguments: usize = 0,
    duplicate: usize = 0,

    pub fn unusable(self: DroppedCalls) usize {
        // Saturating: a count that wrapped would read as fewer dropped calls
        // than the stream carried, and past the cap is still past it.
        return self.missing_id +| self.missing_name +| self.invalid_arguments;
    }
};

/// Explain rejected calls without printing their arguments.
pub fn droppedCallNotice(arena: std.mem.Allocator, url: []const u8, dropped: DroppedCalls, over_cap_fragments: usize) ?[]const u8 {
    const count = dropped.unusable();
    if (count == 0 and over_cap_fragments == 0) return null;
    const suffix = "they are not dispatched, and the model is asked again without them";
    // The detailed notice above each short fallback names its counts; when
    // the arena cannot write it, the fallback still decides the calls are
    // not dispatched, but names that loss on stderr so the short line
    // cannot be read as the measured one.
    if (count == 0) return arena.print("microagent: the completion stream from {s} carried {d} tool-call fragment(s) past the {d}-call limit; " ++ suffix, .{
        url, over_cap_fragments, max_tool_calls,
    }) catch |err| blk: {
        std.debug.print("microagent: the over-cap tool-call notice with its fragment count could not be written ({s}); the short notice below decides those calls are not dispatched but carries no counts\n", .{@errorName(err)});
        break :blk "microagent: some tool calls were past the parallel-call limit; they are not dispatched";
    };
    const reasons = "microagent: {d} tool call(s) rejected (missing id: {d}, missing name: {d}, invalid arguments: {d}) from {s}";
    if (over_cap_fragments == 0) return arena.print(reasons ++ "; " ++ suffix, .{
        count, dropped.missing_id, dropped.missing_name, dropped.invalid_arguments, url,
    }) catch |err| blk: {
        std.debug.print("microagent: the rejected tool-call notice with its per-reason counts could not be written ({s}); the short notice below decides those calls are not dispatched but carries no counts\n", .{@errorName(err)});
        break :blk "microagent: some tool calls could not be dispatched; the model is asked again without them";
    };
    return arena.print(reasons ++ "; {d} additional tool-call fragment(s) were past the {d}-call limit; " ++ suffix, .{
        count, dropped.missing_id, dropped.missing_name, dropped.invalid_arguments, url, over_cap_fragments, max_tool_calls,
    }) catch |err| blk: {
        std.debug.print("microagent: the rejected tool-call notice with its per-reason counts could not be written ({s}); the short notice below decides those calls are not dispatched but carries no counts\n", .{@errorName(err)});
        break :blk "microagent: some tool calls could not be dispatched; the model is asked again without them";
    };
}

/// Skip slots that exist only because a provider used a later index. Reject
/// actual calls that cannot be paired with a result or have invalid arguments,
/// because sending them back would make the next request invalid.
///
/// A second call carrying an id the response already carried is dropped for the
/// other reason. The stream is the transport this program does not control: a
/// relay that reconnects replays from the last event it saw, a proxy that retries
/// a chunk re-sends it, and a provider that restarts a call after a dropped
/// connection delivers it again under the next index. Every such delivery is
/// at-least-once, and the id is the only thing in it that says the call is one
/// the run has already got. Dispatching both runs the tool twice over the same
/// arguments, which for `bash` is the command twice and for `write` and `edit` a
/// second pass over a file the first pass already changed. The first is kept, so
/// the assistant message names each call once and the tool results still pair
/// one to one, which is what the next request needs anyway.
///
/// Two calls with the same id and the same index are not this case: they are one
/// call whose fragments arrived twice, which `applyCallDelta` folds into the one
/// slot that index names. What lands here is the same id under two indexes.
///
/// Returns what it took out, one reason at a time: a call the run cannot carry
/// outright, and a second delivery of one it already has.
pub fn keepRunnableCalls(gpa: std.mem.Allocator, calls: *std.ArrayList(chat_mod.ToolCall)) DroppedCalls {
    var dropped: DroppedCalls = .{};
    var kept: usize = 0;
    for (calls.items) |*call| {
        if (!call.received) continue;
        if (call.id.len == 0) {
            dropped.missing_id +|= 1;
        } else if (call.name.len == 0) {
            dropped.missing_name +|= 1;
        } else if (indexOfCallId(calls.items[0..kept], call.id) != null) {
            dropped.duplicate +|= 1;
        } else if (!argumentsAreAnObject(gpa, call.args.items)) {
            dropped.invalid_arguments +|= 1;
        } else {
            calls.items[kept] = call.*;
            kept += 1;
            continue;
        }
        if (call.id.len != 0) gpa.free(call.id);
        if (call.name.len != 0) gpa.free(call.name);
        call.args.deinit(gpa);
    }
    calls.shrinkRetainingCapacity(kept);
    return dropped;
}

fn indexOfCallId(calls: []const chat_mod.ToolCall, id: []const u8) ?usize {
    for (calls, 0..) |call, i| {
        if (std.mem.eql(u8, call.id, id)) return i;
    }
    return null;
}

inline fn isJsonSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

/// Scans forward from `start` for any byte that ends or complicates an ASCII
/// JSON string: `"`, `\`, `< 0x20` (unescaped control), or `>= 0x80` (non-ASCII).
inline fn scanAsciiJsonString(s: []const u8, start: usize) usize {
    var i = start;
    const Vec = @Vector(16, u8);
    const IVec = @Vector(16, i8);
    const quote_v: Vec = @splat('"');
    const slash_v: Vec = @splat('\\');
    const ctrl_v: IVec = @splat(0x20);
    while (i + 16 <= s.len) : (i += 16) {
        const chunk: Vec = s[i..][0..16].*;
        const sv: IVec = @bitCast(chunk);
        const mask: u16 = @bitCast((sv < ctrl_v) | (chunk == quote_v) | (chunk == slash_v));
        if (mask != 0) return i + @ctz(mask);
    }
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '"' or c == '\\' or c < 0x20 or c >= 0x80) return i;
    }
    return i;
}

/// Advances `*pos` past a strict RFC 8259 JSON number. Returns false on syntax error.
inline fn skipJsonNumber(s: []const u8, pos: *usize) bool {
    var i = pos.*;
    if (i < s.len and s[i] == '-') i += 1;
    if (i >= s.len) return false;
    if (s[i] == '0') {
        i += 1;
    } else if (s[i] >= '1' and s[i] <= '9') {
        i += 1;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
    } else {
        return false;
    }
    if (i < s.len and s[i] == '.') {
        i += 1;
        if (i >= s.len or s[i] < '0' or s[i] > '9') return false;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        if (i >= s.len or s[i] < '0' or s[i] > '9') return false;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
    }
    pos.* = i;
    return true;
}

const ValidateResult = enum { valid, invalid, fallback };

/// Validates a JSON object (starting at `{` and ending at `}`) using a fixed
/// 64-level stack with zero heap allocations. Falls back to `std.json.validate`
/// only for `\uXXXX` escapes, non-ASCII UTF-8 bytes, or nesting deeper than 64.
fn validateJsonObjectStack(s: []const u8) ValidateResult {
    const Container = enum { object, array };
    const State = enum { expect_value, expect_key_or_end, expect_key, expect_colon, expect_comma_or_end };
    var stack: [64]Container = undefined;
    var depth: usize = 0;
    var pos: usize = 0;
    var state: State = .expect_value;

    while (true) {
        while (pos < s.len and isJsonSpace(s[pos])) pos += 1;
        switch (state) {
            .expect_key_or_end => {
                if (pos >= s.len) return .invalid;
                if (s[pos] == '}') {
                    pos += 1;
                    depth -= 1;
                    if (depth == 0) break;
                    state = .expect_comma_or_end;
                    continue;
                }
                state = .expect_key;
            },
            .expect_key => {
                if (pos >= s.len or s[pos] != '"') return .invalid;
                pos += 1;
                while (true) {
                    pos = scanAsciiJsonString(s, pos);
                    if (pos >= s.len) return .invalid;
                    const c = s[pos];
                    if (c == '"') {
                        pos += 1;
                        break;
                    }
                    if (c == '\\') {
                        pos += 1;
                        if (pos >= s.len) return .invalid;
                        switch (s[pos]) {
                            '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => pos += 1,
                            'u' => return .fallback,
                            else => return .invalid,
                        }
                    } else if (c >= 0x80) {
                        return .fallback;
                    } else {
                        return .invalid;
                    }
                }
                state = .expect_colon;
            },
            .expect_colon => {
                if (pos >= s.len or s[pos] != ':') return .invalid;
                pos += 1;
                state = .expect_value;
            },
            .expect_comma_or_end => {
                if (pos >= s.len) return .invalid;
                const c = s[pos];
                if (c == ',') {
                    pos += 1;
                    state = if (stack[depth - 1] == .object) .expect_key else .expect_value;
                } else if ((c == '}' and stack[depth - 1] == .object) or (c == ']' and stack[depth - 1] == .array)) {
                    pos += 1;
                    depth -= 1;
                    if (depth == 0) break;
                } else {
                    return .invalid;
                }
            },
            .expect_value => {
                if (pos >= s.len) return .invalid;
                switch (s[pos]) {
                    '{' => {
                        if (depth >= stack.len) return .fallback;
                        stack[depth] = .object;
                        depth += 1;
                        pos += 1;
                        state = .expect_key_or_end;
                    },
                    '[' => {
                        if (depth >= stack.len) return .fallback;
                        stack[depth] = .array;
                        depth += 1;
                        pos += 1;
                        while (pos < s.len and isJsonSpace(s[pos])) pos += 1;
                        if (pos < s.len and s[pos] == ']') {
                            pos += 1;
                            depth -= 1;
                            if (depth == 0) break;
                            state = .expect_comma_or_end;
                        } else {
                            state = .expect_value;
                        }
                    },
                    '"' => {
                        pos += 1;
                        while (true) {
                            pos = scanAsciiJsonString(s, pos);
                            if (pos >= s.len) return .invalid;
                            const c = s[pos];
                            if (c == '"') {
                                pos += 1;
                                break;
                            }
                            if (c == '\\') {
                                pos += 1;
                                if (pos >= s.len) return .invalid;
                                switch (s[pos]) {
                                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => pos += 1,
                                    'u' => return .fallback,
                                    else => return .invalid,
                                }
                            } else if (c >= 0x80) {
                                return .fallback;
                            } else {
                                return .invalid;
                            }
                        }
                        if (depth == 0) break;
                        state = .expect_comma_or_end;
                    },
                    't' => {
                        if (s.len - pos < 4 or !std.mem.eql(u8, s[pos .. pos + 4], "true")) return .invalid;
                        pos += 4;
                        if (depth == 0) break;
                        state = .expect_comma_or_end;
                    },
                    'f' => {
                        if (s.len - pos < 5 or !std.mem.eql(u8, s[pos .. pos + 5], "false")) return .invalid;
                        pos += 5;
                        if (depth == 0) break;
                        state = .expect_comma_or_end;
                    },
                    'n' => {
                        if (s.len - pos < 4 or !std.mem.eql(u8, s[pos .. pos + 4], "null")) return .invalid;
                        pos += 4;
                        if (depth == 0) break;
                        state = .expect_comma_or_end;
                    },
                    '-', '0'...'9' => {
                        if (!skipJsonNumber(s, &pos)) return .invalid;
                        if (depth == 0) break;
                        state = .expect_comma_or_end;
                    },
                    else => return .invalid,
                }
            },
        }
    }
    return if (pos == s.len) .valid else .invalid;
}

/// Whether a call's streamed arguments are an object, which is the only thing
/// the OpenAI-shaped completions API accepts in `arguments` and the only thing
/// `runTool` dispatches. A stream that was cut mid-argument is a prefix such as
/// `{"command": "ls -`, and sending it on turns every later request into a 400.
fn argumentsAreAnObject(gpa: std.mem.Allocator, args: []const u8) bool {
    if (args.len == 0) return false;
    var first: usize = 0;
    while (first < args.len and isJsonSpace(args[first])) first += 1;
    if (first == args.len or args[first] != '{') return false;
    var last: usize = args.len;
    while (last > first and isJsonSpace(args[last - 1])) last -= 1;
    if (args[last - 1] != '}') return false;
    const trimmed = args[first..last];
    return switch (validateJsonObjectStack(trimmed)) {
        .valid => true,
        .invalid => false,
        .fallback => std.json.validate(gpa, trimmed) catch false,
    };
}

/// Whether the bytes a slot already holds end a whole object. A fragment
/// only resets a slot when what the slot holds is already whole, so this is
/// the only question the per-fragment path asks, and walking only the
/// trailing whitespace run costs a JSON validation of the whole fragment on
/// none of the frames that re-announce an id. `keepRunnableCalls` still
/// validates each call's arguments whole before anything is dispatched.
fn heldIsWholeObject(held: []const u8) bool {
    // A held buffer ending in whitespace after `}` is still a whole object:
    // a provider that pads its arguments with a trailing space records that
    // whole object, and a repeated delivery of it must reset the slot rather
    // than glue a second copy onto the first and lose the call. The walk
    // below stops at the first non-space byte from the end, which for the
    // common case (a whole object ending in `}`) is the last byte.
    var last: usize = held.len;
    while (last > 0 and (held[last - 1] == ' ' or held[last - 1] == '\t' or held[last - 1] == '\r' or held[last - 1] == '\n')) last -= 1;
    return last != 0 and held[last - 1] == '}' and held[0] == '{';
}

/// The frame shapes `applyFrame` reads, declared so the common frame parses
/// without building a `std.json.Value` tree.
///
/// A stream sends one frame per token. The declared parse is the faster of
/// the two (`bench/instructions.baseline` records the content-frame row it
/// gates, on the machine and toolchain that file names); the generic parse
/// it replaces measured roughly 7,200 retired instructions a frame against
/// roughly 4,100 for this one when the shapes were introduced, on that
/// machine. Every field the generic path reads is named here, all three
/// cached-token spellings included, and the counters stay `Value` so
/// `chat_mod.num` reads them exactly as it did before.
const StreamFrame = struct {
    // Usage normally arrives once, so keep its counters off the per-token record.
    usage: ?*UsageFrame = null,
    // Keep the usual single choice inline. Empty and multi-choice arrays use the generic parse.
    choices: [1]Choice = .{.{}},
    @"error": ?*std.json.Value = null,
    // What the provider says answered. Absent on a frame that omits them, which
    // is the rule `recordServed` follows: an earlier frame's value
    // stands rather than a later frame's absence emptying the field.
    model: ?[]const u8 = null,
    system_fingerprint: ?[]const u8 = null,

    const Choice = struct {
        // Read as a Value so a reason that is not a string leaves the last one
        // standing here, exactly as `chat_mod.str` leaves it on the generic path,
        // rather than failing the parse and taking the slow one.
        finish_reason: ?*std.json.Value = null,
        delta: ?Delta = null,
    };
    const Delta = struct {
        content: ?[]const u8 = null,
        reasoning_content: ?[]const u8 = null,
        tool_calls: ?[]const CallDelta = null,
    };
    const CallDelta = struct {
        index: std.json.Value = .null,
        id: ?[]const u8 = null,
        function: ?CallFunction = null,
    };
    const CallFunction = struct {
        name: ?[]const u8 = null,
        arguments: ?[]const u8 = null,
    };
    const UsageFrame = struct {
        prompt_tokens: std.json.Value = .null,
        completion_tokens: std.json.Value = .null,
        total_tokens: std.json.Value = .null,
        prompt_cache_hit_tokens: std.json.Value = .null,
        cache_read_input_tokens: std.json.Value = .null,
        completion_tokens_details: ?Details = null,
        prompt_tokens_details: ?Details = null,
        const Details = struct {
            reasoning_tokens: std.json.Value = .null,
            cached_tokens: std.json.Value = .null,
        };
    };
};

/// Why the provider stopped, on the last frame that carries it. `length` means
/// the response was cut at `max_tokens`; the caller says so rather than
/// appending a prefix of an answer as if it were the whole one.
///
/// Both parse paths land it before the delta, because a frame may carry the
/// reason with no delta beside it.
///
/// A gateway repeats the reason on every chunk, and the field is owned, so
/// copying it unconditionally is a dupe and a free per frame to hold bytes that
/// did not move. `keepChanged` is the same rule `recordServed` follows for the
/// two fields above it.
fn applyFinishReason(gpa: std.mem.Allocator, result: *chat_mod.ChatResult, value: ?std.json.Value) !void {
    try chat_mod.keepChanged(gpa, &result.finish_reason, chat_mod.str(value));
}

/// What a frame said went wrong, as the one line a note carries: the code the
/// provider gave and the message under it, or whichever of the two it sent, and
/// a placeholder for a frame that reported a failure and named no reason. The
/// first report is the one kept: a provider that reports the same failure in
/// every frame after it says it once, and the first is the cause.
///
/// The bytes are the provider's, so they are copied into this run rather than
/// read out of the frame's own arena, and the caller prints them through the
/// same escaping as any other provider text.
fn noteStreamError(gpa: std.mem.Allocator, result: *chat_mod.ChatResult, value: ?std.json.Value) !void {
    // The first report is the one kept, so a frame past it folds nothing:
    // testing that before the absent/null spellings keeps the common frame
    // (no error yet, no error field) to one field test. Same three returns,
    // reordered; the reads below run only where one of them let the frame
    // through.
    if (result.stream_error.len != 0) return;
    const v = value orelse return;
    if (v == .null) return;
    var code: ?[]const u8 = null;
    var message: ?[]const u8 = null;
    if (v == .object) {
        code = chat_mod.str(v.object.get("code"));
        message = chat_mod.str(v.object.get("message"));
    } else if (chat_mod.str(v)) |text| {
        // Some gateways send the failure as the member's own value rather than
        // as an object under it.
        message = text;
    }
    const text: []const u8 = message orelse code orelse "the provider reported an error and named no reason";
    result.stream_error = if (message != null and code != null)
        try gpa.print("{s}: {s}", .{ code.?, message.? })
    else
        try chat_mod.ownString(gpa, text);
}

const FastUsage = struct {
    prompt: ?u64 = null,
    completion: ?u64 = null,
    total: ?u64 = null,
    reasoning: ?u64 = null,
    cached: ?u64 = null,
    cache_hit: ?u64 = null,
    cache_read: ?u64 = null,
};

const FastCallDelta = struct {
    index: ?i64 = null,
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
};

const FastFrame = struct {
    model: ?[]const u8 = null,
    system_fingerprint: ?[]const u8 = null,
    has_usage: bool = false,
    usage: FastUsage = undefined,
    has_choice: bool = false,
    finish_reason: ?[]const u8 = null,
    has_delta: bool = false,
    content: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    tool_calls_len: usize = 0,
    tool_calls: [8]FastCallDelta = undefined,
};

const FastFrameParser = struct {
    s: []const u8,
    pos: usize = 0,
    unescape_buf: *[1024]u8,
    unescape_pos: usize = 0,

    const Error = error{Fallback};

    inline fn skipWs(self: *FastFrameParser) void {
        while (self.pos < self.s.len and isJsonSpace(self.s[self.pos])) self.pos += 1;
    }

    inline fn expectByte(self: *FastFrameParser, b: u8) Error!void {
        if (self.pos >= self.s.len or self.s[self.pos] != b) return error.Fallback;
        self.pos += 1;
    }

    inline fn expectNull(self: *FastFrameParser) Error!void {
        if (self.s.len - self.pos < 4 or !std.mem.eql(u8, self.s[self.pos .. self.pos + 4], "null"))
            return error.Fallback;
        self.pos += 4;
    }

    inline fn parseKey(self: *FastFrameParser) Error![]const u8 {
        if (self.pos >= self.s.len or self.s[self.pos] != '"') return error.Fallback;
        self.pos += 1;
        const start = self.pos;
        const end = scanAsciiJsonString(self.s, start);
        if (end >= self.s.len or self.s[end] != '"') return error.Fallback;
        self.pos = end + 1;
        return self.s[start..end];
    }

    fn parseOptionalString(self: *FastFrameParser) Error!?[]const u8 {
        if (self.pos >= self.s.len) return error.Fallback;
        const first = self.s[self.pos];
        if (first == 'n') {
            try self.expectNull();
            return null;
        }
        if (first != '"') return error.Fallback;
        self.pos += 1;
        const start = self.pos;
        var cur = scanAsciiJsonString(self.s, start);
        if (cur >= self.s.len) return error.Fallback;
        if (self.s[cur] == '"') {
            self.pos = cur + 1;
            return self.s[start..cur];
        }
        if (self.s[cur] != '\\') return error.Fallback;

        const out_start = self.unescape_pos;
        var out_pos = out_start;
        const prefix_len = cur - start;
        if (prefix_len > self.unescape_buf.len - out_pos) return error.Fallback;
        @memcpy(self.unescape_buf[out_pos..][0..prefix_len], self.s[start..cur]);
        out_pos += prefix_len;

        // Tight scalar unescape loop: tool-call argument JSON fragments have
        // short 1..8 byte runs between `\"` escapes, so copying inline avoids
        // repeated SIMD setup and memcpy calls per escape.
        const s = self.s;
        const out = self.unescape_buf;
        while (true) {
            cur += 1;
            if (cur >= s.len) return error.Fallback;
            const decoded: u8 = switch (s[cur]) {
                '"' => '"',
                '\\' => '\\',
                '/' => '/',
                'b' => 0x08,
                'f' => 0x0c,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => return error.Fallback,
            };
            if (out_pos >= out.len) return error.Fallback;
            out[out_pos] = decoded;
            out_pos += 1;
            cur += 1;

            while (cur < s.len) : (cur += 1) {
                const c = s[cur];
                if (c == '"') {
                    self.pos = cur + 1;
                    self.unescape_pos = out_pos;
                    return out[out_start..out_pos];
                }
                if (c == '\\') break;
                if (c < 0x20 or c >= 0x80) return error.Fallback;
                if (out_pos >= out.len) return error.Fallback;
                out[out_pos] = c;
                out_pos += 1;
            } else return error.Fallback;
        }
    }

    fn parseOptionalU64(self: *FastFrameParser) Error!?u64 {
        if (self.pos >= self.s.len) return error.Fallback;
        const c = self.s[self.pos];
        if (c == 'n') {
            try self.expectNull();
            return null;
        }
        if (c == '0') {
            self.pos += 1;
            if (self.pos < self.s.len) {
                const next = self.s[self.pos];
                if ((next >= '0' and next <= '9') or next == '.' or next == 'e' or next == 'E')
                    return error.Fallback;
            }
            return 0;
        }
        if (c < '1' or c > '9') return error.Fallback;
        var val: u64 = c - '0';
        self.pos += 1;
        while (self.pos < self.s.len) {
            const d = self.s[self.pos];
            if (d >= '0' and d <= '9') {
                const mul = @mulWithOverflow(val, 10);
                if (mul[1] != 0) return error.Fallback;
                const add = @addWithOverflow(mul[0], @as(u64, d - '0'));
                if (add[1] != 0) return error.Fallback;
                val = add[0];
                self.pos += 1;
            } else if (d == '.' or d == 'e' or d == 'E') {
                return error.Fallback;
            } else {
                break;
            }
        }
        return val;
    }

    fn skipString(self: *FastFrameParser) Error!void {
        if (self.pos >= self.s.len or self.s[self.pos] != '"') return error.Fallback;
        self.pos += 1;
        while (true) {
            self.pos = scanAsciiJsonString(self.s, self.pos);
            if (self.pos >= self.s.len) return error.Fallback;
            const c = self.s[self.pos];
            if (c == '"') {
                self.pos += 1;
                return;
            }
            if (c == '\\') {
                self.pos += 1;
                if (self.pos >= self.s.len) return error.Fallback;
                switch (self.s[self.pos]) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => self.pos += 1,
                    else => return error.Fallback,
                }
            } else {
                return error.Fallback;
            }
        }
    }

    fn skipValue(self: *FastFrameParser, depth: u8) Error!void {
        if (depth > 32 or self.pos >= self.s.len) return error.Fallback;
        switch (self.s[self.pos]) {
            '"' => try self.skipString(),
            '{' => {
                self.pos += 1;
                self.skipWs();
                if (self.pos < self.s.len and self.s[self.pos] == '}') {
                    self.pos += 1;
                    return;
                }
                while (true) {
                    try self.skipString();
                    self.skipWs();
                    try self.expectByte(':');
                    self.skipWs();
                    try self.skipValue(depth + 1);
                    self.skipWs();
                    if (self.pos < self.s.len and self.s[self.pos] == ',') {
                        self.pos += 1;
                        self.skipWs();
                    } else {
                        try self.expectByte('}');
                        return;
                    }
                }
            },
            '[' => {
                self.pos += 1;
                self.skipWs();
                if (self.pos < self.s.len and self.s[self.pos] == ']') {
                    self.pos += 1;
                    return;
                }
                while (true) {
                    try self.skipValue(depth + 1);
                    self.skipWs();
                    if (self.pos < self.s.len and self.s[self.pos] == ',') {
                        self.pos += 1;
                        self.skipWs();
                    } else {
                        try self.expectByte(']');
                        return;
                    }
                }
            },
            't' => {
                if (self.s.len - self.pos < 4 or !std.mem.eql(u8, self.s[self.pos .. self.pos + 4], "true"))
                    return error.Fallback;
                self.pos += 4;
            },
            'f' => {
                if (self.s.len - self.pos < 5 or !std.mem.eql(u8, self.s[self.pos .. self.pos + 5], "false"))
                    return error.Fallback;
                self.pos += 5;
            },
            'n' => try self.expectNull(),
            '-', '0'...'9' => {
                if (!skipJsonNumber(self.s, &self.pos)) return error.Fallback;
            },
            else => return error.Fallback,
        }
    }

    fn parseUsageDetails(self: *FastFrameParser, target_key: []const u8, out: *?u64) Error!void {
        if (self.pos >= self.s.len) return error.Fallback;
        if (self.s[self.pos] == 'n') {
            try self.expectNull();
            out.* = null;
            return;
        }
        try self.expectByte('{');
        self.skipWs();
        out.* = null;
        if (self.pos < self.s.len and self.s[self.pos] == '}') {
            self.pos += 1;
            return;
        }
        while (true) {
            const key = try self.parseKey();
            self.skipWs();
            try self.expectByte(':');
            self.skipWs();
            if (std.mem.eql(u8, key, target_key)) {
                out.* = try self.parseOptionalU64();
            } else {
                try self.skipValue(0);
            }
            self.skipWs();
            if (self.pos < self.s.len and self.s[self.pos] == ',') {
                self.pos += 1;
                self.skipWs();
            } else {
                try self.expectByte('}');
                return;
            }
        }
    }

    fn parseUsage(self: *FastFrameParser, frame: *FastFrame) Error!void {
        frame.has_usage = false;
        frame.usage = .{};
        if (self.pos >= self.s.len) return error.Fallback;
        if (self.s[self.pos] == 'n') {
            try self.expectNull();
            return;
        }
        try self.expectByte('{');
        self.skipWs();
        frame.has_usage = true;
        if (self.pos < self.s.len and self.s[self.pos] == '}') {
            self.pos += 1;
            return;
        }
        while (true) {
            const key = try self.parseKey();
            self.skipWs();
            try self.expectByte(':');
            self.skipWs();
            switch (key.len) {
                12 => {
                    if (std.mem.eql(u8, key, "total_tokens")) {
                        frame.usage.total = try self.parseOptionalU64();
                    } else try self.skipValue(0);
                },
                13 => {
                    if (std.mem.eql(u8, key, "prompt_tokens")) {
                        frame.usage.prompt = try self.parseOptionalU64();
                    } else try self.skipValue(0);
                },
                17 => {
                    if (std.mem.eql(u8, key, "completion_tokens")) {
                        frame.usage.completion = try self.parseOptionalU64();
                    } else try self.skipValue(0);
                },
                21 => {
                    if (std.mem.eql(u8, key, "prompt_tokens_details")) {
                        try self.parseUsageDetails("cached_tokens", &frame.usage.cached);
                    } else try self.skipValue(0);
                },
                23 => {
                    if (std.mem.eql(u8, key, "prompt_cache_hit_tokens")) {
                        frame.usage.cache_hit = try self.parseOptionalU64();
                    } else if (std.mem.eql(u8, key, "cache_read_input_tokens")) {
                        frame.usage.cache_read = try self.parseOptionalU64();
                    } else try self.skipValue(0);
                },
                25 => {
                    if (std.mem.eql(u8, key, "completion_tokens_details")) {
                        try self.parseUsageDetails("reasoning_tokens", &frame.usage.reasoning);
                    } else try self.skipValue(0);
                },
                else => try self.skipValue(0),
            }
            self.skipWs();
            if (self.pos < self.s.len and self.s[self.pos] == ',') {
                self.pos += 1;
                self.skipWs();
            } else {
                try self.expectByte('}');
                return;
            }
        }
    }

    fn parseCallFunction(self: *FastFrameParser, tc: *FastCallDelta) Error!void {
        tc.name = null;
        tc.arguments = null;
        if (self.pos >= self.s.len) return error.Fallback;
        if (self.s[self.pos] == 'n') {
            try self.expectNull();
            return;
        }
        try self.expectByte('{');
        self.skipWs();
        if (self.pos < self.s.len and self.s[self.pos] == '}') {
            self.pos += 1;
            return;
        }
        while (true) {
            const key = try self.parseKey();
            self.skipWs();
            try self.expectByte(':');
            self.skipWs();
            switch (key.len) {
                4 => {
                    if (std.mem.eql(u8, key, "name")) {
                        tc.name = try self.parseOptionalString();
                    } else try self.skipValue(0);
                },
                9 => {
                    if (std.mem.eql(u8, key, "arguments")) {
                        tc.arguments = try self.parseOptionalString();
                    } else try self.skipValue(0);
                },
                else => try self.skipValue(0),
            }
            self.skipWs();
            if (self.pos < self.s.len and self.s[self.pos] == ',') {
                self.pos += 1;
                self.skipWs();
            } else {
                try self.expectByte('}');
                return;
            }
        }
    }

    fn parseToolCall(self: *FastFrameParser) Error!FastCallDelta {
        try self.expectByte('{');
        self.skipWs();
        var tc: FastCallDelta = .{};
        if (self.pos < self.s.len and self.s[self.pos] == '}') {
            self.pos += 1;
            return tc;
        }
        while (true) {
            const key = try self.parseKey();
            self.skipWs();
            try self.expectByte(':');
            self.skipWs();
            switch (key.len) {
                2 => {
                    if (std.mem.eql(u8, key, "id")) {
                        tc.id = try self.parseOptionalString();
                    } else try self.skipValue(0);
                },
                5 => {
                    if (std.mem.eql(u8, key, "index")) {
                        if (try self.parseOptionalU64()) |n| {
                            if (n > std.math.maxInt(i64)) return error.Fallback;
                            tc.index = @intCast(n);
                        } else {
                            tc.index = null;
                        }
                    } else try self.skipValue(0);
                },
                8 => {
                    if (std.mem.eql(u8, key, "function")) {
                        try self.parseCallFunction(&tc);
                    } else try self.skipValue(0);
                },
                else => try self.skipValue(0),
            }
            self.skipWs();
            if (self.pos < self.s.len and self.s[self.pos] == ',') {
                self.pos += 1;
                self.skipWs();
            } else {
                try self.expectByte('}');
                return tc;
            }
        }
    }

    fn parseToolCalls(self: *FastFrameParser, frame: *FastFrame) Error!void {
        frame.tool_calls_len = 0;
        if (self.pos >= self.s.len) return error.Fallback;
        if (self.s[self.pos] == 'n') {
            try self.expectNull();
            return;
        }
        try self.expectByte('[');
        self.skipWs();
        if (self.pos < self.s.len and self.s[self.pos] == ']') {
            self.pos += 1;
            return;
        }
        while (true) {
            if (frame.tool_calls_len >= frame.tool_calls.len) return error.Fallback;
            frame.tool_calls[frame.tool_calls_len] = try self.parseToolCall();
            frame.tool_calls_len += 1;
            self.skipWs();
            if (self.pos < self.s.len and self.s[self.pos] == ',') {
                self.pos += 1;
                self.skipWs();
            } else {
                try self.expectByte(']');
                return;
            }
        }
    }

    fn parseDelta(self: *FastFrameParser, frame: *FastFrame) Error!void {
        frame.has_delta = false;
        frame.content = null;
        frame.reasoning_content = null;
        frame.tool_calls_len = 0;
        if (self.pos >= self.s.len) return error.Fallback;
        if (self.s[self.pos] == 'n') {
            try self.expectNull();
            return;
        }
        try self.expectByte('{');
        self.skipWs();
        frame.has_delta = true;
        if (self.pos < self.s.len and self.s[self.pos] == '}') {
            self.pos += 1;
            return;
        }
        while (true) {
            const key = try self.parseKey();
            self.skipWs();
            try self.expectByte(':');
            self.skipWs();
            switch (key.len) {
                7 => {
                    if (std.mem.eql(u8, key, "content")) {
                        frame.content = try self.parseOptionalString();
                    } else try self.skipValue(0);
                },
                10 => {
                    if (std.mem.eql(u8, key, "tool_calls")) {
                        try self.parseToolCalls(frame);
                    } else try self.skipValue(0);
                },
                17 => {
                    if (std.mem.eql(u8, key, "reasoning_content")) {
                        frame.reasoning_content = try self.parseOptionalString();
                    } else try self.skipValue(0);
                },
                else => try self.skipValue(0),
            }
            self.skipWs();
            if (self.pos < self.s.len and self.s[self.pos] == ',') {
                self.pos += 1;
                self.skipWs();
            } else {
                try self.expectByte('}');
                return;
            }
        }
    }

    fn parseFirstChoice(self: *FastFrameParser, frame: *FastFrame) Error!void {
        try self.expectByte('{');
        self.skipWs();
        frame.has_choice = true;
        if (self.pos < self.s.len and self.s[self.pos] == '}') {
            self.pos += 1;
            return;
        }
        while (true) {
            const key = try self.parseKey();
            self.skipWs();
            try self.expectByte(':');
            self.skipWs();
            switch (key.len) {
                5 => {
                    if (std.mem.eql(u8, key, "delta")) {
                        try self.parseDelta(frame);
                    } else try self.skipValue(0);
                },
                13 => {
                    if (std.mem.eql(u8, key, "finish_reason")) {
                        frame.finish_reason = try self.parseOptionalString();
                    } else try self.skipValue(0);
                },
                else => try self.skipValue(0),
            }
            self.skipWs();
            if (self.pos < self.s.len and self.s[self.pos] == ',') {
                self.pos += 1;
                self.skipWs();
            } else {
                try self.expectByte('}');
                return;
            }
        }
    }

    fn parseChoices(self: *FastFrameParser, frame: *FastFrame) Error!void {
        frame.has_choice = false;
        frame.finish_reason = null;
        frame.has_delta = false;
        frame.content = null;
        frame.reasoning_content = null;
        frame.tool_calls_len = 0;
        try self.expectByte('[');
        self.skipWs();
        if (self.pos < self.s.len and self.s[self.pos] == ']') {
            self.pos += 1;
            return;
        }
        try self.parseFirstChoice(frame);
        self.skipWs();
        while (self.pos < self.s.len and self.s[self.pos] == ',') {
            self.pos += 1;
            self.skipWs();
            try self.skipValue(0);
            self.skipWs();
        }
        try self.expectByte(']');
    }

    fn parseRoot(self: *FastFrameParser, frame: *FastFrame) Error!void {
        self.skipWs();
        try self.expectByte('{');
        self.skipWs();
        // Initialize only the active header fields instead of `frame.* = .{}` so
        // LLVM does not emit a `memset` across the entire struct (usage + tool_calls).
        frame.model = null;
        frame.system_fingerprint = null;
        frame.has_usage = false;
        frame.has_choice = false;
        frame.finish_reason = null;
        frame.has_delta = false;
        frame.content = null;
        frame.reasoning_content = null;
        frame.tool_calls_len = 0;
        if (self.pos < self.s.len and self.s[self.pos] == '}') {
            self.pos += 1;
        } else {
            while (true) {
                const key = try self.parseKey();
                self.skipWs();
                try self.expectByte(':');
                self.skipWs();
                switch (key.len) {
                    5 => {
                        if (std.mem.eql(u8, key, "model")) {
                            frame.model = try self.parseOptionalString();
                        } else if (std.mem.eql(u8, key, "usage")) {
                            try self.parseUsage(frame);
                        } else if (std.mem.eql(u8, key, "error")) {
                            try self.expectNull();
                        } else {
                            try self.skipValue(0);
                        }
                    },
                    7 => {
                        if (std.mem.eql(u8, key, "choices")) {
                            try self.parseChoices(frame);
                        } else {
                            try self.skipValue(0);
                        }
                    },
                    18 => {
                        if (std.mem.eql(u8, key, "system_fingerprint")) {
                            frame.system_fingerprint = try self.parseOptionalString();
                        } else {
                            try self.skipValue(0);
                        }
                    },
                    else => try self.skipValue(0),
                }
                self.skipWs();
                if (self.pos < self.s.len and self.s[self.pos] == ',') {
                    self.pos += 1;
                    self.skipWs();
                } else {
                    try self.expectByte('}');
                    break;
                }
            }
        }
        self.skipWs();
        if (self.pos != self.s.len) return error.Fallback;
    }
};

fn applyFastUsage(result: *chat_mod.ChatResult, u: FastUsage) void {
    if (u.prompt) |v| {
        result.prompt_tokens = v;
        result.prompt_reported = true;
    }
    if (u.completion) |v| {
        result.completion_tokens = v;
        result.completion_reported = true;
    }
    if (u.total) |v| {
        if (v != 0) {
            result.total_tokens = v;
            result.total_from_provider = true;
        }
    }
    if (u.reasoning) |v| result.reasoning_tokens = v;
    const cached_absent = u.cached == null and u.cache_hit == null and u.cache_read == null;
    if (result.total_from_provider and cached_absent) return;
    if (cached_absent) {
        if (!result.total_from_provider)
            result.total_tokens = result.prompt_tokens +| result.completion_tokens;
        return;
    }
    var frame_cached: ?u64 = null;
    if (u.cached) |v| {
        if (v != 0) frame_cached = v;
    }
    if (frame_cached == null) {
        if (u.cache_hit) |v| {
            if (v != 0) frame_cached = v;
        }
    }
    if (frame_cached == null) {
        if (u.cache_read) |v| {
            if (v != 0) frame_cached = v;
        }
    }
    if (frame_cached) |v| result.cached_tokens = v;
    if (!result.total_from_provider)
        result.total_tokens = result.prompt_tokens +| result.completion_tokens;
}

/// Folds one frame through the declared shapes. False means the frame did not
/// fit them and nothing was applied, so the caller parses it the long way.
fn applyDeclared(
    scratch: std.mem.Allocator,
    gpa: std.mem.Allocator,
    stripped: []const u8,
    result: *chat_mod.ChatResult,
    calls: *std.ArrayList(chat_mod.ToolCall),
    unparsable: *usize,
) !bool {
    // Single-pass, zero-allocation fast path for standard ASCII SSE frames.
    // Mutations are committed only after validating the closing `}` + EOF; any
    // non-ASCII byte, `\uXXXX` escape, unusual type, or syntax error falls back
    // cleanly to `std.json.parseFromSliceLeaky` below.
    var unescape_buf: [1024]u8 = undefined;
    var fast_parser: FastFrameParser = .{ .s = stripped, .unescape_buf = &unescape_buf };
    var ff: FastFrame = undefined;
    if (fast_parser.parseRoot(&ff)) |_| {
        if (ff.model != null or ff.system_fingerprint != null)
            try chat_mod.recordServed(gpa, result, ff.model, ff.system_fingerprint);
        if (ff.has_usage) applyFastUsage(result, ff.usage);
        if (!ff.has_choice) return true;
        if (ff.finish_reason) |fr| try chat_mod.keepChanged(gpa, &result.finish_reason, fr);
        if (!ff.has_delta) return true;
        if (ff.reasoning_content) |text| try appendReasoning(gpa, text, result);
        if (ff.content) |text| try appendStreamed(gpa, text, result);
        if (ff.tool_calls_len != 0) {
            for (ff.tool_calls[0..ff.tool_calls_len]) |tc| {
                const idx: usize = if (tc.index) |n|
                    (if (n >= 0) std.math.cast(usize, n) orelse std.math.maxInt(usize) else std.math.maxInt(usize))
                else
                    0;
                try applyCallDeltaIdx(gpa, idx, tc.id, tc.name, tc.arguments, result, calls);
            }
        }
        return true;
    } else |_| {}

    return applyDeclaredSlow(scratch, gpa, stripped, result, calls, unparsable);
}

noinline fn applyDeclaredSlow(
    scratch: std.mem.Allocator,
    gpa: std.mem.Allocator,
    stripped: []const u8,
    result: *chat_mod.ChatResult,
    calls: *std.ArrayList(chat_mod.ToolCall),
    unparsable: *usize,
) !bool {
    @branchHint(.cold);
    // A frame the shapes cannot hold is the slow path's job. An allocation that
    // failed is not a frame that would not parse, so it is not answered with
    // "that is not JSON": the run cannot pay for another parse, and the two
    // failures leave the run in very different states. Leaky, because the
    // caller resets `scratch` after every frame: the arena `parseFromSlice`
    // wraps around it was one more allocator per frame and nothing freed it.
    const frame = std.json.parseFromSliceLeaky(StreamFrame, scratch, stripped, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };

    try chat_mod.recordServed(gpa, result, frame.model, frame.system_fingerprint);
    if (frame.@"error") |e| try noteStreamError(gpa, result, e.*);

    if (frame.usage) |u| {
        applyUsage(result, .{
            .prompt = u.prompt_tokens,
            .completion = u.completion_tokens,
            .total = u.total_tokens,
            .reasoning = if (u.completion_tokens_details) |d| d.reasoning_tokens else null,
            .cached = if (u.prompt_tokens_details) |d| d.cached_tokens else null,
            .cache_hit = u.prompt_cache_hit_tokens,
            .cache_read = u.cache_read_input_tokens,
        }, unparsable);
    }
    const choice = frame.choices[0];
    if (choice.finish_reason) |r| try applyFinishReason(gpa, result, r.*);
    const delta = choice.delta orelse return true;

    if (delta.reasoning_content) |text| try appendReasoning(gpa, text, result);
    if (delta.content) |text| try appendStreamed(gpa, text, result);
    if (delta.tool_calls) |tcs| {
        for (tcs) |tc| {
            const f = tc.function;
            const name = if (f) |v| v.name else null;
            const args = if (f) |v| v.arguments else null;
            try applyCallDelta(gpa, tc.index, tc.id, name, args, result, calls);
        }
    }
    return true;
}

/// One frame's usage block, read the same way whichever parse produced it. A
/// counter a frame did not carry stays absent, so a later frame that omits it
/// leaves the count an earlier one set rather than reading as zero tokens.
const UsageFields = struct {
    prompt: ?std.json.Value = null,
    completion: ?std.json.Value = null,
    total: ?std.json.Value = null,
    reasoning: ?std.json.Value = null,
    cached: ?std.json.Value = null,
    cache_hit: ?std.json.Value = null,
    cache_read: ?std.json.Value = null,
};

// The seven counters above are spelled out once per parse: `applyDeclared`
// reads them off `StreamFrame.UsageFrame`, `applyFrame` off the generic parse.
// A spelling added to one and not the other is a counter a provider's own
// field is counted under on the fast path and not on the slow one, and a frame
// only takes the slow path when the fast one refused it wholesale, so no
// existing test sees both spellings of the same frame.
test "the declared and generic parses count usage the same way" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    const Counters = struct {
        prompt: u64,
        completion: u64,
        total: u64,
        reasoning: u64,
        cached: u64,
    };
    const counters = struct {
        fn of(result: *const chat_mod.ChatResult) Counters {
            return .{
                .prompt = result.prompt_tokens,
                .completion = result.completion_tokens,
                .total = result.total_tokens,
                .reasoning = result.reasoning_tokens,
                .cached = result.cached_tokens,
            };
        }
    }.of;

    // Every spelling of a cached count the three providers send, so the one
    // field with three names is the one under test. The counts each one folds
    // to are spelled beside it: two results that both stayed at zero agree
    // with each other and prove nothing, so every counter is pinned here.
    const cases = [_]struct { usage: []const u8, want: Counters }{
        .{
            .usage =
            \\{"prompt_tokens":11,"completion_tokens":22,"total_tokens":33,"completion_tokens_details":{"reasoning_tokens":44},"prompt_tokens_details":{"cached_tokens":55}}
            ,
            .want = .{ .prompt = 11, .completion = 22, .total = 33, .reasoning = 44, .cached = 55 },
        },
        .{
            .usage =
            \\{"prompt_tokens":11,"completion_tokens":22,"prompt_cache_hit_tokens":66}
            ,
            // No total of the provider's, so the sum of the parts stands in.
            .want = .{ .prompt = 11, .completion = 22, .total = 33, .reasoning = 0, .cached = 66 },
        },
        .{
            .usage =
            \\{"prompt_tokens":11,"completion_tokens":22,"cache_read_input_tokens":77}
            ,
            .want = .{ .prompt = 11, .completion = 22, .total = 33, .reasoning = 0, .cached = 77 },
        },
        .{
            .usage =
            \\{"prompt_tokens":11,"completion_tokens":22,"total_tokens":0}
            ,
            // A total of 0 is not a total the provider stands behind, so the
            // sum of the parts stands in for it on both paths.
            .want = .{ .prompt = 11, .completion = 22, .total = 33, .reasoning = 0, .cached = 0 },
        },
    };

    for (cases) |case| {
        const usage = case.usage;
        var results: [2]chat_mod.ChatResult = .{ .{}, .{} };
        // `choices` spelled as something the declared shapes refuse is what
        // sends the second frame down the generic parse; the usage block
        // beside it is the same object both paths read.
        var declared_buf: [512]u8 = undefined;
        var generic_buf: [512]u8 = undefined;
        const declared = try std.mem.print(&declared_buf, "{{\"usage\":{s},\"choices\":[{{}}]}}", .{usage});
        const generic = try std.mem.print(&generic_buf, "{{\"usage\":{s},\"choices\":\"none\"}}", .{usage});
        for ([_][]const u8{ declared, generic }, 0..) |payload, which| {
            var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
            defer chat_mod.deinitCalls(gpa, &calls);
            var unparsable: usize = 0;
            try applyFrame(arena, arena, payload, &results[which], &calls, &unparsable);
            try std.testing.expectEqual(@as(usize, 0), unparsable);
        }
        try std.testing.expectEqual(case.want, counters(&results[0]));
        try std.testing.expectEqual(case.want, counters(&results[1]));
    }
}

// A fractional float counter names no whole count: truncating it would bill
// `5.9` as five and fold `0.9` as a real zero over an earlier frame, so both
// parse paths refuse it (counted unparsable, earlier count standing) while an
// integral float (`5.0`) keeps the reader's answer.
test "a fractional usage count is absent, not truncated" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    for ([_][]const u8{
        "{\"usage\":{\"prompt_tokens\":5.9,\"completion_tokens\":22,\"total_tokens\":100.9},\"choices\":[]}",
        "{\"usage\":{\"prompt_tokens\":5.9,\"completion_tokens\":22,\"total_tokens\":100.9},\"choices\":\"none\"}",
    }) |payload| {
        var result: chat_mod.ChatResult = .{};
        defer result.deinit(gpa);
        var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
        defer chat_mod.deinitCalls(gpa, &calls);
        var unparsable: usize = 0;
        try applyFrame(arena, arena, payload, &result, &calls, &unparsable);
        // Both fractional counters refused; the integral one stands and the
        // summed total is the completion part alone.
        try std.testing.expectEqual(@as(usize, 2), unparsable);
        try std.testing.expectEqual(@as(u64, 0), result.prompt_tokens);
        try std.testing.expectEqual(@as(u64, 22), result.completion_tokens);
        try std.testing.expectEqual(@as(u64, 22), result.total_tokens);
        try std.testing.expect(!result.total_from_provider);
    }

    // An integral float is a count, on either path.
    var result: chat_mod.ChatResult = .{};
    defer result.deinit(gpa);
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    defer chat_mod.deinitCalls(gpa, &calls);
    var unparsable: usize = 0;
    try applyFrame(arena, arena, "{\"usage\":{\"prompt_tokens\":5.0,\"completion_tokens\":22.0,\"total_tokens\":27.0},\"choices\":[]}", &result, &calls, &unparsable);
    try std.testing.expectEqual(@as(usize, 0), unparsable);
    try std.testing.expectEqual(@as(u64, 5), result.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 27), result.total_tokens);

    // The quoted spelling of the same numbers reads identically: "5.0"
    // is five, "100.9" is refused and counted, earlier count standing.
    var quoted: chat_mod.ChatResult = .{};
    defer quoted.deinit(gpa);
    var qcalls: std.ArrayList(chat_mod.ToolCall) = .empty;
    defer chat_mod.deinitCalls(gpa, &qcalls);
    var q_unparsable: usize = 0;
    try applyFrame(arena, arena, "{\"usage\":{\"prompt_tokens\":\"5.0\",\"completion_tokens\":\"22\",\"total_tokens\":\"100.9\"},\"choices\":[]}", &quoted, &qcalls, &q_unparsable);
    try std.testing.expectEqual(@as(usize, 1), q_unparsable);
    try std.testing.expectEqual(@as(u64, 5), quoted.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 22), quoted.completion_tokens);
    try std.testing.expectEqual(@as(u64, 27), quoted.total_tokens);

    // A leading-point quoted spelling is the same number bare: ".0" is
    // the zero bare `0.0` folds as, not a fractional count refused beside
    // it, and ".9" is refused exactly as bare `0.9` is.
    var dotted: chat_mod.ChatResult = .{};
    defer dotted.deinit(gpa);
    var dcalls: std.ArrayList(chat_mod.ToolCall) = .empty;
    defer chat_mod.deinitCalls(gpa, &dcalls);
    var d_unparsable: usize = 0;
    try applyFrame(arena, arena, "{\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":\"22\",\"total_tokens\":\"33\"},\"choices\":[]}", &dotted, &dcalls, &d_unparsable);
    try applyFrame(arena, arena, "{\"usage\":{\"prompt_tokens\":\".0\"},\"choices\":[]}", &dotted, &dcalls, &d_unparsable);
    try std.testing.expectEqual(@as(usize, 0), dotted.prompt_tokens);
    try std.testing.expectEqual(@as(usize, 0), d_unparsable);
    try applyFrame(arena, arena, "{\"usage\":{\"prompt_tokens\":\".9\"},\"choices\":[]}", &dotted, &dcalls, &d_unparsable);
    try std.testing.expectEqual(@as(usize, 0), dotted.prompt_tokens);
    try std.testing.expectEqual(@as(usize, 1), d_unparsable);

    // An integral quoted spelling past `u64` names no count the reader
    // can hold, exactly as the bare integer arm refuses one past its
    // ceiling: it is refused and counted once, not saturated to the
    // ceiling a bare maximal float is saturated to.
    var huge: chat_mod.ChatResult = .{};
    defer huge.deinit(gpa);
    var hcalls: std.ArrayList(chat_mod.ToolCall) = .empty;
    defer chat_mod.deinitCalls(gpa, &hcalls);
    var h_unparsable: usize = 0;
    try applyFrame(arena, arena, "{\"usage\":{\"prompt_tokens\":\"18446744073709551616.0\"},\"choices\":[]}", &huge, &hcalls, &h_unparsable);
    try std.testing.expectEqual(@as(u64, 0), huge.prompt_tokens);
    try std.testing.expectEqual(@as(usize, 1), h_unparsable);
}

/// Folds one frame's usage block into the run's counters. Cached prompt tokens
/// arrive in the three spellings providers actually send: the OpenAI and
/// OpenRouter one, DeepSeek's native one, and Anthropic's.
///
/// A provider that sends no total has it summed from the parts, because a
/// reader that divides tokens by elapsed time reads a missing field as a run
/// that cost nothing. The same reason keeps a frame that carries one counter
/// from reading as a run of zero for the rest: a stream that spreads its usage
/// over several frames, or spells a total in one and the parts in another, is
/// folded counter by counter rather than replaced field by field.
///
/// A counter the frame spelled as a string and that is not a number is counted
/// in `unparsable` and left where it was, rather than folded in as a zero: the
/// count the run then reports is the one the provider really sent, and the
/// frames whose counters it could not read are named on stderr.
/// Whether a usage counter's spelling carries no count at all: absent, or
/// JSON null, which is how the declared shapes spell an omitted counter
/// inside its optional. Any other value — a number, or a string spelling
/// one — is present, and `maybeNum` reads it below exactly as before.
fn usageAbsent(v: ?std.json.Value) bool {
    const value = v orelse return true;
    return value == .null;
}

/// A usage counter spelled as a fractional float names no whole count:
/// `maybeNum` truncates it (`5.9` to 5, `0.9` to 0), so a total a frame
/// spelled `100.9` would fold under a spend ceiling of 100 and a part
/// spelled `0.9` would fold as a real zero over an earlier frame's count.
/// Integral floats keep the reader's answer, as an integral index does in
/// `applyCallDelta`; a fractional one is refused and counted unparsable
/// below, leaving the count an earlier frame billed standing.
fn usageCount(v: ?std.json.Value, unparsable: *usize) ?u64 {
    // Absent and JSON null answer null in both readers below, verbatim:
    // `maybeNum` returns null for a missing optional and for `.null`
    // (`countArg`'s null arm), and the float arm does not run on either.
    // Spelling that here keeps the parse-and-count for the common frame —
    // a stream sends usage on few frames — from paying two reader calls
    // per absent counter to learn it.
    if (usageAbsent(v)) return null;
    if (v) |value| switch (value) {
        // Finite as well as integral and non-negative: `@floor(inf) ==
        // inf` holds, so the integral test alone passes Infinity on to
        // the saturating reader, where it folds as a count at the `u64`
        // ceiling for a frame that carried none. NaN already fails the
        // `f >= 0` test; infinity needs the finiteness test.
        .float => |f| if (!(f >= 0 and std.math.isFinite(f) and @floor(f) == f)) {
            unparsable.* +|= 1;
            return null;
        },
        // The quoted spelling names no more a whole count than the value
        // bare: `countArg`'s string arm (`parseInt`) refuses every
        // fraction, integral or not, so without this arm `"5.0"` read as
        // absent where bare `5.0` reads as five. An integral quoted
        // decimal reads as its whole part; a fractional one is refused
        // and counted, exactly as the bare float above.
        .string, .number_string => |s| {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (quotedDecimal(trimmed)) |dec| {
                if (!dec.integral) {
                    unparsable.* +|= 1;
                    return null;
                }
                return std.fmt.parseInt(u64, dec.whole, 10) catch {
                    unparsable.* +|= 1;
                    return null;
                };
            }
            // No decimal point: the plain spelling below is the whole
            // answer (parseInt on this same trim is maybeNum/countArg's
            // string arm, its refusal counted once), so fall through to
            // return that answer here rather than re-trimming and
            // re-parsing in maybeNum.
            return std.fmt.parseInt(u64, trimmed, 10) catch {
                unparsable.* +|= 1;
                return null;
            };
        },
        else => {},
    };
    return chat_mod.maybeNum(v, unparsable);
}

/// A plain decimal spelling `digits.digits` (whole part may be empty):
/// whether it is integral (fraction all zero) and the whole-part digits,
/// with an empty whole part spelling zero, as bare `0.0` does. Anything
/// else (sign, exponent, no point) is left to `maybeNum`/`countArg`.
fn quotedDecimal(s: []const u8) ?struct { whole: []const u8, integral: bool } {
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse return null;
    const whole = s[0..dot];
    const frac = s[dot + 1 ..];
    if (frac.len == 0) return null;
    for (whole) |c| if (!std.ascii.isDigit(c)) return null;
    // An empty whole part is zero, not a missing part: ".0" is integral
    // exactly as bare `0.0` is, and ".9" is fractional exactly as `0.9`.
    var integral: bool = true;
    for (frac) |c| {
        if (!std.ascii.isDigit(c)) return null;
        if (c != '0') integral = false;
    }
    // "-0.9" etc.: a leading '-' makes whole fail the digit scan, so a
    // signed spelling returns null here; "-1.0" whole="-1" fails the
    // digit scan -> null -> maybeNum refuses as unparsable anyway, same
    // outcome.
    return .{ .whole = if (whole.len == 0) "0" else whole, .integral = integral };
}

fn applyUsage(result: *chat_mod.ChatResult, u: UsageFields, unparsable: *usize) void {
    if (usageCount(u.prompt, unparsable)) |v| {
        result.prompt_tokens = v;
        result.prompt_reported = true;
    }
    if (usageCount(u.completion, unparsable)) |v| {
        result.completion_tokens = v;
        result.completion_reported = true;
    }
    if (usageCount(u.total, unparsable)) |v| {
        // A zero is not a total the provider stands behind: it is the field
        // left where it started, and the sum below is what stands in for it.
        // A stream that spells a real total and closes with the counter at its
        // default keeps the real one, exactly as the cached counter below
        // does, because the field is only ever written with a count the
        // provider stood behind.
        if (v != 0) {
            result.total_tokens = v;
            result.total_from_provider = true;
        }
    }
    if (usageCount(u.reasoning, unparsable)) |v| result.reasoning_tokens = v;
    // With no cached spelling carrying a count, the only writes left below
    // are `cached_tokens` (from a spelling that is absent) and the summed
    // total (already settled once a provider total stands, per the guarded
    // sum at the end of this function). So a frame past that point with none
    // of the three spellings present folds nothing further, whatever its
    // parts say. Each spelling is still ranked and read within a frame that
    // carries one, exactly as below.
    // The absent test covers both spellings: the generic path's missing
    // optional, and the declared shapes' JSON null inside one. A spelling
    // carrying a count (number, or a string that spells one) is not absent
    // and still folds below.
    const cached_absent = usageAbsent(u.cached) and usageAbsent(u.cache_hit) and usageAbsent(u.cache_read);
    if (result.total_from_provider and cached_absent) {
        // No cached spelling to fold and no sum to recompute: the counters
        // above are the whole of this frame.
        return;
    }
    // All three cached spellings absent: the ranked reads below each
    // answer null for an absent spelling, so `frame_cached` stays null
    // and the only write left is the summed total at the end — owed
    // exactly when no provider total stands, which is the case the
    // guard above did not return on. Fold that sum here and stop,
    // rather than ranking three reads that cannot answer.
    if (cached_absent) {
        if (!result.total_from_provider)
            result.total_tokens = result.prompt_tokens +| result.completion_tokens;
        return;
    }
    // The three spellings are ranked within the frame, not against the folded
    // total, so a frame carrying none of them leaves what the earlier frames
    // billed. A zero is the field left where it started rather than a count
    // the provider stands behind, the same reason a zero total is summed from
    // the parts above: a stream that spreads its usage over frames and closes
    // with the counter at its default reported no cached prompt for a run the
    // provider served out of its cache.
    var frame_cached: ?u64 = null;
    // Each spelling is read only until the ranking reaches one carrying a
    // count. A spelling past that rank is not read at all, so an unparsable
    // spelling there does not count in `unparsable`: within one frame the
    // three names are one counter, and the ranked name is the one read.
    if (usageCount(u.cached, unparsable)) |v| {
        if (v != 0) frame_cached = v;
    }
    if (frame_cached == null) {
        if (usageCount(u.cache_hit, unparsable)) |v| {
            if (v != 0) frame_cached = v;
        }
    }
    if (frame_cached == null) {
        if (usageCount(u.cache_read, unparsable)) |v| {
            if (v != 0) frame_cached = v;
        }
    }
    if (frame_cached) |v| result.cached_tokens = v;
    // A provider that has sent no total of its own gets the sum of the parts
    // recomputed on every frame, so a stream that splits the parts across
    // frames reports what all of them add up to rather than the first frame's
    // half of it.
    if (!result.total_from_provider)
        result.total_tokens = result.prompt_tokens +| result.completion_tokens;
}

/// The one response cap, applied to whichever stream a fragment arrived on.
/// `max_response_bytes` bounds a whole response rather than each stream in it,
/// so answer text, reasoning and every call's arguments share one budget; two copies
/// of this arithmetic is two places for the ceiling to be read at half of.
///
/// A fragment that fits whole is `clamp` returning it, spelled here so the
/// common case walks no tail; a spent cap keeps nothing and still reports
/// the drop. Every other fragment — the cut `clamp` walks back over — goes
/// through `clamp` unchanged.
fn clampToResponseCap(result: *chat_mod.ChatResult, text: []const u8) []const u8 {
    const room = max_response_bytes -| result.streamed;
    // The cap is spent: `clamp` at 0 keeps nothing and reports the drop.
    // An empty fragment drops nothing. A room of 1 still goes through
    // `clamp`, which walks back over a cut character.
    if (room == 0) {
        if (text.len != 0) result.dropped = true;
        return text[0..0];
    }
    // Fitting whole in the room is `clamp` returning the fragment, spelled
    // out so it owes `clamp` no call.
    if (text.len <= room) {
        result.streamed +|= text.len;
        return text;
    }
    const kept = chat_mod.clamp(text, room);
    if (kept.len != text.len) result.dropped = true;
    result.streamed +|= kept.len;
    return kept;
}

/// Inline fixed-length literal byte comparison without out-of-line `mem.eql` calls.
/// Caller must ensure `p` points to at least `lit.len` readable bytes.
inline fn eqlLit(comptime lit: []const u8, p: [*]const u8) bool {
    if (lit.len == 0) return true;
    if (lit.len == 1) return p[0] == lit[0];
    if (lit.len == 2) {
        const a: u16 = @bitCast(p[0..2].*);
        const b: u16 = comptime @bitCast(lit[0..2].*);
        return a == b;
    }
    if (lit.len == 3) {
        const a: u16 = @bitCast(p[0..2].*);
        const b: u16 = comptime @bitCast(lit[0..2].*);
        return a == b and p[2] == lit[2];
    }
    if (lit.len == 4) {
        const a: u32 = @bitCast(p[0..4].*);
        const b: u32 = comptime @bitCast(lit[0..4].*);
        return a == b;
    }
    if (lit.len <= 7) {
        const a0: u32 = @bitCast(p[0..4].*);
        const b0: u32 = comptime @bitCast(lit[0..4].*);
        const a1: u32 = @bitCast(p[lit.len - 4 ..][0..4].*);
        const b1: u32 = comptime @bitCast(lit[lit.len - 4 ..][0..4].*);
        return ((a0 ^ b0) | (a1 ^ b1)) == 0;
    }
    if (lit.len == 8) {
        const a: u64 = @bitCast(p[0..8].*);
        const b: u64 = comptime @bitCast(lit[0..8].*);
        return a == b;
    }
    if (lit.len <= 15) {
        const a0: u64 = @bitCast(p[0..8].*);
        const b0: u64 = comptime @bitCast(lit[0..8].*);
        const a1: u64 = @bitCast(p[lit.len - 8 ..][0..8].*);
        const b1: u64 = comptime @bitCast(lit[lit.len - 8 ..][0..8].*);
        return ((a0 ^ b0) | (a1 ^ b1)) == 0;
    }
    const V16 = @Vector(16, u8);
    if (lit.len == 16) {
        const a: V16 = p[0..16].*;
        const b: V16 = comptime lit[0..16].*;
        return @as(u16, @bitCast(a == b)) == 0xFFFF;
    }
    if (lit.len <= 31) {
        const a0: V16 = p[0..16].*;
        const b0: V16 = comptime lit[0..16].*;
        const a1: V16 = p[lit.len - 16 ..][0..16].*;
        const b1: V16 = comptime lit[lit.len - 16 ..][0..16].*;
        return @as(u16, @bitCast((a0 == b0) & (a1 == b1))) == 0xFFFF;
    }
    comptime var off: usize = 0;
    inline while (off + 16 <= lit.len) : (off += 16) {
        const a: V16 = p[off..][0..16].*;
        const b: V16 = comptime lit[off..][0..16].*;
        if (@as(u16, @bitCast(a == b)) != 0xFFFF) return false;
    }
    if (lit.len % 16 != 0) {
        const a: V16 = p[lit.len - 16 ..][0..16].*;
        const b: V16 = comptime lit[lit.len - 16 ..][0..16].*;
        if (@as(u16, @bitCast(a == b)) != 0xFFFF) return false;
    }
    return true;
}

/// Fast inline copy for short slices (1..16 bytes) without an out-of-line `memcpy` call.
inline fn copyFast(dst: [*]u8, src: []const u8) void {
    const n = src.len;
    if (n <= 16) {
        if (n >= 8) {
            dst[0..8].* = src[0..8].*;
            dst[n - 8 ..][0..8].* = src[n - 8 ..][0..8].*;
        } else if (n >= 4) {
            dst[0..4].* = src[0..4].*;
            dst[n - 4 ..][0..4].* = src[n - 4 ..][0..4].*;
        } else if (n >= 2) {
            dst[0..2].* = src[0..2].*;
            dst[n - 1] = src[n - 1];
        } else if (n == 1) {
            dst[0] = src[0];
        }
        return;
    }
    @memcpy(dst[0..n], src);
}

fn appendStreamed(gpa: std.mem.Allocator, text: []const u8, result: *chat_mod.ChatResult) !void {
    if (text.len == 0) return;
    if (result.streamed <= max_response_bytes and
        text.len <= max_response_bytes - result.streamed and
        result.content.capacity - result.content.items.len >= text.len)
    {
        result.streamed += text.len;
        const old_len = result.content.items.len;
        result.content.items.len = old_len + text.len;
        copyFast(result.content.items.ptr + old_len, text);
        return;
    }
    return appendStreamedSlow(gpa, text, result);
}

noinline fn appendStreamedSlow(gpa: std.mem.Allocator, text: []const u8, result: *chat_mod.ChatResult) !void {
    @branchHint(.cold);
    const kept = clampToResponseCap(result, text);
    if (kept.len == 0) return;
    if (result.content.capacity - result.content.items.len < kept.len) {
        const needed = result.content.items.len + kept.len;
        if (result.content.capacity >= 64 * 1024) {
            const step: usize = 64 * 1024;
            const target = ((needed + step - 1) / step) * step;
            try result.content.ensureTotalCapacityPrecise(gpa, @min(target, max_response_bytes));
        } else {
            try result.content.ensureUnusedCapacity(gpa, kept.len);
        }
    }
    result.content.appendSliceAssumeCapacity(kept);
}

fn appendReasoning(gpa: std.mem.Allocator, text: []const u8, result: *chat_mod.ChatResult) !void {
    result.has_reasoning_content = true;
    // Same empty-append skip as `appendStreamed`: a spent cap makes every
    // later reasoning fragment empty.
    const kept = clampToResponseCap(result, text);
    if (kept.len == 0) return;
    try result.reasoning_content.ensureUnusedCapacity(gpa, kept.len);
    result.reasoning_content.appendSliceAssumeCapacity(kept);
}

test "reasoning_content is retained silently on both parse paths under the shared byte cap" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    for ([_][]const u8{ "null", "5" }) |usage| {
        var result: chat_mod.ChatResult = .{};
        defer result.deinit(gpa);
        var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
        defer chat_mod.deinitCalls(gpa, &calls);
        var unparsable: usize = 0;
        for ([_][]const u8{ "null", "\"\"", "\"think \\\"first\\\"\\n\"", "\"日本\"" }, 0..) |piece, i| {
            const frame = try scratch.allocator().print("{{\"usage\":{s},\"choices\":[{{\"delta\":{{\"reasoning_content\":{s}}}}}]}}", .{ usage, piece });
            try applyFrame(scratch.allocator(), gpa, frame, &result, &calls, &unparsable);
            try std.testing.expectEqual(i != 0, result.has_reasoning_content);
        }
        try std.testing.expectEqualStrings("think \"first\"\n日本", result.reasoning_content.items);
        try std.testing.expectEqual(@as(usize, 0), result.content.items.len);
        try std.testing.expectEqual(@as(usize, 0), unparsable);
        try std.testing.expectEqual(result.reasoning_content.items.len, result.streamed);
        result.streamed = max_response_bytes - 1;
        try appendReasoning(gpa, "ab", &result);
        try std.testing.expect(result.dropped);
        try std.testing.expectEqual(max_response_bytes, result.streamed);
        try appendStreamed(gpa, "answer", &result);
        try std.testing.expectEqual(@as(usize, 0), result.content.items.len);
    }
}

/// Folds one streamed fragment of a tool call into `calls`, growing it to the
/// fragment's index. `index` is read as a Value, so an index a frame spelled
/// unusually is read as a count rather than failing the parse and taking the
/// whole frame down the generic path.
fn applyCallDelta(
    gpa: std.mem.Allocator,
    index: std.json.Value,
    id: ?[]const u8,
    name: ?[]const u8,
    args: ?[]const u8,
    result: *chat_mod.ChatResult,
    calls: *std.ArrayList(chat_mod.ToolCall),
) !void {
    // `numIndex` clamps rather than casting: a provider index beyond what a
    // `usize` holds, or below zero, saturates, so the cap below sees it and
    // drops the call instead of the cast trapping or wrapping. The index
    // sizes `calls`, so it is capped before it can ask for billions of empty
    // slots. The cap is counted rather than applied quietly: a response
    // asking for more parallel calls than the run dispatches has the rest
    // dropped, and the assistant message the provider reads next names only
    // the ones that were kept, so the count is what says what happened to
    // them.
    //
    // A fractional float index names no slot either: `numIndex` reads its
    // integer part, so `0.9` would glue its fragments onto slot 0 and `1.9`
    // onto slot 1. An integral float (`1.0`, `1e30`) keeps the reader's
    // answer. A fraction that is not finite-floored to an integer is not an
    // index a provider meant.
    // The quoted spelling's trim and decimal scan are asked once per
    // fragment: the fractional test and the slot below read the same
    // trimmed spelling, so scanning it twice paid two trims and two
    // quotedDecimal walks for one index.
    const quoted_dec = switch (index) {
        .string, .number_string => |s| quotedDecimal(std.mem.trim(u8, s, " \t\r\n")),
        else => null,
    };
    const fractional = switch (index) {
        // Finite as well as integral: `@floor(inf) == inf` holds, so
        // Infinity would otherwise pass as an integral index and saturate
        // through the reader rather than naming no slot.
        .float => |f| !(f >= 0 and std.math.isFinite(f) and @floor(f) == f),
        // Same rule for the quoted spelling: `"1.0"` is slot 1 as `1.0`
        // bare is, `"1.9"`/`"0.9"` name no slot (numIndex would refuse
        // them via parseInt anyway, integral `"1.0"` needs the whole part).
        else => if (quoted_dec) |dec| !dec.integral else false,
    };
    // Integral quoted decimal: numIndex's parseInt refuses "1.0", so its
    // whole part is the slot; any other spelling keeps numIndex verbatim.
    const idx = if (fractional) std.math.maxInt(usize) else blk: {
        if (quoted_dec) |dec| {
            const n = std.fmt.parseInt(u64, dec.whole, 10) catch break :blk std.math.maxInt(usize);
            break :blk std.math.cast(usize, n) orelse std.math.maxInt(usize);
        }
        break :blk chat_mod.numIndex(index);
    };
    return applyCallDeltaIdx(gpa, idx, id, name, args, result, calls);
}

/// Fast inline equality for short slices (<= 16 bytes) such as tool call IDs and names,
/// avoiding out-of-line `mem.eql` calls on the per-frame hot path.
inline fn eqlShort(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    const n = a.len;
    if (n == 0) return true;
    if (n <= 8) {
        if (n >= 4) {
            const a0: u32 = @bitCast(a[0..4].*);
            const b0: u32 = @bitCast(b[0..4].*);
            const a1: u32 = @bitCast(a[n - 4 ..][0..4].*);
            const b1: u32 = @bitCast(b[n - 4 ..][0..4].*);
            return ((a0 ^ b0) | (a1 ^ b1)) == 0;
        }
        if (n >= 2) {
            const a0: u16 = @bitCast(a[0..2].*);
            const b0: u16 = @bitCast(b[0..2].*);
            return a0 == b0 and a[n - 1] == b[n - 1];
        }
        return a[0] == b[0];
    }
    if (n <= 16) {
        const a0: u64 = @bitCast(a[0..8].*);
        const b0: u64 = @bitCast(b[0..8].*);
        const a1: u64 = @bitCast(a[n - 8 ..][0..8].*);
        const b1: u64 = @bitCast(b[n - 8 ..][0..8].*);
        return ((a0 ^ b0) | (a1 ^ b1)) == 0;
    }
    return std.mem.eql(u8, a, b);
}

noinline fn growCallsToIdx(gpa: std.mem.Allocator, calls: *std.ArrayList(chat_mod.ToolCall), idx: usize) !void {
    @branchHint(.cold);
    try calls.ensureTotalCapacity(gpa, idx + 1);
    const new_len = idx + 1;
    @memset(calls.items.ptr[calls.items.len..new_len], .{ .id = "", .name = "", .received = false });
    calls.items.len = new_len;
}

noinline fn updateCallId(gpa: std.mem.Allocator, call: *chat_mod.ToolCall, value: []const u8) !void {
    @branchHint(.cold);
    if (value.len != 0 and call.id.len != 0) {
        // `keepChanged` to "" is a release, not a copy: the empty
        // next value gives `ownString` the shared empty slice and
        // frees the field it held, which is the same release a
        // direct free-and-empty does, with no second comparison of
        // the name against "" on the way (`keepChanged` compared it
        // already). Stated so the next reader does not "fix" it back
        // into a copy that leaks a dupe of "" per new call.
        const stale_name = call.name;
        call.name = &.{};
        if (stale_name.len != 0) gpa.free(stale_name);
        call.args.clearRetainingCapacity();
    }
    try chat_mod.keepChanged(gpa, &call.id, value);
}

noinline fn updateCallName(gpa: std.mem.Allocator, call: *chat_mod.ToolCall, value: []const u8) !void {
    @branchHint(.cold);
    try chat_mod.keepChanged(gpa, &call.name, value);
}

noinline fn growCallArgs(gpa: std.mem.Allocator, call: *chat_mod.ToolCall, needed: usize) !void {
    @branchHint(.cold);
    try call.args.ensureUnusedCapacity(gpa, needed);
}

fn applyCallDeltaIdx(
    gpa: std.mem.Allocator,
    idx: usize,
    id: ?[]const u8,
    name: ?[]const u8,
    args: ?[]const u8,
    result: *chat_mod.ChatResult,
    calls: *std.ArrayList(chat_mod.ToolCall),
) !void {
    if (idx >= max_tool_calls) {
        @branchHint(.cold);
        // Discarded arguments still spend the response allowance. Fragments
        // may interleave, so report their count without calling it a call count.
        // Whether the allowance is spent is the only question this branch
        // asks of `text`: at the cap every fragment drops without the scan
        // `clamp` would walk only past the cut.
        if (args) |text| {
            if (result.streamed >= max_response_bytes) {
                if (text.len != 0) result.dropped = true;
            } else _ = clampToResponseCap(result, text);
        }
        result.over_cap_fragments +|= 1;
        return;
    }
    // The slots up to the index are reserved in one growth and filled in
    // one memset's worth of assignments: appending one slot at a time
    // paid a capacity check and a possible realloc per empty slot a
    // sparse index asked for, on the per-frame path. `@memset` fills the
    // reserved span in one pass instead of a loop-carried append per slot.
    if (calls.items.len <= idx) {
        try growCallsToIdx(gpa, calls, idx);
    }
    const call = &calls.items[idx];
    call.received = true;
    // Blank metadata accompanying an argument delta is a placeholder.
    // A different ID starts a call with its own name and arguments.
    const argument_delta = args != null;
    if (id) |value| {
        if ((value.len != 0 or !argument_delta) and !eqlShort(call.id, value)) {
            try updateCallId(gpa, call, value);
        }
    }
    if (name) |value| {
        if ((value.len != 0 or !argument_delta) and !eqlShort(call.name, value)) {
            try updateCallName(gpa, call, value);
        }
    }
    if (args) |v| {
        const piece = if (result.streamed <= max_response_bytes and v.len <= max_response_bytes - result.streamed) blk: {
            result.streamed += v.len;
            break :blk v;
        } else clampToResponseCap(result, v);
        // A relay that reconnects replays the frames it already sent, so one
        // slot can be announced twice: the second delivery repeats the id and
        // the name and carries the whole argument string again, and appending
        // it to the first delivery's leaves two objects glued together, which
        // is not an object, so the call is dropped as unreadable and the work
        // it asked for is never done. The id is what tells the two apart: a
        // continuation of a call never re-announces it, so a frame carrying
        // the id and an argument string that is an object on its own is a
        // delivery rather than a fragment, and it is the whole of what the
        // slot holds.
        // The piece's first byte decides most fragments: a continuation
        // almost never begins with `{`, so that test comes before the
        // held-object walk, which only a re-announced whole object needs.
        // Same conjunction, reordered — `and` reads left to right here.
        if (id != null and id.?.len != 0 and
            piece.len != 0 and piece[0] == '{' and
            call.args.items.len > 0 and heldIsWholeObject(call.args.items))
        {
            call.args.clearRetainingCapacity();
        }
        if (piece.len != 0) {
            if (call.args.capacity - call.args.items.len < piece.len) {
                try growCallArgs(gpa, call, piece.len);
            }
            const old_len = call.args.items.len;
            call.args.items.len = old_len + piece.len;
            copyFast(call.args.items.ptr + old_len, piece);
        }
    }
}

/// Returns true iff `buf[start..end]` contains only unescaped printable ASCII
/// JSON string characters (`0x20..0x7F` excluding `"` and `\`).
/// Caller guarantees `end >= 16` when `end > start` (e.g. preceded by a >= 33-byte prefix).
inline fn isPlainAsciiJsonString(buf: []const u8, start: usize, end: usize) bool {
    const len = end - start;
    if (len == 0) return true;
    if (comptime @import("builtin").cpu.arch.endian() == .little) {
        if (len <= 16) {
            const Vec = @Vector(16, u8);
            const IVec = @Vector(16, i8);
            const quote_v: Vec = @splat('"');
            const slash_v: Vec = @splat('\\');
            const ctrl_v: IVec = @splat(0x20);
            const chunk: Vec = buf[end - 16 ..][0..16].*;
            const sv: IVec = @bitCast(chunk);
            const mask: u16 = @bitCast((sv < ctrl_v) | (chunk == quote_v) | (chunk == slash_v));
            const shift: u4 = @intCast(16 - len);
            return (mask >> shift) == 0;
        }
    }
    return scanAsciiJsonString(buf[start..end], 0) == len;
}

inline fn scanShortPlainAscii(s: []const u8, start: usize) ?usize {
    var i = start;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '"') return i;
        if (@as(i8, @bitCast(c)) < 0x20 or c == '\\') return null;
    }
    return null;
}

/// Fast path for compact single-tool-call SSE frames:
/// `{"choices":[{"delta":{"tool_calls":[<body>]}}]}`
/// Returns true if fully validated and applied; false falls back to `FastFrameParser`.
noinline fn applyCompactToolCall(
    gpa: std.mem.Allocator,
    body: []const u8,
    result: *chat_mod.ChatResult,
    calls: *std.ArrayList(chat_mod.ToolCall),
) !bool {
    if (body.len < 16 or !eqlLit("{\"index\":", body.ptr)) return false;
    var p: usize = 9;
    var idx: usize = undefined;
    if (p + 1 < body.len and body[p] >= '0' and body[p] <= '9' and body[p + 1] == ',') {
        idx = body[p] - '0';
        p += 2;
    } else {
        if (p >= body.len or body[p] < '1' or body[p] > '9') return false;
        var v: u64 = body[p] - '0';
        p += 1;
        while (p < body.len and body[p] >= '0' and body[p] <= '9') : (p += 1) {
            const mul = @mulWithOverflow(v, 10);
            if (mul[1] != 0) return false;
            const add = @addWithOverflow(mul[0], @as(u64, body[p] - '0'));
            if (add[1] != 0) return false;
            v = add[0];
        }
        if (p >= body.len or body[p] != ',') return false;
        p += 1;
        idx = std.math.cast(usize, v) orelse std.math.maxInt(usize);
    }

    var id: ?[]const u8 = null;
    if (p + 6 <= body.len and eqlLit("\"id\":\"", body.ptr + p)) {
        p += 6;
        const id_start = p;
        p = scanShortPlainAscii(body, p) orelse return false;
        id = body[id_start..p];
        p += 1;
        if (p >= body.len or body[p] != ',') return false;
        p += 1;
    }

    if (p + 18 <= body.len and eqlLit("\"type\":\"function\",", body.ptr + p)) {
        p += 18;
    }

    if (p + 12 > body.len or !eqlLit("\"function\":{", body.ptr + p)) return false;
    p += 12;

    var name: ?[]const u8 = null;
    if (p + 8 <= body.len and eqlLit("\"name\":\"", body.ptr + p)) {
        p += 8;
        const name_start = p;
        p = scanShortPlainAscii(body, p) orelse return false;
        name = body[name_start..p];
        p += 1;
        if (p < body.len and body[p] == ',') {
            p += 1;
        } else {
            if (p + 2 == body.len and body[p] == '}' and body[p + 1] == '}') {
                try applyCallDeltaIdx(gpa, idx, id, name, null, result, calls);
                return true;
            }
            return false;
        }
    }

    if (p + 16 > body.len or !eqlLit("\"arguments\":\"", body.ptr + p)) return false;
    p += 13;
    if (!eqlLit("\"}}", body.ptr + body.len - 3)) return false;

    const raw_args = body[p .. body.len - 3];
    var unescape_buf: [512]u8 = undefined;
    var args: []const u8 = raw_args;
    var cur: usize = 0;
    while (cur < raw_args.len) : (cur += 1) {
        const c = raw_args[cur];
        if (c == '\\') break;
        if (c == '"' or @as(i8, @bitCast(c)) < 0x20) return false;
    }
    if (cur < raw_args.len) {
        if (raw_args.len > unescape_buf.len) return false;
        const src_p = raw_args.ptr;
        const dst_p = &unescape_buf;
        if (cur == 1) {
            dst_p[0] = src_p[0];
        } else if (cur > 1) {
            if (cur <= 16) {
                var k: usize = 0;
                while (k < cur) : (k += 1) dst_p[k] = src_p[k];
            } else {
                @memcpy(dst_p[0..cur], src_p[0..cur]);
            }
        }
        var out_pos: usize = cur;
        const raw_len = raw_args.len;
        while (cur < raw_len) {
            const c = src_p[cur];
            if (c == '\\') {
                cur += 1;
                if (cur >= raw_len) return false;
                const esc = src_p[cur];
                const decoded: u8 = if (esc == '"' or esc == '\\')
                    esc
                else if (esc == 'n')
                    '\n'
                else switch (esc) {
                    '/' => '/',
                    'b' => 0x08,
                    'f' => 0x0c,
                    'r' => '\r',
                    't' => '\t',
                    else => return false,
                };
                dst_p[out_pos] = decoded;
                out_pos += 1;
                cur += 1;
            } else if (c == '"' or @as(i8, @bitCast(c)) < 0x20) {
                return false;
            } else {
                dst_p[out_pos] = c;
                out_pos += 1;
                cur += 1;
            }
        }
        args = unescape_buf[0..out_pos];
    }

    try applyCallDeltaIdx(gpa, idx, id, name, args, result, calls);
    return true;
}

// Borrow only a complete, unescaped, content-only spaced delta. Extra fields and
// partial strings have to reach the full parser before anything is applied.
fn plainDeltaSpaced(json: []const u8) ?[]const u8 {
    const spaced = "{\"choices\": [{\"delta\": {\"content\": \"";
    const suffix = "\"}}]}";
    if (json.len < spaced.len + suffix.len) return null;
    if (!eqlLit(spaced, json.ptr) or !eqlLit(suffix, json.ptr + json.len - suffix.len)) return null;
    if (!isPlainAsciiJsonString(json, spaced.len, json.len - suffix.len)) return null;
    return json[spaced.len .. json.len - suffix.len];
}

/// Folds one SSE payload into the response being built.
///
/// `scratch` is reset by the caller after every frame, so nothing parsed out of
/// it may survive: strings that do are copied into `gpa`, which lives as long
/// as the response they belong to.
///
/// `unparsable` counts the frames that were not JSON, and the token counts
/// inside the frames that were. A frame the parser cannot read holds content
/// and tool-call arguments the turn will not have, and a count it cannot read
/// is a number this run did not bill, so both are counted and the caller says
/// so; dropping either without a count leaves a response that is short and a
/// bill that looks complete.
pub fn applyFrame(
    scratch: std.mem.Allocator,
    gpa: std.mem.Allocator,
    payload: []const u8,
    result: *chat_mod.ChatResult,
    calls: *std.ArrayList(chat_mod.ToolCall),
    unparsable: *usize,
) !void {
    const json = if (payload.len != 0 and payload[0] == '{') payload else chat_mod.stripBom(payload);
    // Shared 23-byte prefix for compact OpenAI streaming deltas:
    //   `{"choices":[{"delta":{"`
    const compact_delta = "{\"choices\":[{\"delta\":{\"";
    if (json.len >= 38 and eqlLit(compact_delta, json.ptr)) {
        if (eqlLit("content\":\"", json.ptr + 23) and eqlLit("\"}}]}", json.ptr + json.len - 5)) {
            if (isPlainAsciiJsonString(json, 33, json.len - 5)) {
                return appendStreamed(gpa, json[33 .. json.len - 5], result);
            }
        } else if (json.len >= 43 and eqlLit("tool_calls\":[", json.ptr + 23) and eqlLit("]}}]}", json.ptr + json.len - 5)) {
            return applyCompactToolCallOrSlow(scratch, gpa, json, result, calls, unparsable);
        }
    }
    return applyFrameSlow(scratch, gpa, json, result, calls, unparsable);
}

noinline fn applyCompactToolCallOrSlow(
    scratch: std.mem.Allocator,
    gpa: std.mem.Allocator,
    json: []const u8,
    result: *chat_mod.ChatResult,
    calls: *std.ArrayList(chat_mod.ToolCall),
    unparsable: *usize,
) !void {
    if (try applyCompactToolCall(gpa, json[36 .. json.len - 5], result, calls)) return;
    return applyFrameSlow(scratch, gpa, json, result, calls, unparsable);
}

noinline fn applyFrameSlow(
    scratch: std.mem.Allocator,
    gpa: std.mem.Allocator,
    json: []const u8,
    result: *chat_mod.ChatResult,
    calls: *std.ArrayList(chat_mod.ToolCall),
    unparsable: *usize,
) !void {
    if (plainDeltaSpaced(json)) |t| return appendStreamed(gpa, t, result);
    if (try applyDeclared(scratch, gpa, json, result, calls, unparsable)) return;

    const root = std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{}) catch |err| switch (err) {
        // Counted as unreadable only when it really was: a frame that would not
        // parse is the provider's, and an allocation that failed is this
        // machine's, and telling the operator to look at the provider for the
        // second one sends them the wrong way.
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            unparsable.* +|= 1;
            return;
        },
    };
    if (root != .object) {
        unparsable.* +|= 1;
        return;
    }

    try chat_mod.recordServed(gpa, result, chat_mod.str(root.object.get("model")), chat_mod.str(root.object.get("system_fingerprint")));
    try noteStreamError(gpa, result, root.object.get("error"));

    if (root.object.get("usage")) |u| if (u == .object) {
        var reasoning: ?std.json.Value = null;
        var cached: ?std.json.Value = null;
        if (u.object.get("completion_tokens_details")) |d| {
            if (d == .object) reasoning = d.object.get("reasoning_tokens");
        }
        if (u.object.get("prompt_tokens_details")) |d| {
            if (d == .object) cached = d.object.get("cached_tokens");
        }
        applyUsage(result, .{
            .prompt = u.object.get("prompt_tokens"),
            .completion = u.object.get("completion_tokens"),
            .total = u.object.get("total_tokens"),
            .reasoning = reasoning,
            .cached = cached,
            .cache_hit = u.object.get("prompt_cache_hit_tokens"),
            .cache_read = u.object.get("cache_read_input_tokens"),
        }, unparsable);
    };
    const choices = root.object.get("choices") orelse return;
    if (choices != .array or choices.array.items.len == 0) return;
    const choice = choices.array.items[0];
    if (choice != .object) return;
    try applyFinishReason(gpa, result, choice.object.get("finish_reason"));
    const delta = choice.object.get("delta") orelse return;
    if (delta != .object) return;

    if (chat_mod.str(delta.object.get("reasoning_content"))) |text| try appendReasoning(gpa, text, result);
    if (chat_mod.str(delta.object.get("content"))) |text| try appendStreamed(gpa, text, result);
    if (delta.object.get("tool_calls")) |tcs| if (tcs == .array) {
        for (tcs.array.items) |tc| {
            if (tc != .object) continue;
            var name: ?[]const u8 = null;
            var args: ?[]const u8 = null;
            if (tc.object.get("function")) |f| if (f == .object) {
                name = chat_mod.str(f.object.get("name"));
                args = chat_mod.str(f.object.get("arguments"));
            };
            try applyCallDelta(gpa, tc.object.get("index") orelse .null, chat_mod.str(tc.object.get("id")), name, args, result, calls);
        }
    };
}

/// The two sinks `applyFrame` fills, on the two allocators it parses with:
/// one that lives for the whole test and one released after every frame, the
/// arrangement the stream loop uses.
pub const FrameSink = struct {
    run: std.heap.ArenaAllocator,
    scratch: std.heap.ArenaAllocator,
    result: chat_mod.ChatResult = .{},
    calls: std.ArrayList(chat_mod.ToolCall) = .empty,
    unparsable: usize = 0,

    pub fn init(allocator: std.mem.Allocator) FrameSink {
        return .{
            .run = std.heap.ArenaAllocator.init(allocator),
            .scratch = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *FrameSink) void {
        self.scratch.deinit();
        self.run.deinit();
    }

    /// Scratch bytes still held after the last frame fed.
    fn scratchCapacity(self: *FrameSink) usize {
        return self.scratch.queryCapacity();
    }

    pub fn feed(self: *FrameSink, payload: []const u8) !void {
        try applyFrame(self.scratch.allocator(), self.run.allocator(), payload, &self.result, &self.calls, &self.unparsable);
        _ = self.scratch.reset(.retain_capacity);
    }
};

test "a long stream costs the largest frame, not the sum of frames" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    const payload = "{\"choices\":[{\"delta\":{\"content\":\"tok\"}}]}";
    const frames: usize = 20_000;

    // Reference point: the scratch capacity one frame needs.
    try sink.feed(payload);
    const one_frame_capacity = sink.scratchCapacity();

    var i: usize = 1;
    while (i < frames) : (i += 1) try sink.feed(payload);

    try std.testing.expectEqual(frames * 3, sink.result.content.items.len);
    // The work counter this test asserts on: scratch bytes retained after the
    // last frame. It must equal what one frame needed (0 on the zero-allocation
    // fast path), not grow with the frame count, which is what it did before
    // the per-frame reset (20_000 frames' worth of parse trees were kept alive
    // in the run arena).
    try std.testing.expectEqual(one_frame_capacity, sink.scratchCapacity());
}

test "tool call fragments merge by index across frames" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    const frames = [_][]const u8{
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"pa\"}}]}}]}",
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"th\\\":\\\"a.zig\\\"}\",\"arguments_end\":null}}]}}]}",
    };
    for (frames) |f| try sink.feed(f);

    try std.testing.expectEqual(@as(usize, 1), sink.calls.items.len);
    try std.testing.expectEqualStrings("call_1", sink.calls.items[0].id);
    try std.testing.expectEqualStrings("read", sink.calls.items[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"a.zig\"}", sink.calls.items[0].args.items);

    // A BOM ahead of the first frame is not content, and the frame still
    // reads: a provider writing through a BOM-emitting writer otherwise lost
    // its first chunk to the unparsable count.
    var bom_sink = FrameSink.init(std.testing.allocator);
    defer bom_sink.deinit();
    try bom_sink.feed("\u{feff}" ++ frames[0]);
    try std.testing.expectEqual(@as(usize, 1), bom_sink.calls.items.len);
    try bom_sink.feed("\u{feff}" ++ "{\"choices\":[],\"usage\":{\"total_tokens\":42}}");
    try std.testing.expectEqual(42, bom_sink.result.total_tokens);
    try bom_sink.feed("\u{feff}" ++ "{\"choices\":[{\"delta\":{\"content\":\"first\"}},{\"delta\":{\"content\":\"second\"}}]}");
    try std.testing.expectEqualStrings("first", bom_sink.result.content.items);
    try std.testing.expectEqual(0, bom_sink.unparsable);
    // And a lone surrogate reads as unparsable rather than reaching text the
    // run re-encodes: the parser refuses it and the count carries it.
    const unparsable_before = bom_sink.unparsable;
    try bom_sink.feed("{\"choices\":[{\"delta\":{\"content\":\"bad\\ud800text\"}}]}");
    try std.testing.expect(bom_sink.unparsable > unparsable_before);
}

// A frame can empty a field an earlier frame filled: a provider that sends a
// finish reason and then `""`, or a call id and name and then blanks. The copy
// behind the first value is released on the way, and the empty one is the shared
// slice rather than a fresh allocation, so the fields a long stream empties
// cost the stream nothing. Fed with the process allocator, this is also the
// test that notices when one of them does: a copy left behind is the run's, and
// `std.testing.allocator` reports it at the end of the test.
test "a frame that empties a field releases the one before it" {
    const gpa = std.testing.allocator;
    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    var result: chat_mod.ChatResult = .{};
    defer result.deinit(gpa);
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    defer chat_mod.deinitCalls(gpa, &calls);
    var unparsable: usize = 0;

    const frames = [_][]const u8{
        \\{"choices":[{"finish_reason":"stop","delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"read","arguments":"{}"}}]}}]}
        ,
        \\{"choices":[{"finish_reason":"","delta":{"tool_calls":[{"index":0,"id":"","function":{"name":""}}]}}]}
    };
    for (frames) |f| {
        try applyFrame(scratch_state.allocator(), gpa, f, &result, &calls, &unparsable);
        _ = scratch_state.reset(.retain_capacity);
    }

    try std.testing.expectEqual(@as(usize, 0), unparsable);
    try std.testing.expectEqual(@as(usize, 1), calls.items.len);
    try std.testing.expectEqualStrings("", result.finish_reason);
    try std.testing.expectEqualStrings("", calls.items[0].id);
    try std.testing.expectEqualStrings("", calls.items[0].name);
    try std.testing.expectEqualStrings("{}", calls.items[0].args.items);
}

// A provider streams one call's `arguments` as many small fragments. Copying
// the whole accumulated string on every fragment made both the copy count and
// the arena bytes quadratic in the argument length, on the one path that
// cannot be re-sent cheaply. Appending keeps arena growth geometric, so the
// run arena costs a small multiple of the final length rather than a multiple
// of the square of it.
test "streamed argument fragments cost linear arena bytes" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    var frame_state = std.heap.ArenaAllocator.init(gpa);
    defer frame_state.deinit();

    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    var unparsable: usize = 0;

    const fragments: usize = 2000;
    var i: usize = 0;
    while (i < fragments) : (i += 1) {
        const frame = try std.mem.concat(
            frame_state.allocator(),
            u8,
            &.{ "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"", "0123456789abcdef", "\"}}]}}]}" },
        );
        try applyFrame(frame_state.allocator(), run_state.allocator(), frame, &result, &calls, &unparsable);
        _ = frame_state.reset(.retain_capacity);
    }
    try std.testing.expectEqual(@as(usize, 0), unparsable);

    const total = fragments * 16;
    try std.testing.expectEqual(total, calls.items[0].args.items.len);
    // Geometric growth retains a small multiple of the final length; the
    // per-frame re-copy retained a multiple of the square of it.
    try std.testing.expect(run_state.queryCapacity() < 6 * total);
}

// A provider that repeats a call's `id` and `name` on every argument fragment
// arrives here once per frame with two strings that did not change. Copying
// each was a `dupe` and a `free` per fragment, on the path that cannot be
// re-sent cheaply, and it is the id the duplicate-delivery check below reads
// to tell a redelivery from a fragment. An unchanged value is left alone, so
// the run arena pays for the id and the name once rather than once a fragment.
test "a repeated call id and name are copied once, not once a fragment" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const arena = run_state.allocator();

    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    defer chat_mod.deinitCalls(arena, &calls);

    try applyCallDelta(arena, .{ .integer = 0 }, "call_1", "read", "", &result, &calls);
    try std.testing.expectEqualStrings("call_1", calls.items[0].id);
    try std.testing.expectEqualStrings("read", calls.items[0].name);
    const first_id = calls.items[0].id.ptr;
    const first_name = calls.items[0].name.ptr;

    const fragments: usize = 500;
    var i: usize = 0;
    while (i < fragments) : (i += 1) {
        try applyCallDelta(arena, .{ .integer = 0 }, "call_1", "read", "{\"pa", &result, &calls);
        try std.testing.expect(calls.items[0].id.ptr == first_id);
        try std.testing.expect(calls.items[0].name.ptr == first_name);
    }

    // The values are the same strings, held in the same buffers: nothing about
    // the call changed, so the run arena grew by the argument fragments alone.
    try std.testing.expectEqualStrings("call_1", calls.items[0].id);
    try std.testing.expectEqualStrings("read", calls.items[0].name);
    try std.testing.expectEqual(fragments * 4, calls.items[0].args.items.len);
    // Pointer identity checks the no-copy contract independently of the
    // allocator's platform-specific capacity growth.
}

// The guard above is a skip on an unchanged value, and the case it must not
// skip is a value that did change: a second call announced into the same slot
// replaces the first one's id and name, and the first copy is handed back
// rather than left behind.
test "a changed call id replaces the one it follows" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const arena = run_state.allocator();

    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    defer chat_mod.deinitCalls(arena, &calls);

    try applyCallDelta(arena, .{ .integer = 0 }, "call_1", "read", "{}", &result, &calls);
    try applyCallDelta(arena, .{ .integer = 0 }, "call_2", "write", "", &result, &calls);
    try std.testing.expectEqualStrings("call_2", calls.items[0].id);
    try std.testing.expectEqualStrings("write", calls.items[0].name);
    try std.testing.expectEqualStrings("", calls.items[0].args.items);

    try applyCallDelta(arena, .{ .integer = 0 }, "call_3", "", "{}", &result, &calls);
    try std.testing.expectEqualStrings("", calls.items[0].name);
    try std.testing.expectEqual(@as(usize, 1), keepRunnableCalls(arena, &calls).missing_name);
}

test "a response that never stops sending cannot grow the run without bound" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const gpa = state.allocator();

    var result: chat_mod.ChatResult = .{};
    var full: std.ArrayList(u8) = .empty;
    try full.appendNTimes(gpa, 'x', max_response_bytes);
    result.content = full;
    // The response has already spent its allowance, which is what a full
    // content buffer means: the counter and the bytes are one state, not two.
    result.streamed = max_response_bytes;
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    var unparsable: usize = 0;

    const payload = "{\"choices\":[{\"delta\":{\"content\":\"more\",\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}}]}";
    try applyFrame(gpa, gpa, payload, &result, &calls, &unparsable);
    try std.testing.expectEqual(max_response_bytes, result.content.items.len);
    try std.testing.expectEqualStrings("bash", calls.items[0].name);
    // The response has nothing left for arguments, so the call the provider
    // named arrives without them rather than on top of a full allowance.
    try std.testing.expectEqual(@as(usize, 0), calls.items[0].args.items.len);
    try std.testing.expectEqual(max_response_bytes, result.streamed);
}

// The ceiling is on the response, not on each of the streams in it. A provider
// that spends the whole allowance on one call's arguments must not be able to
// spend it again on the next of the `max_tool_calls` calls, which is a gigabyte
// held for a single turn.
test "the response ceiling covers the calls as well as the text" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    // Text that takes the response to the ceiling, then a tool call whose
    // arguments arrive after it.
    sink.result.streamed = max_response_bytes - "kept".len;
    try sink.feed("{\"choices\":[{\"delta\":{\"content\":\"kept\"}}]}");
    try std.testing.expectEqualStrings("kept", sink.result.content.items);
    try std.testing.expectEqual(max_response_bytes, sink.result.streamed);

    // What arrived after the ceiling is dropped, and the frame's other fields
    // still land: the model is told the call was made, not that it was not.
    try sink.feed("{\"choices\":[{\"delta\":{\"content\":\"dropped\"}}]}");
    try std.testing.expectEqualStrings("kept", sink.result.content.items);
    try std.testing.expectEqual(max_response_bytes, sink.result.streamed);

    try sink.feed("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"bash\",\"arguments\":\"xxxxxxxx\"}}]}}]}");
    try std.testing.expectEqual(@as(usize, 1), sink.calls.items.len);
    try std.testing.expectEqualStrings("bash", sink.calls.items[0].name);
    try std.testing.expectEqual(@as(usize, 0), sink.calls.items[0].args.items.len);
    try std.testing.expectEqual(max_response_bytes, sink.result.streamed);
}

// The ceiling is counted in bytes and cut on a codepoint boundary, so the two
// do not have to agree about where the turn ends: a response that arrives with
// a byte or two of room and a character too wide for it keeps none of it, and
// the counter stops short of the ceiling by that residue rather than reaching
// it. The run's notice reads `dropped` for this reason, because a turn whose
// answer lost its last character and never reached the number is as incomplete
// as one that was cut mid-character at it, and reporting it as whole is how a
// truncated answer gets read as the whole of what the model said.
test "a turn that cannot fit the last character still says the turn is short" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    // Two bytes of room, and a three-byte character to add. Nothing fits, so
    // nothing is appended, and `streamed` stays where it was.
    sink.result.streamed = max_response_bytes - 2;
    try sink.feed("{\"choices\":[{\"delta\":{\"content\":\"\u{65e5}\"}}]}");
    try std.testing.expectEqualStrings("", sink.result.content.items);
    try std.testing.expectEqual(max_response_bytes - 2, sink.result.streamed);
    try std.testing.expect(sink.result.dropped);

    // An ASCII character of the same width does fit, which is what makes the
    // residue the only thing that decides the turn's end.
    var roomy = FrameSink.init(std.testing.allocator);
    defer roomy.deinit();
    roomy.result.streamed = max_response_bytes - 2;
    try roomy.feed("{\"choices\":[{\"delta\":{\"content\":\"ab\"}}]}");
    try std.testing.expectEqualStrings("ab", roomy.result.content.items);
    try std.testing.expectEqual(max_response_bytes, roomy.result.streamed);
    try std.testing.expect(!roomy.result.dropped);

    // The same residue on a tool call's arguments, where the call arrives whole
    // but its arguments do not, and cannot be dispatched next turn.
    var call = FrameSink.init(std.testing.allocator);
    defer call.deinit();
    call.result.streamed = max_response_bytes - 1;
    try call.feed("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"bash\",\"arguments\":\"\u{65e5}\"}}]}}]}");
    try std.testing.expectEqualStrings("bash", call.calls.items[0].name);
    try std.testing.expectEqual(@as(usize, 0), call.calls.items[0].args.items.len);
    try std.testing.expect(call.result.dropped);
}

// The ceiling is a limit on what a turn holds, so the last delta that crosses
// it is cut at the boundary rather than appended whole. Appended whole it
// overshoots the number the constant states, and the cut it needs happens
// wherever the frame happens to end: mid-character, in the text the model
// reads and in the arguments it dispatches.
test "the response ceiling is exact, and lands on a code point boundary" {
    const gpa = std.testing.allocator;
    // Three characters, nine bytes: the room left for them is what decides
    // where the cut lands.
    const cjk = "\\u65e5\\u672c\\u8a9e";

    var sink = FrameSink.init(gpa);
    defer sink.deinit();
    const arena = sink.run.allocator();
    // A first delta that leaves one byte of room, then one that does not fit.
    try sink.feed(try contentFrame(arena, chat_mod.repeat((max_response_bytes - 1), "x")));
    try std.testing.expectEqual(max_response_bytes - 1, sink.result.content.items.len);

    try sink.feed(try contentFrame(arena, cjk));
    // "日" is three bytes, so one byte of room takes none of it.
    try std.testing.expectEqual(max_response_bytes - 1, sink.result.content.items.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(sink.result.content.items));

    // Enough room for two of the three: the cut is at the boundary, not short
    // of it, and never inside a character.
    var roomy = FrameSink.init(gpa);
    defer roomy.deinit();
    const roomy_arena = roomy.run.allocator();
    try roomy.feed(try contentFrame(roomy_arena, chat_mod.repeat((max_response_bytes - 6), "x")));
    try roomy.feed(try contentFrame(roomy_arena, cjk));
    try std.testing.expectEqual(max_response_bytes, roomy.result.content.items.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(roomy.result.content.items));
    // The two that fit, and not the head of the third the cut gave back.
    try std.testing.expectEqualStrings("\u{65e5}\u{672c}", roomy.result.content.items[max_response_bytes - 6 ..]);
}

// The same boundary on the other side of a frame: arguments are JSON the next
// turn dispatches, and half a character in them is a parse error the model is
// told about as its own mistake.
test "streamed arguments stop at the ceiling on a code point boundary" {
    const gpa = std.testing.allocator;
    var sink = FrameSink.init(gpa);
    defer sink.deinit();
    const arena = sink.run.allocator();

    // A run one byte short of a three-byte character, so the ceiling falls
    // where a plain byte count would take half of one.
    const text = try std.mem.concat(arena, u8, &.{ chat_mod.repeat((max_response_bytes - 1), "x"), "\\u672c" });

    try sink.feed(try argsFrame(arena, text));
    try std.testing.expectEqual(max_response_bytes - 1, sink.calls.items[0].args.items.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(sink.calls.items[0].args.items));
}

/// A frame whose delta carries `text`, which the tests above build out of ASCII
/// and `\uXXXX` escapes so it needs no escaping of its own.
fn contentFrame(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    return gpa.print("{{\"choices\":[{{\"delta\":{{\"content\":\"{s}\"}}}}]}}", .{text});
}

fn argsFrame(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    return gpa.print("{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":0,\"function\":{{\"arguments\":\"{s}\"}}}}]}}}}]}}", .{text});
}

// The arguments ceiling is one budget for the response, not one per call: a
// provider naming `max_tool_calls` calls and streaming each one to the ceiling
// would otherwise cost the run that many times over.
test "the argument ceiling is spent across the response, not handed to each call" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const gpa = state.allocator();

    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    var unparsable: usize = 0;

    // Fill the budget with one call, exactly as a stream of fragments would.
    var full: std.ArrayList(u8) = .empty;
    try full.appendSlice(gpa, "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"");
    try full.appendNTimes(gpa, 'x', max_response_bytes);
    try full.appendSlice(gpa, "\"}}]}}]}");
    try applyFrame(gpa, gpa, full.items, &result, &calls, &unparsable);
    try std.testing.expectEqual(max_response_bytes, calls.items[0].args.items.len);

    // A second call in the same response gets nothing: the budget is gone.
    const next = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}}]}";
    try applyFrame(gpa, gpa, next, &result, &calls, &unparsable);
    try std.testing.expectEqual(@as(usize, 2), calls.items.len);
    try std.testing.expectEqualStrings("bash", calls.items[1].name);
    try std.testing.expectEqual(@as(usize, 0), calls.items[1].args.items.len);
    try std.testing.expectEqual(max_response_bytes, result.streamed);
}

test "usage counters land on the result" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed("{\"choices\":[{\"delta\":{\"content\":\"a\"}}]}");
    try std.testing.expect(!sink.result.prompt_reported and !sink.result.completion_reported);
    try sink.feed(
        "{\"choices\":[{\"delta\":{}}],\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":22,\"total_tokens\":33,\"completion_tokens_details\":{\"reasoning_tokens\":7}}}",
    );
    try std.testing.expect(sink.result.prompt_reported and sink.result.completion_reported);
    try std.testing.expectEqual(@as(u64, 11), sink.result.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 22), sink.result.completion_tokens);
    try std.testing.expectEqual(@as(u64, 33), sink.result.total_tokens);
    try std.testing.expectEqual(@as(u64, 7), sink.result.reasoning_tokens);
    // Nothing in this frame says the prompt was cached, so it is a full miss.
    try std.testing.expectEqual(@as(u64, 0), sink.result.cached_tokens);
}

// The declared shapes are a speedup, not a narrowing: a frame they refuse is
// parsed into a value tree and read there, and it has to land the same way. A
// provider that sends `choices` as something other than an array, or `usage`
// as something other than an object, is what takes that path.
test "a frame the declared shapes refuse is read the long way" {
    {
        var sink = FrameSink.init(std.testing.allocator);
        defer sink.deinit();

        try sink.feed("{\"choices\":\"none\",\"usage\":{\"prompt_tokens\":900,\"completion_tokens\":24,\"prompt_tokens_details\":{\"cached_tokens\":768},\"completion_tokens_details\":{\"reasoning_tokens\":5}}}");
        try std.testing.expectEqual(@as(u64, 900), sink.result.prompt_tokens);
        // No total in the frame, so it is summed from the two that are there.
        try std.testing.expectEqual(@as(u64, 924), sink.result.total_tokens);
        try std.testing.expectEqual(@as(u64, 768), sink.result.cached_tokens);
        try std.testing.expectEqual(@as(u64, 5), sink.result.reasoning_tokens);
    }
    {
        var sink = FrameSink.init(std.testing.allocator);
        defer sink.deinit();

        try sink.feed("{\"choices\":[{\"delta\":{\"content\":\"hi\",\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"a\\\":1}\"}}]}}],\"usage\":5}");
        try std.testing.expectEqualStrings("hi", sink.result.content.items);
        try std.testing.expectEqual(@as(usize, 1), sink.calls.items.len);
        try std.testing.expectEqualStrings("call_1", sink.calls.items[0].id);
        try std.testing.expectEqualStrings("bash", sink.calls.items[0].name);
        try std.testing.expectEqualStrings("{\"a\":1}", sink.calls.items[0].args.items);
    }
}

// A provider that sends prompt and completion but no total leaves the run
// total at zero, and the max a reader takes over successive usage lines stays
// zero for the whole run.
test "a missing total is added up from the two counters that are there" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"prompt_tokens\":910,\"completion_tokens\":18}}");
    try std.testing.expectEqual(@as(u64, 910), sink.result.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 928), sink.result.total_tokens);
}

// A total the provider did send is its own number and is not overwritten.
test "a sent total is left as it is" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":22,\"total_tokens\":99}}");
    try std.testing.expectEqual(@as(u64, 99), sink.result.total_tokens);
}

// The cache counter is what turns "we probably reuse the prefix" into a number
// a benchmark can read, so all three provider spellings have to land on it.
test "cached prompt tokens read every provider spelling" {
    const spellings = [_][]const u8{
        "{\"choices\":[{\"delta\":{}}],\"usage\":{\"prompt_tokens\":900,\"prompt_tokens_details\":{\"cached_tokens\":768}}}",
        "{\"choices\":[{\"delta\":{}}],\"usage\":{\"prompt_tokens\":900,\"prompt_cache_hit_tokens\":768}}",
        "{\"choices\":[{\"delta\":{}}],\"usage\":{\"prompt_tokens\":900,\"cache_read_input_tokens\":768}}",
    };
    for (spellings) |payload| {
        var sink = FrameSink.init(std.testing.allocator);
        defer sink.deinit();
        try sink.feed(payload);
        try std.testing.expectEqual(@as(u64, 900), sink.result.prompt_tokens);
        try std.testing.expectEqual(@as(u64, 768), sink.result.cached_tokens);
    }
}

// A stream may spread its usage over several frames, and a frame that carries
// one counter says nothing about the others. Folding field by field is what
// keeps a second frame's silence from reading as a run that spent no prompt
// tokens: a run whose usage lines then report a token rate near zero.
test "a later usage frame does not zero the counters an earlier one set" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"prompt_tokens\":900,\"completion_tokens\":18,\"prompt_tokens_details\":{\"cached_tokens\":768}}}");
    try std.testing.expectEqual(@as(u64, 900), sink.result.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 768), sink.result.cached_tokens);

    // The tail frame a provider sends carries the cache spelling alone.
    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"cache_read_input_tokens\":768}}");
    try std.testing.expectEqual(@as(u64, 900), sink.result.prompt_tokens);
    try std.testing.expectEqual(@as(u64, 18), sink.result.completion_tokens);
    try std.testing.expectEqual(@as(u64, 768), sink.result.cached_tokens);
    try std.testing.expectEqual(@as(u64, 918), sink.result.total_tokens);
}

// A frame that spells the cache counter as a plain zero carries no count, the
// same way a frame that leaves the field out does. The three spellings are
// ranked within the frame, so reading them against the folded total let a
// later zero erase what the frame before it billed: the usage line then
// reported no cached prompt for a run that was served almost entirely from
// the provider's cache.
test "a later frame spelling the cache counter zero keeps the count folded in" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"prompt_tokens\":900,\"cache_read_input_tokens\":768}}");
    try std.testing.expectEqual(@as(u64, 768), sink.result.cached_tokens);

    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"prompt_tokens\":900,\"prompt_tokens_details\":{\"cached_tokens\":0}}}");
    try std.testing.expectEqual(@as(u64, 768), sink.result.cached_tokens);
}

// A stream that splits the parts across frames is the same stream: the total
// is what all of them add up to. Summing once, on the frame that carried the
// first part, reported that frame's half and left the rest of the response out
// of the usage line a monitor reads tokens out of.
test "a total summed from parts counts the parts a later frame brings" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"prompt_tokens\":900}}");
    try std.testing.expectEqual(@as(u64, 900), sink.result.total_tokens);

    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"completion_tokens\":18}}");
    try std.testing.expectEqual(@as(u64, 918), sink.result.total_tokens);

    // A total the provider does send is its own number, and it still wins.
    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"total_tokens\":999}}");
    try std.testing.expectEqual(@as(u64, 999), sink.result.total_tokens);
}

// A count the provider spelled as a string and that is not a number is a frame
// that carried no count. Folding it in as a zero replaced the count an earlier
// frame really sent, and the usage line a monitor bills from then reports a
// run that spent nothing, with nothing on the operator's screen to say why.
test "a token count that is not a number is counted, not folded in as zero" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"prompt_tokens\":900,\"completion_tokens\":18}}");
    try std.testing.expectEqual(@as(usize, 0), sink.unparsable);
    try std.testing.expectEqual(@as(u64, 918), sink.result.total_tokens);

    // A number too large for the parse is still a number, so it folds.
    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"total_tokens\":\"1234\"}}");
    try std.testing.expectEqual(@as(usize, 0), sink.unparsable);
    try std.testing.expectEqual(@as(u64, 1234), sink.result.total_tokens);

    // One that is not a number at all leaves the count where the provider put
    // it and is counted, so the stream loop names it on stderr.
    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"total_tokens\":\"many\"}}");
    try std.testing.expectEqual(@as(usize, 1), sink.unparsable);
    try std.testing.expectEqual(@as(u64, 1234), sink.result.total_tokens);

    // The generic path, behind the declared shapes, is the same rule.
    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"prompt_tokens\":\"lots\"}}");
    try std.testing.expectEqual(@as(usize, 2), sink.unparsable);
    try std.testing.expectEqual(@as(u64, 900), sink.result.prompt_tokens);
}

// A zero is the counter left where it started rather than a count the provider
// stands behind, which is the rule the cached counter already followed. The
// total did not: it took the zero, so a stream that spelled a real total and
// closed with the counter at its default ended up billing the run as free and
// the spend ceiling never saw it.
test "a trailing zero total leaves the one the provider sent" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"total_tokens\":999}}");
    try std.testing.expectEqual(@as(u64, 999), sink.result.total_tokens);

    try sink.feed("{\"choices\":[{\"delta\":{}}],\"usage\":{\"total_tokens\":0}}");
    try std.testing.expectEqual(@as(u64, 999), sink.result.total_tokens);
    try std.testing.expect(sink.result.total_from_provider);
}

// A stream that ends without the provider's terminator is a dropped
// connection, not a finished answer. Appending the partial turn as complete is
// how a truncated response silently becomes the run's result, so the notice is
// what the run refuses on, and it has to say what did arrive.
test "a stream that ends without [DONE] is reported, not taken for finished" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(truncatedNotice(arena, "http://x/v1/chat/completions", true, 0, 0) == null);

    const cut = truncatedNotice(arena, "http://x/v1/chat/completions", false, 42, 1).?;
    try std.testing.expect(std.mem.indexOf(u8, cut, "http://x/v1/chat/completions") != null);
    try std.testing.expect(std.mem.indexOf(u8, cut, "without [DONE]") != null);
    try std.testing.expect(std.mem.indexOf(u8, cut, "42 byte(s) of content") != null);
    try std.testing.expect(std.mem.indexOf(u8, cut, "1 tool call(s)") != null);

    // Nothing arrived at all: still a cut, and still named.
    const empty = truncatedNotice(arena, "http://x/v1/chat/completions", false, 0, 0).?;
    try std.testing.expect(std.mem.indexOf(u8, empty, "0 byte(s) of content") != null);
}

// A frame the parser cannot read holds text and tool-call arguments the turn
// will not carry. Dropping it silently leaves a short response that looks like
// a complete one, so the count is what the run reports.
test "a frame the parser cannot read is counted, not dropped in silence" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed("{\"choices\":[{\"delta\":{\"content\":\"kept\"}}]}");
    try std.testing.expectEqual(@as(usize, 0), sink.unparsable);

    try sink.feed("this is not json");
    try sink.feed("[1,2,3]");
    try sink.feed("{\"choices\":[{\"delta\":{\"content\":\"also kept\"}}]}");

    try std.testing.expectEqual(@as(usize, 2), sink.unparsable);
    // The frames around the bad ones still landed, so the turn is short rather
    // than empty: only the count says how much is missing.
    try std.testing.expectEqualStrings("keptalso kept", sink.result.content.items);
}

// A frame the parser cannot read is the provider's; an allocation that failed
// is this machine's. Counting the second as the first tells the operator to go
// and look at a provider that was answering correctly, and it hides the one
// failure the run cannot get past.
test "a frame that cannot be parsed for want of memory is not counted as bad JSON" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    var unparsable: usize = 0;

    var failing: std.testing.FailingAllocator = .init(arena, .{ .fail_index = 0 });
    // Plain ASCII frames take the zero-allocation fast path and never touch
    // `scratch`; a `\u` escape exercises the allocating parser so OOM from
    // `scratch` is propagated rather than counted as bad JSON.
    try std.testing.expectError(
        error.OutOfMemory,
        applyFrame(failing.allocator(), arena, "{\"choices\":[{\"delta\":{\"content\":\"\\u0068i\"}}]}", &result, &calls, &unparsable),
    );
    try std.testing.expectEqual(@as(usize, 0), unparsable);
    try std.testing.expectEqual(@as(usize, 0), result.content.items.len);
}

test "a gap in the tool-call indexes leaves no nameless call behind" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const arena = run_state.allocator();

    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    var unparsable: usize = 0;
    // Index 2 arrives with no 0 and no 1, so the frame parser has to size the
    // list to index 2 and leave two slots behind it.
    const payload = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":2,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}";
    try applyFrame(arena, arena, payload, &result, &calls, &unparsable);
    try std.testing.expectEqual(@as(usize, 3), calls.items.len);

    _ = keepRunnableCalls(arena, &calls);
    try std.testing.expectEqual(@as(usize, 1), calls.items.len);
    try std.testing.expectEqualStrings("read", calls.items[0].name);

    // A response whose calls are all named is untouched: the sweep over the
    // one call that survived drops nothing, where re-running it over the gaps
    // of a list that is already swept can only confirm it kept what it kept.
    var named: std.ArrayList(chat_mod.ToolCall) = .empty;
    defer chat_mod.deinitCalls(arena, &named);
    const two = "{\"choices\":[{\"delta\":{\"tool_calls\":[" ++
        "{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}," ++
        "{\"index\":1,\"id\":\"call_2\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}" ++
        "]}}]}";
    try applyFrame(arena, arena, two, &result, &named, &unparsable);
    try std.testing.expectEqual(@as(usize, 2), named.items.len);
    const dropped = keepRunnableCalls(arena, &named);
    try std.testing.expectEqual(@as(usize, 2), named.items.len);
    try std.testing.expectEqual(@as(usize, 0), dropped.unusable());
    try std.testing.expectEqual(@as(usize, 0), dropped.duplicate);
    try std.testing.expectEqualStrings("call_1", named.items[0].id);
    try std.testing.expectEqualStrings("call_2", named.items[1].id);
}

/// The ids a two-call frame carries before the drop, and the ones left after
/// it, so the cases that drop a call on a missing name, arguments or id assert
/// the same shape over the same fold rather than repeating it.
const KeptCallIds = struct { before: [][]const u8, after: [][]const u8 };

fn foldCallIds(arena: std.mem.Allocator, payload: []const u8) !KeptCallIds {
    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    var unparsable: usize = 0;
    try applyFrame(arena, arena, payload, &result, &calls, &unparsable);
    try std.testing.expectEqual(@as(usize, 2), calls.items.len);
    const before = try arena.alloc([]const u8, calls.items.len);
    for (calls.items, before) |call, *id| id.* = call.id;
    _ = keepRunnableCalls(arena, &calls);
    const after = try arena.alloc([]const u8, calls.items.len);
    for (calls.items, after) |call, *id| id.* = call.id;
    return .{ .before = before, .after = after };
}

// A call whose arguments stopped mid-object is a prefix of a call, and the
// assistant message carries the arguments back to the provider as they are. A
// provider that reads them rejects the next request, so one truncated turn ends
// the run instead of only costing that turn.
test "a tool call cut mid-argument is dropped rather than sent on" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const arena = run_state.allocator();

    try std.testing.expect(argumentsAreAnObject(arena, "{}"));
    try std.testing.expect(argumentsAreAnObject(arena, " {\"path\":\"a.zig\"} "));
    try std.testing.expect(!argumentsAreAnObject(arena, ""));
    try std.testing.expect(!argumentsAreAnObject(arena, "{\"command\": \"ls -"));
    try std.testing.expect(!argumentsAreAnObject(arena, "\"a string\""));

    const cut = "{\"choices\":[{\"delta\":{\"tool_calls\":[" ++
        "{\"index\":0,\"id\":\"call_cut\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\": \\\"ls -\"}}," ++
        "{\"index\":1,\"id\":\"call_ok\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\": \\\"ls\\\"}\"}}" ++
        "]}}]}";
    const kept = try foldCallIds(arena, cut);
    try std.testing.expectEqual(@as(usize, 1), kept.after.len);
    try std.testing.expectEqualStrings("call_ok", kept.after[0]);
}

// The id is what a tool message is paired to, and it is the third member of the
// same triple the two cases above already drop on. A stream that carries a name
// and a whole argument object but no `id` would otherwise go back to the
// provider as a `tool_calls` entry it has nothing to match, and every tool
// result for it would name an empty `tool_call_id`.
test "a tool call with no id is dropped rather than sent on" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const arena = run_state.allocator();

    const payload = "{\"choices\":[{\"delta\":{\"tool_calls\":[" ++
        "{\"index\":0,\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\": \\\"ls\\\"}\"}}," ++
        "{\"index\":1,\"id\":\"call_ok\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\": \\\"ls\\\"}\"}}" ++
        "]}}]}";
    const kept = try foldCallIds(arena, payload);
    try std.testing.expectEqual(@as(usize, 0), kept.before[0].len);
    try std.testing.expectEqual(@as(usize, 1), kept.after.len);
    try std.testing.expectEqualStrings("call_ok", kept.after[0]);
}

// A stream is delivered at least once. A relay that reconnects replays from the
// last event it saw, and a provider that restarts a call after a dropped
// connection delivers it again under the next index, so one response can carry
// the same call twice. The id is the only thing that says so, and the tools are
// exactly the ones where a second dispatch is damage: `bash` runs the command
// twice, `write` and `edit` rewrite a file the first pass already changed. The
// first is kept, so the assistant message names each call once and the tool
// results still pair one to one.
test "a tool call the stream delivered twice is dispatched once" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const arena = run_state.allocator();

    // Indexes 0 and 1 under one id: the second delivery of one call, which is
    // what a restart looks like on the wire.
    const payload = "{\"choices\":[{\"delta\":{\"tool_calls\":[" ++
        "{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\": \\\"ls\\\"}\"}}," ++
        "{\"index\":1,\"id\":\"call_1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\": \\\"ls\\\"}\"}}," ++
        "{\"index\":2,\"id\":\"call_2\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}}" ++
        "]}}]}";
    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    var unparsable: usize = 0;
    try applyFrame(arena, arena, payload, &result, &calls, &unparsable);
    try std.testing.expectEqual(@as(usize, 3), calls.items.len);

    const dropped = keepRunnableCalls(arena, &calls);
    try std.testing.expectEqual(@as(usize, 1), dropped.duplicate);
    try std.testing.expectEqual(@as(usize, 2), calls.items.len);
    try std.testing.expectEqualStrings("call_1", calls.items[0].id);
    try std.testing.expectEqualStrings("call_2", calls.items[1].id);

    // Two distinct calls that happen to be identical are two calls, and the run
    // is the one that asked for both.
    const twice = "{\"choices\":[{\"delta\":{\"tool_calls\":[" ++
        "{\"index\":0,\"id\":\"call_a\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}}," ++
        "{\"index\":1,\"id\":\"call_b\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}}" ++
        "]}}]}";
    var second: std.ArrayList(chat_mod.ToolCall) = .empty;
    try applyFrame(arena, arena, twice, &result, &second, &unparsable);
    const kept = keepRunnableCalls(arena, &second);
    try std.testing.expectEqual(@as(usize, 0), kept.duplicate);
    try std.testing.expectEqual(@as(usize, 2), second.items.len);
}

// A call the filter took out is work the run did not do, and the turn carrying
// it goes on as a finished one. So the count is said, and the notice is null
// exactly when nothing was dropped: a turn that dispatched everything it was
// given has nothing to report, and a line on every turn would be one an
// operator learns to skip.
test "a dropped tool call is reported, and a turn that dropped none is not" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const arena = run_state.allocator();

    const malformed =
        \\{"choices":[{"delta":{"tool_calls":[
        \\{"index":0,"function":{"name":"read","arguments":"{}"}},
        \\{"index":1,"id":"call_2","function":{"arguments":"{}"}},
        \\{"index":2,"id":"call_3","function":{"name":"read","arguments":"[]"}}
        \\]}}]}
    ;
    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    var unparsable: usize = 0;
    try applyFrame(arena, arena, malformed, &result, &calls, &unparsable);
    const dropped = keepRunnableCalls(arena, &calls);
    try std.testing.expectEqual(@as(usize, 3), dropped.unusable());
    try std.testing.expectEqual(@as(usize, 0), calls.items.len);

    const notice = droppedCallNotice(arena, "http://x/v1/chat/completions", dropped, 0).?;
    try std.testing.expect(std.mem.indexOf(u8, notice, "missing id: 1, missing name: 1, invalid arguments: 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, "not dispatched") != null);

    // A second delivery of one call is the other reason, and it is named where
    // it happens, so the notice stays null for it. A delivery whose arguments
    // were cut mid-stream is still that second delivery, not an invalid call:
    // the id check runs before the arguments are validated, so the duplicate
    // is refused on the cheap comparison and never pays a validation of bytes
    // that are about to be freed.
    const cut_twice = "{\"choices\":[{\"delta\":{\"tool_calls\":[" ++
        "{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}}," ++
        "{\"index\":1,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\"}}" ++
        "]}}]}";
    var cut: std.ArrayList(chat_mod.ToolCall) = .empty;
    try applyFrame(arena, arena, cut_twice, &result, &cut, &unparsable);
    const cut_dropped = keepRunnableCalls(arena, &cut);
    try std.testing.expectEqual(@as(usize, 1), cut_dropped.duplicate);
    try std.testing.expectEqual(@as(usize, 0), cut_dropped.invalid_arguments);
    try std.testing.expectEqual(@as(usize, 0), cut_dropped.unusable());
    try std.testing.expectEqual(@as(usize, 1), cut.items.len);

    const twice = "{\"choices\":[{\"delta\":{\"tool_calls\":[" ++
        "{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}}," ++
        "{\"index\":1,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}}" ++
        "]}}]}";
    var second: std.ArrayList(chat_mod.ToolCall) = .empty;
    try applyFrame(arena, arena, twice, &result, &second, &unparsable);
    const kept = keepRunnableCalls(arena, &second);
    try std.testing.expectEqual(@as(usize, 0), kept.unusable());
    try std.testing.expect(droppedCallNotice(arena, "http://x/v1/chat/completions", kept, 0) == null);
    try std.testing.expect(droppedCallNotice(arena, "http://x", .{}, 0) == null);
}

test "sparse indices and blank continuation metadata preserve a valid call" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const first =
        \\{"choices":[{"delta":{"tool_calls":[{"index":2,"id":"call_1","function":{"name":"read","arguments":"{\"pa"}}]}}]}
    ;
    for ([_][]const u8{ "null", "5" }) |usage| {
        var result: chat_mod.ChatResult = .{};
        defer result.deinit(gpa);
        var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
        defer chat_mod.deinitCalls(gpa, &calls);
        var unparsable: usize = 0;
        const second = try scratch.allocator().print(
            \\{{"usage":{s},"choices":[{{"delta":{{"tool_calls":[{{"index":2,"id":"","function":{{"name":"","arguments":"th\":\"file.zig\"}}"}}}}]}}}}]}}
        , .{usage});
        try applyFrame(scratch.allocator(), gpa, first, &result, &calls, &unparsable);
        try applyFrame(scratch.allocator(), gpa, second, &result, &calls, &unparsable);
        try std.testing.expectEqual(@as(usize, 0), unparsable);
        const dropped = keepRunnableCalls(gpa, &calls);
        try std.testing.expect(droppedCallNotice(scratch.allocator(), "http://x", dropped, 0) == null);
        try std.testing.expectEqual(@as(usize, 1), calls.items.len);
        try std.testing.expectEqualStrings("call_1", calls.items[0].id);
        try std.testing.expectEqualStrings("read", calls.items[0].name);
        try std.testing.expectEqualStrings("{\"path\":\"file.zig\"}", calls.items[0].args.items);
    }
}

// A relay that reconnects replays the frames it already sent, so the same slot
// is announced twice with the whole argument string both times. Appending the
// second delivery to the first glued two objects together, the call was dropped
// as unreadable, and the work it asked for was never done.
test "a slot the stream announced twice keeps the arguments the provider sent" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const arena = run_state.allocator();

    const one = "{\"choices\":[{\"delta\":{\"tool_calls\":[" ++
        "{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.zig\\\"}\"}}" ++
        "]}}]}";
    const framed = [_][]const u8{ one, one, one };
    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    var unparsable: usize = 0;
    for (framed) |payload| try applyFrame(arena, arena, payload, &result, &calls, &unparsable);

    const dropped = keepRunnableCalls(arena, &calls);
    try std.testing.expectEqual(@as(usize, 0), dropped.unusable());
    try std.testing.expectEqual(@as(usize, 0), dropped.duplicate);
    try std.testing.expectEqual(@as(usize, 1), calls.items.len);
    try std.testing.expectEqualStrings("call_1", calls.items[0].id);
    try std.testing.expectEqualStrings("read", calls.items[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"a.zig\"}", calls.items[0].args.items);
}

// A provider that pads the argument object it sends with trailing
// whitespace still ends a whole object, so a replay of that padded
// delivery resets the slot like any other: reading only the very last
// byte glued the second copy onto the padded first and dropped the call.
test "a replay of whitespace-padded arguments still resets the slot" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const arena = run_state.allocator();

    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    defer chat_mod.deinitCalls(arena, &calls);

    try applyCallDelta(arena, .{ .integer = 0 }, "call_1", "read", "{\"path\":\"a.zig\"} ", &result, &calls);
    try applyCallDelta(arena, .{ .integer = 0 }, "call_1", "read", "{\"path\":\"a.zig\"} ", &result, &calls);

    const dropped = keepRunnableCalls(arena, &calls);
    try std.testing.expectEqual(@as(usize, 0), dropped.unusable());
    try std.testing.expectEqualStrings("{\"path\":\"a.zig\"} ", calls.items[0].args.items);
}

// A call streamed one argument at a time is the ordinary shape and is not a
// replay: no fragment re-announces the id, so the pieces concatenate into one object.
test "a call streamed in fragments still reads as one argument object" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const arena = run_state.allocator();

    const head = "{\"choices\":[{\"delta\":{\"tool_calls\":[" ++
        "{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\": \\\"ls\"}}" ++
        "]}}]}";
    const tail = "{\"choices\":[{\"delta\":{\"tool_calls\":[" ++
        "{\"index\":0,\"function\":{\"arguments\":\" -l\\\"}\"}}" ++
        "]}}]}";
    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    var unparsable: usize = 0;
    try applyFrame(arena, arena, head, &result, &calls, &unparsable);
    try applyFrame(arena, arena, tail, &result, &calls, &unparsable);

    const dropped = keepRunnableCalls(arena, &calls);
    try std.testing.expectEqual(@as(usize, 0), dropped.unusable());
    try std.testing.expectEqualStrings("{\"command\": \"ls -l\"}", calls.items[0].args.items);
}

test "arguments for rejected tool calls still consume the response byte allowance" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const chunk = chat_mod.repeat(65536, "x");
    const frame = try arena.print("{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":{d},\"function\":{{\"arguments\":\"{s}\"}}}}]}}}}]}}", .{ max_tool_calls, chunk });
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();
    for (0..max_response_bytes / chunk.len + 1) |_| try sink.feed(frame);
    try std.testing.expectEqual(max_response_bytes, sink.result.streamed);
    try std.testing.expect(sink.result.dropped);
    try std.testing.expectEqual(@as(usize, 0), sink.calls.items.len);
    try std.testing.expectEqual(@as(usize, 257), sink.result.over_cap_fragments);
}

test "a tool call past the parallel-call ceiling is counted and reported" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const arena = run_state.allocator();

    var buf: [512]u8 = undefined;
    const past = std.mem.print(&buf, "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[" ++
        "{{\"index\":0,\"id\":\"call_0\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{}}\"}}}}," ++
        "{{\"index\":{d},\"id\":\"call_past\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{}}\"}}}}" ++
        "]}}}}]}}", .{max_tool_calls}) catch unreachable;
    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    var unparsable: usize = 0;
    try applyFrame(arena, arena, past, &result, &calls, &unparsable);
    // The call past the cap is not retained and cannot grow the call list.
    try std.testing.expectEqual(@as(usize, 1), calls.items.len);
    try std.testing.expectEqual(@as(usize, 1), result.over_cap_fragments);

    const notice = droppedCallNotice(arena, "http://x", .{}, result.over_cap_fragments).?;
    try std.testing.expect(std.mem.indexOf(u8, notice, "1 tool-call fragment(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, "not dispatched") != null);

    // Count fragments without claiming how many calls they belong to.
    result.over_cap_fragments = 0;
    for (0..4) |_| {
        const part = std.mem.print(&buf, "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[" ++
            "{{\"index\":{d},\"function\":{{\"arguments\":\"[1, 2\"}}}}" ++
            "]}}}}]}}", .{max_tool_calls}) catch unreachable;
        try applyFrame(arena, arena, part, &result, &calls, &unparsable);
    }
    try std.testing.expectEqual(@as(usize, 4), result.over_cap_fragments);
    result.over_cap_fragments = 0;
    for (0..4) |i| {
        try applyCallDelta(arena, .{ .integer = @intCast(max_tool_calls + i % 2) }, null, null, "x", &result, &calls);
    }
    try std.testing.expectEqual(@as(usize, 4), result.over_cap_fragments);

    // Calls and fragments are different units, so each count names its unit.
    const joined = droppedCallNotice(arena, "http://x", .{ .missing_id = 3 }, 2).?;
    try std.testing.expect(std.mem.indexOf(u8, joined, "3 tool call(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "2 additional tool-call fragment(s)") != null);

    // An index that saturates rather than wrapping is the same case: the cap is
    // what catches it, and it is counted. An unreadable or negative index
    // saturates the same way, so its fragment is counted over-cap rather
    // than glued onto slot zero; a missing index still means slot zero.
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .number_string = "not a number" }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 1), result.over_cap_fragments);
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .integer = -1 }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 1), result.over_cap_fragments);
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .float = -1.0 }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 1), result.over_cap_fragments);
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .float = std.math.nan(f64) }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 1), result.over_cap_fragments);
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .float = 1e30 }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 1), result.over_cap_fragments);
    // A fractional index names no slot: truncating it would glue its
    // fragments onto the call below it (`0.9` onto slot 0), so it is
    // counted over-cap like a negative one. An integral float keeps its
    // slot, as an integer index does.
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .float = 0.9 }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 1), result.over_cap_fragments);
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .float = 1.9 }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 1), result.over_cap_fragments);
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .float = 0.0 }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 0), result.over_cap_fragments);
    // Quoted spellings read the same: "0.9" names no slot, "0.0" is slot 0.
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .string = "0.9" }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 1), result.over_cap_fragments);
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .string = "0.0" }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 0), result.over_cap_fragments);
    // A leading-point quoted spelling is the same number bare: ".0" is
    // slot 0 as bare `0.0` is, ".9" names no slot as bare `0.9` does.
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .string = ".9" }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 1), result.over_cap_fragments);
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .string = ".0" }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 0), result.over_cap_fragments);
    // Infinity is no integral index: `@floor(inf) == inf` holds, so the
    // integral test alone would pass it on to the saturating reader.
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .float = std.math.inf(f64) }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 1), result.over_cap_fragments);
    // A missing index is slot zero, the single-call stream that omits it.
    result.over_cap_fragments = 0;
    try applyCallDelta(arena, .{ .null = {} }, null, null, null, &result, &calls);
    try std.testing.expectEqual(@as(usize, 0), result.over_cap_fragments);
    try std.testing.expectEqual(@as(usize, 1), calls.items.len);
}

// The declared shapes are a speedup, not a filter: a provider is free to send
// fields neither shape names, and nested junk inside a delta must not cost the
// frame. Anything the declared shapes cannot hold at all lands on the generic
// parse behind them, which is still there and still correct.
test "a frame with fields the shapes do not name still lands" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed(
        \\{"id":"gen-1","object":"chat.completion.chunk","created":1,"model":"m","system_fingerprint":"fp","service_tier":"scale",
        \\ "choices":[{"index":0,"logprobs":null,"finish_reason":null,
        \\ "delta":{"role":"assistant","content":"caf\u00e9","vendor_extra":{"nested":[1,2,{"deep":null}]}},"extra":true}]}
    );
    // The escape is resolved, so the model sees the character and not the
    // six bytes it was sent as.
    try std.testing.expectEqualStrings("caf\u{00e9}", sink.result.content.items);

    // A frame the declared shapes cannot hold falls through to the generic
    // parse, which still reads the content and the tool call out of it.
    sink.result.content.clearRetainingCapacity();
    try sink.feed(
        \\{"choices":[{"delta":{"content":"fallback","tool_calls":[{"index":0,"id":"c1","type":"function",
        \\ "function":{"name":"read","arguments":"{}"}}]}}],"unknown_top":{"a":[1,2]}}
    );
    try std.testing.expectEqualStrings("fallback", sink.result.content.items);
    try std.testing.expectEqual(@as(usize, 1), sink.calls.items.len);
    try std.testing.expectEqualStrings("read", sink.calls.items[0].name);
}

// The model the provider says answered, not the one the run asked for. A
// gateway routes a name to whichever snapshot it holds, so a record carrying
// only the request's name cannot say which model produced a run, and two runs
// of one command compare as equal when the weights behind them were not.
test "what answered a response is kept, and a later frame that omits it does not erase it" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed(
        \\{"id":"gen-1","model":"deepseek/deepseek-v4-flash-0726","system_fingerprint":"fp_aaa","choices":[{"delta":{"content":"a"}}]}
    );
    try std.testing.expectEqualStrings("deepseek/deepseek-v4-flash-0726", sink.result.served_model);
    try std.testing.expectEqualStrings("fp_aaa", sink.result.fingerprint);

    // Repeated on every chunk of a stream, which is why the fields are not
    // re-copied, and a frame that omits them leaves what the first one said.
    try sink.feed(
        \\{"id":"gen-2","model":"deepseek/deepseek-v4-flash-0726","system_fingerprint":"fp_aaa","choices":[{"delta":{"content":"b"}}]}
    );
    try sink.feed(
        \\{"id":"gen-3","choices":[{"delta":{"content":"c"}}]}
    );
    try std.testing.expectEqualStrings("deepseek/deepseek-v4-flash-0726", sink.result.served_model);
    try std.testing.expectEqualStrings("fp_aaa", sink.result.fingerprint);

    // The generic path, which is where a frame the declared shapes cannot hold
    // lands, reads the same two fields.
    try sink.feed(
        \\{"model":"other/other-0731","system_fingerprint":"fp_bbb","unknown_top":{"a":[1,2]},"choices":[{"delta":{"content":"d"}}]}
    );
    try std.testing.expectEqualStrings("other/other-0731", sink.result.served_model);
    try std.testing.expectEqualStrings("fp_bbb", sink.result.fingerprint);

    // A frame whose `model` is a number rather than a string carries no name to
    // record, so it leaves the one that is standing rather than blanking it.
    try sink.feed(
        \\{"model":7,"choices":[{"delta":{"content":"e"}}]}
    );
    try std.testing.expectEqualStrings("other/other-0731", sink.result.served_model);
}

// The strings `served_model` and `fingerprint` hold are this run's own, so a
// turn that ends releases them with the rest of the response.
test "the served model and fingerprint are released with the response" {
    const gpa = std.testing.allocator;
    var result: chat_mod.ChatResult = .{};
    try chat_mod.recordServed(gpa, &result, "served/one", "fp_one");
    // The same values again change nothing and leave nothing to release twice.
    try chat_mod.recordServed(gpa, &result, "served/one", "fp_one");
    try chat_mod.recordServed(gpa, &result, "served/two", null);
    try std.testing.expectEqualStrings("served/two", result.served_model);
    try std.testing.expectEqualStrings("fp_one", result.fingerprint);
    result.deinit(gpa);
}

// A provider that fails after the first tokens cannot say so in a status line:
// the response head was 200 and the failure arrives as a frame. Nothing about
// the frames around it marks the turn, so a stream read on its own is a stream
// the provider finished, and a turn that had already said something is put on
// stdout as a whole answer. The report has to survive into the turn's notice.
test "stream error reports follow JSON field spelling and null means no failure" {
    const cases = [_]struct { frame: []const u8, message: []const u8 }{
        .{ .frame = "{\"error\" : {\"message\":\"boom\"}}", .message = "boom" },
        .{ .frame = "{\"\\u0065rror\":{\"message\":\"boom\"}}", .message = "boom" },
        .{ .frame = "{\"error\":null}", .message = "" },
        .{ .frame = "{\"error\":\nnull}", .message = "" },
        .{ .frame = "{\"error\":null,\"choices\":\"generic path\"}", .message = "" },
        .{ .frame = "{\"extra\":{\"error\":{\"message\":\"nested\"}}}", .message = "" },
    };
    for (cases) |case| {
        var sink = FrameSink.init(std.testing.allocator);
        defer sink.deinit();
        try sink.feed(case.frame);
        try std.testing.expectEqualStrings(case.message, sink.result.stream_error);
    }
}

test "a failure the provider reported in the stream is kept, in its own words" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed(
        \\{"id":"gen-1","model":"m","choices":[{"delta":{"content":"partial answer"}}]}
    );
    try std.testing.expectEqual(@as(usize, 0), sink.result.stream_error.len);

    try sink.feed(
        \\{"error":{"code":"provider_error","message":"upstream timed out mid-generation"}}
    );
    try std.testing.expectEqualStrings("provider_error: upstream timed out mid-generation", sink.result.stream_error);
    // The text that arrived before the failure is untouched, so the notice can
    // say what is on stdout is a prefix of what the provider meant to send.
    try std.testing.expectEqualStrings("partial answer", sink.result.content.items);

    // A gateway that reports the same failure in every frame after it says it
    // once: the first is the cause, and the rest are it repeated.
    try sink.feed(
        \\{"error":{"message":"second report"}}
    );
    try std.testing.expectEqualStrings("provider_error: upstream timed out mid-generation", sink.result.stream_error);

    // A frame reporting a failure the provider sent no reason for still ends the
    // turn: the notice needs words, not silence.
    const gpa = std.testing.allocator;
    var bare: chat_mod.ChatResult = .{};
    try noteStreamError(gpa, &bare, null);
    try std.testing.expect(bare.stream_error.len == 0);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, "{\"error\":{}}", .{});
    defer parsed.deinit();
    try noteStreamError(gpa, &bare, parsed.value.object.get("error"));
    try std.testing.expectEqualStrings("the provider reported an error and named no reason", bare.stream_error);
    bare.deinit(gpa);

    // The same report sent as the member's own value rather than as an object
    // under it. `bare` cannot be reused: the first report is the one kept, so
    // this needs the run the shape arrives in, which is the one `feed` builds.
    var own_value: chat_mod.ChatResult = .{};
    var own_parsed = try std.json.parseFromSlice(std.json.Value, gpa, "{\"error\":\"boom\"}", .{});
    defer own_parsed.deinit();
    try noteStreamError(gpa, &own_value, own_parsed.value.object.get("error"));
    try std.testing.expectEqualStrings("boom", own_value.stream_error);
    own_value.deinit(gpa);
}

// A generation the provider cut at `max_tokens` arrives with a clean
// terminator, so nothing else in the run knows the answer is a prefix of what
// the model meant to say. The reason has to survive the frame that carries it.
test "a response cut at the generation ceiling says so" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();

    try sink.feed("{\"choices\":[{\"delta\":{\"content\":\"half a sen\"}}]}");
    try std.testing.expectEqualStrings("", sink.result.finish_reason);

    try sink.feed("{\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}");
    try std.testing.expectEqualStrings("length", sink.result.finish_reason);

    // A later frame's reason replaces the earlier one, and the string is
    // copied out of the frame arena, which the caller resets after every frame.
    try sink.feed("{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}");
    try std.testing.expectEqualStrings("stop", sink.result.finish_reason);

    // A reason that is not a string, or is null, leaves the last one standing.
    try sink.feed("{\"choices\":[{\"delta\":{},\"finish_reason\":7}]}");
    try sink.feed("{\"choices\":[{\"delta\":{},\"finish_reason\":null}]}");
    try std.testing.expectEqualStrings("stop", sink.result.finish_reason);
}

test "a tool call index past the cap is dropped, not allocated" {
    // The cap is 64 calls, so index 63 is the last one the run keeps and 64 is
    // the first it drops. A far index would pass under a cap placed anywhere in
    // four orders of magnitude; the pair either side of the number is what pins
    // it, and a cap one too high or one too low keeps the wrong one of them.
    // Every call carries an id and an object argument, so the run's own
    // unusable-call sweep cannot empty the list and hide which side of the cap
    // the call fell.
    for ([_]struct { index: u32, slots: usize, kept: usize }{
        .{ .index = 0, .slots = 1, .kept = 1 },
        .{ .index = 63, .slots = 64, .kept = 1 },
        .{ .index = 64, .slots = 0, .kept = 0 },
        .{ .index = 1000, .slots = 0, .kept = 0 },
        .{ .index = 4000000000, .slots = 0, .kept = 0 },
    }) |case| {
        var sink = FrameSink.init(std.testing.allocator);
        defer sink.deinit();
        const frame = try std.testing.allocator.print(
            "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":{d},\"id\":\"call_1\",\"function\":{{\"name\":\"bash\",\"arguments\":\"{{}}\"}}}}]}}}}]}}",
            .{case.index},
        );
        defer std.testing.allocator.free(frame);
        try sink.feed(frame);
        // An index sizes the list, so the last call kept sits at its own index
        // and the slots below it are the placeholders the sweep drops.
        try std.testing.expectEqual(case.slots, sink.calls.items.len);
        _ = keepRunnableCalls(sink.run.allocator(), &sink.calls);
        try std.testing.expectEqual(case.kept, sink.calls.items.len);
        if (case.slots != 0) try std.testing.expectEqualStrings("call_1", sink.calls.items[0].id);
    }

    // An index past the cap is dropped before the slots below it are filled, so
    // it allocates nothing: the list a four-billion index would otherwise size
    // is never built. The run arena is the counter, because a list that grew
    // would grow it.
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();
    try sink.feed("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":4000000000,\"function\":{\"name\":\"bash\"}}]}}]}");
    try std.testing.expectEqual(@as(usize, 0), sink.calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), sink.run.queryCapacity());
}

// The name and the id of a streamed tool call are copies the run allocator
// owns, so releasing the response has to release them with its other buffers.
test "a response releases the copies it made of a tool call" {
    const gpa = std.testing.allocator;
    // The scratch arena is the one the stream loop resets after every frame;
    // the run allocator is the one the copies outlive.
    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();

    var result: chat_mod.ChatResult = .{};
    var calls: std.ArrayList(chat_mod.ToolCall) = .empty;
    var unparsable: usize = 0;
    const payload = "{\"choices\":[{\"delta\":{\"tool_calls\":[" ++
        "{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}}" ++
        "]}}]}";
    try applyFrame(scratch_state.allocator(), gpa, payload, &result, &calls, &unparsable);
    result.calls = calls;
    try std.testing.expectEqualStrings("call_1", result.calls.items[0].id);
    try std.testing.expectEqualStrings("read", result.calls.items[0].name);

    // The testing allocator reports the copies the response kept past deinit.
    result.deinit(gpa);
}

// One `data:` payload is the largest untrusted input this binary parses: it
// arrives over the network, and every byte of it that survives the fold is
// copied into the next request body or dispatched as a tool call. The stream
// reader in `main.zig` already feeds whole streams of arbitrary bytes through
// `FrameSink`; this harness takes one frame at a time, writes it as JSON from
// fuzzed parts, and asserts what the frame is supposed to add to the response.
// A fuzzer proves a crash exists, and these assertions are what turn a wrong
// count or a lost fragment into a failure it can see.
//
// `std.testing.fuzz` runs this corpus on every `zig build test`, and through
// the fuzzer's mutations when the test binary is built in fuzz mode. The
// corpus entries are whole provider frames, read raw; the parts below are
// only reached once the binary is built in fuzz mode, which is where the
// mutations that reach them come from.
const frame_corpus = [_][]const u8{
    "",
    " ",
    "null",
    "5",
    "\"a string\"",
    "[]",
    "{",
    "{}",
    "{\"choices\":null}",
    "{\"choices\":[null]}",
    "{\"usage\":{\"prompt_tokens\":\"nope\"}}",
    "{\"choices\":[{\"delta\":{\"content\":\"a\\ud800b\"}}]}",
    "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1e300}]}}]}",
    "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"arguments\":\"{\\\"a\\\":\"}}]}}]}",
    "{\"error\":{\"message\":\"upstream\",\"type\":\"server_error\"}}",
    "{\"model\":\"m\",\"system_fingerprint\":\"fp\",\"choices\":[{\"finish_reason\":\"stop\"}]}",
};

test "a fuzzed provider frame is counted the way the payload says it should be" {
    try std.testing.fuzz({}, fuzzFrame, .{ .corpus = &frame_corpus });
}

fn fuzzFrame(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;

    // The raw half first: whatever the fuzzer's bytes spell, a frame that is
    // not a JSON object is counted once and nothing else, and a frame that is
    // one and carries no usage block is never counted. That is the only thing
    // `unparsable` means, and a counter the reader can move for any other
    // reason is a count the operator reads as a frame the run could not parse.
    var raw: [4 * 1024]u8 = undefined;
    const payload: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];
    try checkRawAccounting(gpa, payload);

    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    // Whole tokens rather than raw bytes, so the frame written below is the
    // valid UTF-8 the parser is written against; a frame that is not valid
    // JSON is the raw half's job, and this half exists to reach the fold.
    var text: [512]u8 = undefined;
    const content = fuzzText(smith, &text);
    var arg_buf: [512]u8 = undefined;
    const args = fuzzText(smith, &arg_buf);
    var name_buf: [128]u8 = undefined;
    const name = fuzzText(smith, &name_buf);
    var id_buf: [128]u8 = undefined;
    const id = fuzzText(smith, &id_buf);
    const prompt: u64 = smith.value(u32);
    const completion: u64 = smith.value(u32);
    const total: u64 = smith.value(u32);

    const shape: FrameShape = @fromBackingInt(@intCast(smith.index(@typeInfo(FrameShape).@"enum".field_names.len)));
    // An index past the cap, and past it by a fuzzed amount, because the count
    // of what was dropped is read off the first index over the line.
    const index = if (shape == .over_cap_call) max_tool_calls + smith.index(4) else 0;

    var sink = FrameSink.init(gpa);
    defer sink.deinit();
    try sink.feed(try buildFrame(arena, .{
        .shape = shape,
        .content = content,
        .args = args,
        .name = name,
        .id = id,
        .index = index,
        .prompt = prompt,
        .completion = completion,
        .total = total,
    }));

    // The frame was written as JSON, so the reader had to read it: a count
    // against a frame the harness built itself is a count of a frame the
    // provider never sent.
    try std.testing.expectEqual(@as(usize, 0), sink.unparsable);
    try std.testing.expectEqual(prompt, sink.result.prompt_tokens);
    try std.testing.expectEqual(completion, sink.result.completion_tokens);
    try std.testing.expectEqual(folded_total(total, prompt, completion), sink.result.total_tokens);
    try std.testing.expectEqual(total != 0, sink.result.total_from_provider);

    // One budget for the whole response, spent on the text and the arguments
    // together, and every fragment the frame carried is in it.
    const want_streamed = (if (shape.hasContent()) content.len else 0) +
        (if (shape.hasCall()) args.len else 0);
    try std.testing.expectEqual(want_streamed, sink.result.streamed);
    try std.testing.expect(sink.result.streamed <= max_response_bytes);
    try std.testing.expectEqualStrings(if (shape.hasContent()) content else "", sink.result.content.items);

    if (shape == .over_cap_call) {
        // An index past the cap drops the call and counts the fragment.
        try std.testing.expectEqual(@as(usize, 0), sink.calls.items.len);
        try std.testing.expectEqual(@as(usize, 1), sink.result.over_cap_fragments);
        return;
    }
    if (!shape.hasCall()) {
        try std.testing.expectEqual(@as(usize, 0), sink.calls.items.len);
        return;
    }
    try std.testing.expectEqual(@as(usize, 1), sink.calls.items.len);
    try std.testing.expectEqualStrings(id, sink.calls.items[0].id);
    try std.testing.expectEqualStrings(name, sink.calls.items[0].name);
    try std.testing.expectEqualStrings(args, sink.calls.items[0].args.items);
}

/// What one provider frame carries besides its usage block. The five are the
/// shapes a real provider sends, and each is a different path through the fold:
/// two that only add text, two that announce a call, and one whose index is
/// past the cap and is dropped for it.
const FrameShape = enum {
    content,
    call,
    over_cap_call,
    usage_only,
    content_and_call,

    /// Whether the frame's delta carries answer text.
    pub fn hasContent(self: FrameShape) bool {
        return self == .content or self == .content_and_call;
    }

    /// Whether the frame's delta announces a tool call.
    pub fn hasCall(self: FrameShape) bool {
        return self == .call or self == .over_cap_call or self == .content_and_call;
    }
};

const FrameParts = struct {
    shape: FrameShape,
    content: []const u8,
    args: []const u8,
    name: []const u8,
    id: []const u8,
    index: usize,
    prompt: u64,
    completion: u64,
    total: u64,
};

/// One frame written as JSON from the parts, which is the shape `applyFrame`
/// is written against. Byte mutations of a seed never spell a frame, so the
/// fold is only reached through this.
fn buildFrame(arena: std.mem.Allocator, parts: FrameParts) ![]const u8 {
    var buf = chat_mod.JsonBuf.init(arena);
    const w = buf.writer();
    try w.print("{{\"usage\":{{\"prompt_tokens\":{d},\"completion_tokens\":{d},\"total_tokens\":{d}}},\"choices\":[{{\"delta\":{{", .{
        parts.prompt,
        parts.completion,
        parts.total,
    });
    if (parts.shape.hasContent()) {
        try w.writeAll("\"content\":");
        try chat_mod.writeJsonString(w, parts.content);
        if (parts.shape.hasCall()) try w.writeAll(",");
    }
    if (parts.shape.hasCall()) {
        try w.writeAll("\"tool_calls\":[{\"index\":");
        try w.print("{d}", .{parts.index});
        try w.writeAll(",\"id\":");
        try chat_mod.writeJsonString(w, parts.id);
        try w.writeAll(",\"function\":{\"name\":");
        try chat_mod.writeJsonString(w, parts.name);
        try w.writeAll(",\"arguments\":");
        try chat_mod.writeJsonString(w, parts.args);
        try w.writeAll("}}]"); // the function, the call, and the array of them
    }
    try w.writeAll("}}]}"); // the delta, the choice, the array, and the frame
    return buf.items();
}

// The fuzzer reaches all five shapes by mutation, and the corpus entries above
// are read raw, so a shape the harness stopped writing would take a whole
// `zig build test` to notice. This one walks them in order: each is a frame
// the fold is asked about, and an assertion that cannot fail is not a test.
test "every frame shape the harness writes is a frame the fold reads" {
    const gpa = std.testing.allocator;
    var i: usize = 0;
    while (i < @typeInfo(FrameShape).@"enum".field_names.len) : (i += 1) {
        const shape: FrameShape = @fromBackingInt(@intCast(i));
        var state = std.heap.ArenaAllocator.init(gpa);
        defer state.deinit();
        const arena = state.allocator();

        var sink = FrameSink.init(gpa);
        defer sink.deinit();
        try sink.feed(try buildFrame(arena, .{
            .shape = shape,
            .content = "hi",
            .args = "{\"command\":\"ls\"}",
            .name = "bash",
            .id = "call_1",
            .index = if (shape == .over_cap_call) max_tool_calls else 0,
            .prompt = 11,
            .completion = 22,
            .total = 33,
        }));
        // A frame the harness wrote and the fold could not read would leave
        // every assertion below vacuous, so the read is asserted first.
        try std.testing.expectEqual(@as(usize, 0), sink.unparsable);
        try std.testing.expectEqualStrings(if (shape.hasContent()) "hi" else "", sink.result.content.items);
        const want_calls: usize = if (shape == .over_cap_call) 0 else if (shape.hasCall()) 1 else 0;
        try std.testing.expectEqual(want_calls, sink.calls.items.len);
        if (want_calls == 1) try std.testing.expectEqualStrings("bash", sink.calls.items[0].name);
        try std.testing.expectEqual(@as(usize, if (shape == .over_cap_call) 1 else 0), sink.result.over_cap_fragments);
    }
}

/// The total a usage block folds to: the provider's own when it sent one that
/// is not zero, the sum of the parts otherwise.
fn folded_total(total: u64, prompt: u64, completion: u64) u64 {
    return if (total != 0) total else prompt +| completion;
}

/// Feeds one arbitrary payload and checks the only count a payload the harness
/// did not write decides on its own: whether it is counted unreadable. The
/// usage block is left out of the assertion, because a counter in it spelled
/// as something that is not a number is counted too, and this is the harness
/// that says so is right.
fn checkRawAccounting(gpa: std.mem.Allocator, payload: []const u8) !void {
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, payload, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var sink = FrameSink.init(gpa);
            defer sink.deinit();
            try sink.feed(payload);
            try std.testing.expectEqual(@as(usize, 1), sink.unparsable);
            return;
        },
    };

    var sink = FrameSink.init(gpa);
    defer sink.deinit();
    try sink.feed(payload);
    if (root != .object) {
        try std.testing.expectEqual(@as(usize, 1), sink.unparsable);
        return;
    }
    if (root.object.get("usage") == null)
        try std.testing.expectEqual(@as(usize, 0), sink.unparsable);
    try std.testing.expect(sink.result.streamed <= max_response_bytes);
    try std.testing.expect(sink.calls.items.len <= max_tool_calls);
    // Retained bytes are charged, and discarded calls spend the allowance too.
    var held: usize = sink.result.content.items.len + sink.result.reasoning_content.items.len;
    for (sink.calls.items) |call| held += call.args.items.len;
    try std.testing.expect(held <= sink.result.streamed);
    if (sink.result.over_cap_fragments == 0) try std.testing.expectEqual(held, sink.result.streamed);
}

/// The strings a delta carries, drawn as whole tokens: a token list is the
/// only way to keep the frame the harness writes valid JSON without writing
/// the fuzzer's own escape, which would be the code under test judging itself.
const fuzz_text_tokens = [_][]const u8{
    "",
    " ",
    "\n",
    "\t",
    "\x00",
    "\\",
    "\"",
    "{",
    "}",
    "hello",
    "wor",
    "ld",
    "é",
    "日本",
    "\u{1f680}",
};

fn fuzzText(smith: *std.testing.Smith, buf: []u8) []const u8 {
    var len: usize = 0;
    var count: usize = 0;
    while (count < 8) : (count += 1) {
        const token = fuzz_text_tokens[smith.index(fuzz_text_tokens.len)];
        if (token.len > buf.len - len) break;
        @memcpy(buf[len..][0..token.len], token);
        len += token.len;
    }
    return buf[0..len];
}

// A response is a sequence of frames, and the fold carries state across them:
// one call's arguments arrive as fragments, the answer text is the fragments
// in order, and the counters are folded rather than replaced. None of that is
// reachable from a single frame, so this harness feeds several of them into
// one sink and asserts the result is the concatenation the frames spell. The
// `main.zig` stream harness reads whole streams of arbitrary bytes and checks
// the request body they produce; this one is the other half, the arithmetic
// behind that body.
//
// `std.testing.fuzz` runs this corpus on every `zig build test`, and through
// the fuzzer's mutations when the test binary is built in fuzz mode.
const sequence_corpus = [_][]const u8{
    "",
    "a",
    "{\"choices\":[{\"delta\":{\"content\":\"a\"}}]}",
    "{\"usage\":{\"prompt_tokens\":1,\"completion_tokens\":2}}",
    "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\"}}]}}]}",
    "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"ls\\\"}\"}}]}}]}",
    "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":7,\"function\":{\"arguments\":\"{}\"}}]}}]}",
    "not json",
};

test "a fuzzed frame sequence folds to the concatenation the frames spell" {
    try std.testing.fuzz({}, fuzzFrameSequence, .{ .corpus = &sequence_corpus });
}

fn fuzzFrameSequence(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    var seed: [512]u8 = undefined;
    _ = if (smith.in) |s| s else seed[0..smith.slice(&seed)];

    const index = smith.index(max_tool_calls);
    var id_buf: [128]u8 = undefined;
    const id = fuzzText(smith, &id_buf);
    var name_buf: [128]u8 = undefined;
    const name = fuzzText(smith, &name_buf);

    // What the frames are expected to add, grown beside the frames that add
    // it. The harness cannot check the concatenation any other way: the frames
    // are written here and the fold runs inside the module.
    var want_text: std.ArrayList(u8) = .empty;
    defer want_text.deinit(gpa);
    var want_args: std.ArrayList(u8) = .empty;
    defer want_args.deinit(gpa);
    var want_calls: usize = 0;
    var want_prompt: u64 = 0;
    var want_completion: u64 = 0;
    var want_total: u64 = 0;
    var want_total_from_provider = false;
    var want_unparsable: usize = 0;

    var sink = FrameSink.init(gpa);
    defer sink.deinit();

    // The frame every sequence opens with: a call announced at an index the
    // fuzzer chose, so the list grows to that index and the fragments that
    // follow have a slot to land in.
    try sink.feed(try frameWithCall(arena, index, id, name, ""));
    want_calls = index + 1;

    const count = 1 + smith.index(4);
    var step: usize = 0;
    while (step < count) : (step += 1) {
        switch (smith.index(4)) {
            0 => {
                var buf: [512]u8 = undefined;
                const text = fuzzText(smith, &buf);
                try want_text.appendSlice(gpa, text);
                try sink.feed(try frameWithContent(arena, text));
            },
            1 => {
                var buf: [512]u8 = undefined;
                const piece = fuzzText(smith, &buf);
                try want_args.appendSlice(gpa, piece);
                try sink.feed(try frameWithCall(arena, index, null, null, piece));
            },
            2 => {
                const prompt: u64 = smith.value(u32);
                const completion: u64 = smith.value(u32);
                const total: u64 = smith.value(u32);
                want_prompt = prompt;
                want_completion = completion;
                want_total = folded_total(total, prompt, completion);
                want_total_from_provider = total != 0;
                try sink.feed(try frameWithUsage(arena, prompt, completion, total));
            },
            else => {
                // A frame of raw bytes, so the sequence carries the frames a
                // provider sends and the ones it never should. Only the
                // unreadable ones are fed: a readable frame would carry
                // content, a call or a usage block of its own, and the
                // expectations above are the sum of the frames written here
                // beside them. What a readable arbitrary frame folds to is
                // `fuzzFrame`'s business, and it is checked there.
                var buf: [1024]u8 = undefined;
                const raw: []const u8 = if (smith.in) |s| s else buf[0..smith.slice(&buf)];
                const root = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch null;
                if (root == null or root.? != .object) {
                    try sink.feed(raw);
                    want_unparsable += 1;
                }
            },
        }
    }

    try std.testing.expectEqual(want_calls, sink.calls.items.len);
    try std.testing.expectEqualStrings(id, sink.calls.items[index].id);
    try std.testing.expectEqualStrings(name, sink.calls.items[index].name);
    try std.testing.expectEqualStrings(want_args.items, sink.calls.items[index].args.items);
    try std.testing.expectEqualStrings(want_text.items, sink.result.content.items);
    try std.testing.expectEqual(want_prompt, sink.result.prompt_tokens);
    try std.testing.expectEqual(want_completion, sink.result.completion_tokens);
    try std.testing.expectEqual(want_total, sink.result.total_tokens);
    try std.testing.expectEqual(want_total_from_provider, sink.result.total_from_provider);
    // A frame that is not a JSON object is counted once and no more, whatever
    // else the sequence did.
    try std.testing.expectEqual(want_unparsable, sink.unparsable);
    try std.testing.expect(sink.result.streamed <= max_response_bytes);
    try std.testing.expectEqual(sink.result.content.items.len + want_args.items.len, sink.result.streamed);
}

// The corpus entries above are one frame each, and the fuzzer is what walks
// the sequence, so every assertion in `fuzzFrameSequence` would go unchecked
// on a run that never fuzzed. This is the sequence the harness builds, spelled
// out: an announced call, a content frame, an argument fragment, a usage
// trailer and a frame that is not JSON at all, which is every step it can
// take. The same five expectations, from the same builders.
test "a sequence of frames folds to what the five of them spell between them" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    var sink = FrameSink.init(gpa);
    defer sink.deinit();
    try sink.feed(try frameWithCall(arena, 2, "call_1", "bash", ""));
    try sink.feed(try frameWithContent(arena, "Hello"));
    try sink.feed(try frameWithCall(arena, 2, null, null, "{\"comm"));
    try sink.feed(try frameWithUsage(arena, 11, 22, 0));
    try sink.feed("not json");

    // The index grew the list to the slot the call was announced at, and the
    // two slots before it are the walk's placeholders.
    try std.testing.expectEqual(@as(usize, 3), sink.calls.items.len);
    try std.testing.expectEqualStrings("call_1", sink.calls.items[2].id);
    try std.testing.expectEqualStrings("bash", sink.calls.items[2].name);
    try std.testing.expectEqualStrings("{\"comm", sink.calls.items[2].args.items);
    try std.testing.expectEqualStrings("Hello", sink.result.content.items);
    // No total of the provider's, so the sum of the parts stands in for it.
    try std.testing.expectEqual(@as(u64, 33), sink.result.total_tokens);
    try std.testing.expect(!sink.result.total_from_provider);
    try std.testing.expectEqual(@as(usize, 1), sink.unparsable);
    try std.testing.expectEqual("Hello".len + "{\"comm".len, sink.result.streamed);
}

fn frameWithCall(arena: std.mem.Allocator, index: usize, id: ?[]const u8, name: ?[]const u8, args: []const u8) ![]const u8 {
    var buf = chat_mod.JsonBuf.init(arena);
    const w = buf.writer();
    try w.print("{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":{d}", .{index});
    if (id) |v| {
        try w.writeAll(",\"id\":");
        try chat_mod.writeJsonString(w, v);
    }
    try w.writeAll(",\"function\":{");
    var member = false;
    if (name) |v| {
        try w.writeAll("\"name\":");
        try chat_mod.writeJsonString(w, v);
        member = true;
    }
    if (member) try w.writeAll(",");
    try w.writeAll("\"arguments\":");
    try chat_mod.writeJsonString(w, args);
    try w.writeAll("}}]}}]}");
    return buf.items();
}

fn frameWithContent(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var buf = chat_mod.JsonBuf.init(arena);
    const w = buf.writer();
    try w.writeAll("{\"choices\":[{\"delta\":{\"content\":");
    try chat_mod.writeJsonString(w, text);
    try w.writeAll("}}]}");
    return buf.items();
}

fn frameWithUsage(arena: std.mem.Allocator, prompt: u64, completion: u64, total: u64) ![]const u8 {
    var buf = chat_mod.JsonBuf.init(arena);
    const w = buf.writer();
    try w.print("{{\"usage\":{{\"prompt_tokens\":{d},\"completion_tokens\":{d},\"total_tokens\":{d}}},\"choices\":[]}}", .{
        prompt,
        completion,
        total,
    });
    return buf.items();
}

// The declared parse and the generic parse are two forms of one frame: the
// first is taken when the whole payload matches the declared frame, the
// second when it does not, and a provider never says which one a frame took.
// Every field either form folds must therefore land the same way, or the
// same response folds differently by which spellings a gateway happened to
// use. Each pair below is one frame written twice: once in the declared
// shape, once with a second choice whose delta is not a delta, which the
// declared parse refuses whole and the generic walk never reads past the
// first choice. Feeding the pair must leave the same result, call for call
// and token for token, and neither may count as unparsable. A change to one
// form that the other does not share fails here instead of in a run whose
// provider spoke the other spelling.
test "the declared and generic parses fold one frame the same way" {
    const gpa = std.testing.allocator;
    // A shape the declared frame cannot hold, past a first choice both read.
    const refuse = ",{\"delta\":{\"content\":5}}";
    const Case = struct { declared: []const u8, generic: []const u8 };
    const cases = [_]Case{
        .{ .declared = "{\"model\":\"m1\",\"system_fingerprint\":\"fp1\",\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":22,\"total_tokens\":33,\"completion_tokens_details\":{\"reasoning_tokens\":44},\"prompt_tokens_details\":{\"cached_tokens\":55}},\"choices\":[{\"finish_reason\":\"stop\",\"delta\":{\"reasoning_content\":\"why\",\"content\":\"hello\"}}]}", .generic = "{\"model\":\"m1\",\"system_fingerprint\":\"fp1\",\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":22,\"total_tokens\":33,\"completion_tokens_details\":{\"reasoning_tokens\":44},\"prompt_tokens_details\":{\"cached_tokens\":55}},\"choices\":[{\"finish_reason\":\"stop\",\"delta\":{\"reasoning_content\":\"why\",\"content\":\"hello\"}}" ++ refuse ++ "]}" },
        .{ .declared = "{\"usage\":{\"prompt_tokens\":900,\"cache_read_input_tokens\":768},\"choices\":[{\"delta\":{}}]}", .generic = "{\"usage\":{\"prompt_tokens\":900,\"cache_read_input_tokens\":768},\"choices\":[{\"delta\":{}}" ++ refuse ++ "]}" },
        .{ .declared = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"b\",\"function\":{\"name\":\"write\",\"arguments\":\"{}\"}},{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"p\\\":1}\"}},{\"id\":\"c\",\"function\":{\"name\":\"bash\",\"arguments\":\"x\"}},{\"index\":\"2\",\"id\":\"d\",\"function\":{\"name\":\"git\",\"arguments\":\"y\"}}]}}]}", .generic = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"b\",\"function\":{\"name\":\"write\",\"arguments\":\"{}\"}},{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"p\\\":1}\"}},{\"id\":\"c\",\"function\":{\"name\":\"bash\",\"arguments\":\"x\"}},{\"index\":\"2\",\"id\":\"d\",\"function\":{\"name\":\"git\",\"arguments\":\"y\"}}]}}" ++ refuse ++ "]}" },
        .{ .declared = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":true,\"id\":\"t\",\"function\":{\"arguments\":\"aa\"}},{\"index\":1.9,\"id\":\"f\",\"function\":{\"arguments\":\"bb\"}},{\"index\":-1,\"id\":\"n\",\"function\":{\"arguments\":\"cc\"}},{\"index\":1e30,\"id\":\"h\",\"function\":{\"arguments\":\"dd\"}}]}}]}", .generic = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":true,\"id\":\"t\",\"function\":{\"arguments\":\"aa\"}},{\"index\":1.9,\"id\":\"f\",\"function\":{\"arguments\":\"bb\"}},{\"index\":-1,\"id\":\"n\",\"function\":{\"arguments\":\"cc\"}},{\"index\":1e30,\"id\":\"h\",\"function\":{\"arguments\":\"dd\"}}]}}" ++ refuse ++ "]}" },
        .{ .declared = "{\"error\":{\"code\":\"E1\",\"message\":\"boom\"},\"choices\":[{\"delta\":{\"content\":\"x\"}}]}", .generic = "{\"error\":{\"code\":\"E1\",\"message\":\"boom\"},\"choices\":[{\"delta\":{\"content\":\"x\"}}" ++ refuse ++ "]}" },
        .{ .declared = "{\"error\":\"plain failure\",\"choices\":[{\"delta\":{\"content\":\"x\"}}]}", .generic = "{\"error\":\"plain failure\",\"choices\":[{\"delta\":{\"content\":\"x\"}}" ++ refuse ++ "]}" },
        .{ .declared = "{\"error\":5,\"choices\":[{\"delta\":{\"content\":\"x\"}}]}", .generic = "{\"error\":5,\"choices\":[{\"delta\":{\"content\":\"x\"}}" ++ refuse ++ "]}" },
        .{ .declared = "{\"error\":{\"code\":\"onlycode\"},\"choices\":[{\"delta\":{\"content\":\"x\"}}]}", .generic = "{\"error\":{\"code\":\"onlycode\"},\"choices\":[{\"delta\":{\"content\":\"x\"}}" ++ refuse ++ "]}" },
        .{ .declared = "{\"choices\":[{\"finish_reason\":7,\"delta\":{\"content\":\"x\"}}]}", .generic = "{\"choices\":[{\"finish_reason\":7,\"delta\":{\"content\":\"x\"}}" ++ refuse ++ "]}" },
        .{ .declared = "{\"choices\":[{\"finish_reason\":\"length\"}]}", .generic = "{\"choices\":[{\"finish_reason\":\"length\"}" ++ refuse ++ "]}" },
        .{ .declared = "{\"choices\":[{\"delta\":null,\"finish_reason\":\"stop\"}]}", .generic = "{\"choices\":[{\"delta\":null,\"finish_reason\":\"stop\"}" ++ refuse ++ "]}" },
        .{ .declared = "{\"choices\":[{\"delta\":{\"content\":\"\",\"reasoning_content\":null,\"tool_calls\":[{\"index\":0,\"id\":\"\",\"function\":{\"name\":\"\",\"arguments\":\"\"}}]}}]}", .generic = "{\"choices\":[{\"delta\":{\"content\":\"\",\"reasoning_content\":null,\"tool_calls\":[{\"index\":0,\"id\":\"\",\"function\":{\"name\":\"\",\"arguments\":\"\"}}]}}" ++ refuse ++ "]}" },
        .{ .declared = "{\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0,\"total_tokens\":0,\"prompt_cache_hit_tokens\":0},\"choices\":[{\"delta\":{\"content\":\"caf\\u00e9 \\ud83d\\ude80\"}}]}", .generic = "{\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0,\"total_tokens\":0,\"prompt_cache_hit_tokens\":0},\"choices\":[{\"delta\":{\"content\":\"caf\\u00e9 \\ud83d\\ude80\"}}" ++ refuse ++ "]}" },
        .{ .declared = "{\"choices\":[{\"delta\":{\"tool_calls\":[]}}]}", .generic = "{\"choices\":[{\"delta\":{\"tool_calls\":[]}}" ++ refuse ++ "]}" },
    };
    for (cases) |case| {
        var a = FrameSink.init(gpa);
        defer a.deinit();
        try a.feed(case.declared);
        var b = FrameSink.init(gpa);
        defer b.deinit();
        try b.feed(case.generic);
        try std.testing.expectEqual(@as(usize, 0), a.unparsable);
        try std.testing.expectEqual(@as(usize, 0), b.unparsable);
        try std.testing.expectEqualStrings(a.result.content.items, b.result.content.items);
        try std.testing.expectEqualStrings(a.result.reasoning_content.items, b.result.reasoning_content.items);
        try std.testing.expectEqualStrings(a.result.served_model, b.result.served_model);
        try std.testing.expectEqualStrings(a.result.fingerprint, b.result.fingerprint);
        try std.testing.expectEqualStrings(a.result.finish_reason, b.result.finish_reason);
        try std.testing.expectEqualStrings(a.result.stream_error, b.result.stream_error);
        try std.testing.expectEqual(a.result.prompt_tokens, b.result.prompt_tokens);
        try std.testing.expectEqual(a.result.completion_tokens, b.result.completion_tokens);
        try std.testing.expectEqual(a.result.total_tokens, b.result.total_tokens);
        try std.testing.expectEqual(a.result.total_from_provider, b.result.total_from_provider);
        try std.testing.expectEqual(a.result.reasoning_tokens, b.result.reasoning_tokens);
        try std.testing.expectEqual(a.result.cached_tokens, b.result.cached_tokens);
        try std.testing.expectEqual(a.result.streamed, b.result.streamed);
        try std.testing.expectEqual(a.result.dropped, b.result.dropped);
        try std.testing.expectEqual(a.calls.items.len, b.calls.items.len);
        for (a.calls.items, b.calls.items) |ca, cb| {
            try std.testing.expectEqualStrings(ca.id, cb.id);
            try std.testing.expectEqualStrings(ca.name, cb.name);
            try std.testing.expectEqualStrings(ca.args.items, cb.args.items);
            try std.testing.expectEqual(ca.received, cb.received);
        }
    }
}

// The seam cases above move fields by spelling a second choice the
// declared shapes refuse whole and the generic walk never reads past the
// first choice, so the guards inside the generic walk itself -- a
// non-object choice, a non-object delta, a non-object tool call, a
// non-object `function`, non-object usage detail blocks -- are reached in
// neither form there, and deleting one of them (a `choices` walk that
// indexes a number, say) passed every pair case while taking the shapes
// that send a frame down the long way. These frames refuse the declared
// shapes at the seam itself and are read by the generic walk alone, each
// pinned to the fields it does and does not move, so a dropped guard
// fails here instead of in a run whose provider spoke the other spelling.
test "the generic parse keeps its type guards on frames the declared shapes refuse" {
    const gpa = std.testing.allocator;
    const Case = struct {
        payload: []const u8,
        content: []const u8 = "",
        prompt: u64 = 0,
        completion: u64 = 0,
        reasoning: u64 = 0,
        cached: u64 = 0,
        total: u64 = 0,
        calls: usize = 0,
        unparsable: usize = 0,
    };
    const cases = [_]Case{
        // `choices` itself, and entries in it, of the wrong type: nothing
        // moves, and nothing counts as unparsable -- the frame parsed.
        .{ .payload = "{\"choices\":\"none\"}" },
        .{ .payload = "{\"choices\":[5]}" },
        .{ .payload = "{\"choices\":[null]}" },
        .{ .payload = "{\"choices\":[{\"delta\":5}]}" },
        .{ .payload = "{\"choices\":[{\"delta\":null}]}" },
        .{ .payload = "{\"choices\":[{\"delta\":\"x\",\"finish_reason\":\"stop\"}]}" },
        // A finish reason beside a refused delta still lands: the
        // generic walk records it before it looks at the delta.
        .{ .payload = "{\"choices\":[{\"delta\":5,\"finish_reason\":\"length\"}]}" },
        // Wrong-typed tool calls and functions are skipped, not fatal:
        // the valid call beside them still lands whole.
        .{ .payload = "{\"choices\":[{\"delta\":{\"content\":\"hi\",\"tool_calls\":[5,null,{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}", .content = "hi", .calls = 1 },
        .{ .payload = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":5}]}}]}", .calls = 1 },
        .{ .payload = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":null}]}}]}", .calls = 1 },
        .{ .payload = "{\"choices\":[{\"delta\":{\"tool_calls\":5}}]}" },
        // Non-object usage detail blocks carry no counter, while the
        // counters beside them still fold as if the block were absent.
        .{ .payload = "{\"usage\":{\"prompt_tokens\":11,\"completion_tokens\":22,\"completion_tokens_details\":5,\"prompt_tokens_details\":null},\"choices\":\"none\"}", .prompt = 11, .completion = 22, .total = 33 },
        .{ .payload = "{\"usage\":{\"prompt_tokens\":11,\"completion_tokens_details\":{\"reasoning_tokens\":7},\"prompt_tokens_details\":5},\"choices\":\"none\"}", .prompt = 11, .reasoning = 7, .total = 11 },
        // A usage block that is not an object folds nothing, beside
        // content the same frame still lands.
        .{ .payload = "{\"usage\":5,\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}", .content = "hi" },
    };
    for (cases) |case| {
        var sink = FrameSink.init(gpa);
        defer sink.deinit();
        try sink.feed(case.payload);
        try std.testing.expectEqualStrings(case.content, sink.result.content.items);
        try std.testing.expectEqual(case.prompt, sink.result.prompt_tokens);
        try std.testing.expectEqual(case.completion, sink.result.completion_tokens);
        try std.testing.expectEqual(case.reasoning, sink.result.reasoning_tokens);
        try std.testing.expectEqual(case.cached, sink.result.cached_tokens);
        try std.testing.expectEqual(case.total, sink.result.total_tokens);
        try std.testing.expectEqual(case.calls, sink.calls.items.len);
        try std.testing.expectEqual(case.unparsable, sink.unparsable);
    }

    // The two kept calls above, named: a skipped wrong-typed entry must
    // not have eaten the id slot or the name beside it, and a
    // non-object `function` leaves the call carrying only its id.
    var mixed = FrameSink.init(gpa);
    defer mixed.deinit();
    try mixed.feed("{\"choices\":[{\"delta\":{\"tool_calls\":[5,{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}");
    try std.testing.expectEqual(@as(usize, 1), mixed.calls.items.len);
    try std.testing.expectEqualStrings("c1", mixed.calls.items[0].id);
    try std.testing.expectEqualStrings("read", mixed.calls.items[0].name);
    try std.testing.expectEqualStrings("{}", mixed.calls.items[0].args.items);

    var bare = FrameSink.init(gpa);
    defer bare.deinit();
    try bare.feed("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":5}]}}]}");
    try std.testing.expectEqual(@as(usize, 1), bare.calls.items.len);
    try std.testing.expectEqualStrings("c1", bare.calls.items[0].id);
    try std.testing.expectEqualStrings("", bare.calls.items[0].name);
    try std.testing.expectEqual(@as(usize, 0), bare.calls.items[0].args.items.len);
}

// The pair test above compares the fields its cases happen to move. Two
// fields it never moves are left standing at their defaults on both sinks,
// so a divergence there — `has_reasoning_content` set only when reasoning
// text is non-empty, say, or `over_cap_fragments` counted only on the
// declared parse — passes it while the same frame folds differently by
// spelling. This feeds each form one frame that moves both, plus an
// unreceived slot from a sparse index, and compares the whole state.
test "the declared and generic parses agree on every field one frame moves" {
    const gpa = std.testing.allocator;
    // A second choice the declared shapes refuse whole and the generic
    // walk never reads past the first choice: same trick as the pair
    // test above, so one payload takes each form.
    const refuse = ",{\"delta\":{\"content\":5}}";
    const at_cap = "{\"index\":64,\"id\":\"over\",\"function\":{\"name\":\"bash\",\"arguments\":\"aa\"}}";
    const sparse = "{\"index\":2,\"id\":\"c\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}";
    const declared = "{\"choices\":[{\"delta\":{\"reasoning_content\":\"why\",\"content\":\"hi\",\"tool_calls\":[" ++ at_cap ++ "," ++ sparse ++ "]}}]}";
    const generic = "{\"choices\":[{\"delta\":{\"reasoning_content\":\"why\",\"content\":\"hi\",\"tool_calls\":[" ++ at_cap ++ "," ++ sparse ++ "]}}" ++ refuse ++ "]}";
    var a = FrameSink.init(gpa);
    defer a.deinit();
    try a.feed(declared);
    var b = FrameSink.init(gpa);
    defer b.deinit();
    try b.feed(generic);
    // Each field is pinned, not only compared: two sinks that both left a
    // field at its default agree with each other and prove nothing.
    for ([_]*const FrameSink{ &a, &b }) |sink| {
        try std.testing.expectEqual(@as(usize, 0), sink.unparsable);
        try std.testing.expect(sink.result.has_reasoning_content);
        try std.testing.expectEqual(@as(usize, 1), sink.result.over_cap_fragments);
        try std.testing.expectEqualStrings("why", sink.result.reasoning_content.items);
        try std.testing.expectEqualStrings("hi", sink.result.content.items);
        // Reasoning, content and both calls' arguments are all charged:
        // 3 + 2 + 2 + 2, the dropped over-cap call's arguments included.
        try std.testing.expectEqual(@as(usize, 9), sink.result.streamed);
        try std.testing.expectEqual(@as(usize, 3), sink.calls.items.len);
        try std.testing.expect(!sink.calls.items[0].received);
        try std.testing.expect(!sink.calls.items[1].received);
        try std.testing.expectEqualStrings("", sink.calls.items[0].id);
        try std.testing.expectEqualStrings("", sink.calls.items[1].name);
        try std.testing.expectEqual(@as(usize, 0), sink.calls.items[0].args.items.len);
        try std.testing.expect(sink.calls.items[2].received);
        try std.testing.expectEqualStrings("c", sink.calls.items[2].id);
    }
    try std.testing.expectEqual(a.result.has_reasoning_content, b.result.has_reasoning_content);
    try std.testing.expectEqual(a.result.over_cap_fragments, b.result.over_cap_fragments);
    try std.testing.expectEqual(a.result.streamed, b.result.streamed);
    try std.testing.expectEqual(a.calls.items.len, b.calls.items.len);
    for (a.calls.items, b.calls.items) |ca, cb| {
        try std.testing.expectEqualStrings(ca.id, cb.id);
        try std.testing.expectEqualStrings(ca.name, cb.name);
        try std.testing.expectEqualStrings(ca.args.items, cb.args.items);
        try std.testing.expectEqual(ca.received, cb.received);
    }
}

test "a borrowed delta needs a complete frame and falls back without duplicating content" {
    var sink = FrameSink.init(std.testing.allocator);
    defer sink.deinit();
    try sink.feed(
        \\{"choices":[{"delta":{"content":"a"}}]}
    );
    try sink.feed(
        \\{"choices":[{"delta":{"content":"b\\c"}}]}
    );
    try sink.feed(
        \\{"choices":[{"delta":{"content":"d"}},{"delta":{"content":"ignored"}}]}
    );
    try sink.feed(
        \\{"choices":[{"delta":{"content":"e"}}],"model":"served","usage":{"total_tokens":8}}
    );
    try sink.feed(
        \\{"choices":[{"delta":{"content":"broken"}}]}{"choices":[{"delta":{"content":"trailing"}}]}
    );
    try std.testing.expectEqualStrings("ab\\cde", sink.result.content.items);
    try std.testing.expectEqualStrings("served", sink.result.served_model);
    try std.testing.expectEqual(8, sink.result.total_tokens);
    try std.testing.expectEqual(1, sink.unparsable);
}
