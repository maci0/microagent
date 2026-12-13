//! Lightweight, zero-libc opt-in LSP diagnostics client.
//!
//! Speaks JSON-RPC 2.0 over stdio `Content-Length` framing to a spawned
//! language server, opens one document via `textDocument/didOpen`, waits up to
//! `timeout_ms` for the matching `textDocument/publishDiagnostics` notification,
//! and formats diagnostics compactly for agent consumption.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const default_timeout_ms: u32 = 10_000;
pub const max_frame_bytes: usize = 1024 * 1024;
pub const max_diagnostics: usize = 64;

const max_header_bytes: usize = 8 * 1024;
const max_json_depth: usize = 256;

pub const FrameHeader = struct {
    body_start: usize,
    content_length: usize,
};

/// Single-pass parser for LSP stdio framing (`Content-Length: <N>\r\n...\r\n\r\n`).
/// Header names are matched case-insensitively and `content_length` is validated
/// against `max_frame_bytes`. Returns `null` if the header block is incomplete
/// or malformed.
pub fn parseFrameHeader(buf: []const u8) ?FrameHeader {
    const target = "content-length";
    var pos: usize = 0;
    var content_length: ?usize = null;

    while (pos < buf.len) {
        // Empty line "\r\n" terminates the header section.
        if (buf[pos] == '\r') {
            if (pos + 1 < buf.len and buf[pos + 1] == '\n') {
                const len = content_length orelse return null;
                return .{
                    .body_start = pos + 2,
                    .content_length = len,
                };
            }
            return null;
        }

        const line_end = blk: {
            var search = pos;
            while (std.mem.indexOfScalarPos(u8, buf, search, '\r')) |cr| {
                if (cr + 1 < buf.len and buf[cr + 1] == '\n') break :blk cr;
                search = cr + 1;
            }
            return null;
        };

        const line = buf[pos..line_end];
        pos = line_end + 2;

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return null;
        const name = trimAsciiSpace(line[0..colon]);
        if (name.len == target.len and std.ascii.eqlIgnoreCase(name, target)) {
            if (content_length != null) return null;
            const val = trimAsciiSpace(line[colon + 1 ..]);
            if (val.len == 0) return null;
            var n: usize = 0;
            for (val) |c| {
                if (c < '0' or c > '9') return null;
                n = std.math.mul(usize, n, 10) catch return null;
                n = std.math.add(usize, n, c - '0') catch return null;
                if (n > max_frame_bytes) return null;
            }
            content_length = n;
        }
    }

    return null;
}

/// Formats `val` as base-10 ASCII digits into the tail of `buf` and returns
/// the formatted slice.
inline fn formatUintDec(buf: *[24]u8, val: u64) []const u8 {
    var n = val;
    var i: usize = buf.len;
    while (true) {
        i -= 1;
        buf[i] = @intCast('0' + (n % 10));
        n /= 10;
        if (n == 0) break;
    }
    return buf[i..];
}

/// Appends an LSP-framed message (`Content-Length: <body.len>\r\n\r\n<body>`)
/// to `out`.
pub fn writeFrame(allocator: std.mem.Allocator, out: *std.ArrayList(u8), body: []const u8) !void {
    var len_buf: [24]u8 = undefined;
    const len_str = formatUintDec(&len_buf, body.len);
    const prefix = "Content-Length: ";
    const sep = "\r\n\r\n";
    try out.ensureUnusedCapacity(allocator, prefix.len + len_str.len + sep.len + body.len);
    out.appendSliceAssumeCapacity(prefix);
    out.appendSliceAssumeCapacity(len_str);
    out.appendSliceAssumeCapacity(sep);
    out.appendSliceAssumeCapacity(body);
}

/// Fast, zero-DOM parser and formatter for LSP `textDocument/publishDiagnostics`
/// JSON notifications.
///
/// Formats up to `max_items` entries as:
/// `<path>:<line>:<col>: [<severity>] <message>\n`
/// where `path` has any leading `file://` stripped and `line`/`col` are 1-based.
/// Returns an empty slice if `json_payload` is not a `publishDiagnostics`
/// notification or contains no diagnostics.
pub fn formatPublishDiagnostics(
    allocator: std.mem.Allocator,
    json_payload: []const u8,
    max_items: usize,
) ![]u8 {
    const res = try parseAndFormatPublishDiagnostics(allocator, json_payload, null, max_items);
    return res.formatted;
}

/// Spawns `server_argv` with piped stdin/stdout (stderr ignored), performs a
/// minimal LSP handshake (`initialize` -> `initialized` -> `textDocument/didOpen`),
/// reads framed responses up to `timeout_ms` until a matching
/// `textDocument/publishDiagnostics` notification for `file_uri` arrives (or
/// EOF/timeout), sends best-effort `shutdown` + `exit`, and cleans up the child.
pub noinline fn queryDiagnostics(
    io: std.Io,
    allocator: std.mem.Allocator,
    server_argv: []const []const u8,
    root_uri: []const u8,
    file_uri: []const u8,
    language_id: []const u8,
    file_text: []const u8,
    timeout_ms: u32,
) ![]u8 {
    @branchHint(.cold);
    if (server_argv.len == 0) return error.EmptyServerArgv;

    var child = try std.process.spawn(io, .{
        .argv = server_argv,
        .pgid = 0,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });

    const pgid: ?std.posix.pid_t = if (builtin.os.tag != .windows and builtin.os.tag != .wasi)
        if (child.id) |pid| @intCast(pid) else null
    else
        null;

    defer {
        if (pgid) |p| std.posix.kill(-p, .KILL) catch {};
        child.kill(io);
    }

    // Build framed initialize + initialized + textDocument/didOpen payload.
    var send_buf: std.ArrayList(u8) = .empty;
    defer send_buf.deinit(allocator);
    var msg_buf: std.ArrayList(u8) = .empty;
    defer msg_buf.deinit(allocator);

    try buildInitializeMessage(allocator, &msg_buf, root_uri);
    try writeFrame(allocator, &send_buf, msg_buf.items);

    try writeFrame(
        allocator,
        &send_buf,
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}",
    );

    msg_buf.clearRetainingCapacity();
    try buildDidOpenMessage(allocator, &msg_buf, file_uri, language_id, file_text);
    try writeFrame(allocator, &send_buf, msg_buf.items);

    if (child.stdin) |stdin_file| {
        stdin_file.writeStreamingAll(io, send_buf.items) catch |err| {
            // Even if the server closed stdin early after emitting diagnostics,
            // fall through to drain stdout if possible; otherwise propagate.
            if (child.stdout == null) return err;
        };
    }

    const effective_timeout_ms: u64 = if (timeout_ms == 0) default_timeout_ms else timeout_ms;
    const timeout: Io.Timeout = .{
        .duration = .{
            .raw = .{ .nanoseconds = @as(i96, effective_timeout_ms) * std.time.ns_per_ms },
            .clock = .awake,
        },
    };
    const deadline = timeout.toDeadline(io);

    var result: []u8 = &.{};
    errdefer if (result.len > 0) allocator.free(result);

    if (child.stdout) |stdout_file| {
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(allocator);
        var pending_head: usize = 0;

        var read_buf: [8192]u8 = undefined;
        var vec: [1][]u8 = .{&read_buf};
        var storage: [1]Io.Operation.Storage = undefined;
        var batch: Io.Batch = .init(&storage);
        defer batch.cancel(io);

        batch.addAt(0, .{ .file_read_streaming = .{
            .file = stdout_file,
            .data = &vec,
        } });

        var done = false;
        while (!done) {
            batch.awaitConcurrent(io, deadline) catch |err| {
                if (err == error.Timeout) break;
                break;
            };
            while (batch.next()) |completion| {
                const n = completion.result.file_read_streaming catch {
                    done = true;
                    break;
                };
                if (n == 0) {
                    done = true;
                    break;
                }

                // Cap buffered bytes to prevent unbounded growth from a broken server.
                if (pending.items.len - pending_head + n > max_frame_bytes + max_header_bytes) {
                    done = true;
                    break;
                }
                try pending.appendSlice(allocator, read_buf[0..n]);

                while (pending_head < pending.items.len) {
                    const slice = pending.items[pending_head..];
                    const hdr = parseFrameHeader(slice) orelse {
                        if (slice.len > max_header_bytes) done = true;
                        break;
                    };
                    const frame_end = hdr.body_start + hdr.content_length;
                    if (slice.len < frame_end) break;

                    const body = slice[hdr.body_start..frame_end];
                    pending_head += frame_end;

                    const parsed = try parseAndFormatPublishDiagnostics(
                        allocator,
                        body,
                        file_uri,
                        max_diagnostics,
                    );
                    if (parsed.matched) {
                        result = parsed.formatted;
                        done = true;
                        break;
                    }
                }

                if (pending_head == pending.items.len) {
                    pending.clearRetainingCapacity();
                    pending_head = 0;
                } else if (pending_head >= 4096) {
                    const remaining = pending.items.len - pending_head;
                    std.mem.copyForwards(u8, pending.items[0..remaining], pending.items[pending_head..]);
                    pending.items.len = remaining;
                    pending_head = 0;
                }

                if (!done) {
                    vec = .{&read_buf};
                    batch.addAt(0, .{ .file_read_streaming = .{
                        .file = stdout_file,
                        .data = &vec,
                    } });
                }
            }
        }
    }

    // Best-effort graceful LSP shutdown + exit before `defer` kills the child.
    if (child.stdin) |stdin_file| {
        send_buf.clearRetainingCapacity();
        writeFrame(
            allocator,
            &send_buf,
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"shutdown\",\"params\":null}",
        ) catch {};
        writeFrame(
            allocator,
            &send_buf,
            "{\"jsonrpc\":\"2.0\",\"method\":\"exit\",\"params\":null}",
        ) catch {};
        if (send_buf.items.len > 0) {
            stdin_file.writeStreamingAll(io, send_buf.items) catch {};
        }
    }

    return result;
}

const PublishResult = struct {
    matched: bool,
    formatted: []u8,
};

fn finishFormattedOut(allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !PublishResult {
    if (out.items.len == 0) {
        out.deinit(allocator);
        return .{ .matched = true, .formatted = &.{} };
    }
    return .{ .matched = true, .formatted = try out.toOwnedSlice(allocator) };
}

fn uriMatchesExpected(uri: []const u8, expected_uri: ?[]const u8) bool {
    const want = expected_uri orelse return true;
    return std.mem.eql(u8, uri, want) or
        std.mem.eql(u8, stripFileScheme(uri), stripFileScheme(want));
}

fn parseAndFormatPublishDiagnostics(
    allocator: std.mem.Allocator,
    json_payload: []const u8,
    expected_uri: ?[]const u8,
    max_items: usize,
) !PublishResult {
    var cursor = JsonCursor{ .src = json_payload };
    cursor.skipWs();
    if (!cursor.consume('{')) return .{ .matched = false, .formatted = &.{} };

    var saw_method = false;
    var saw_params = false;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    cursor.skipWs();
    if (!cursor.consume('}')) {
        while (true) {
            cursor.skipWs();
            const key = cursor.readRawString() orelse {
                out.deinit(allocator);
                return .{ .matched = false, .formatted = &.{} };
            };
            cursor.skipWs();
            if (!cursor.consume(':')) {
                out.deinit(allocator);
                return .{ .matched = false, .formatted = &.{} };
            }
            cursor.skipWs();

            if (key.len == 6 and std.mem.eql(u8, key, "method")) {
                const method_info = cursor.readRawStringInfo() orelse {
                    out.deinit(allocator);
                    return .{ .matched = false, .formatted = &.{} };
                };
                const method_ok = if (!method_info.has_escape)
                    std.mem.eql(u8, method_info.slice, "textDocument/publishDiagnostics")
                else
                    jsonStringEql(method_info.slice, "textDocument/publishDiagnostics");
                if (!method_ok) {
                    out.deinit(allocator);
                    return .{ .matched = false, .formatted = &.{} };
                }
                saw_method = true;
            } else if (key.len == 6 and std.mem.eql(u8, key, "params")) {
                out.clearRetainingCapacity();
                const params_status = try parseParamsSinglePass(
                    allocator,
                    &cursor,
                    expected_uri,
                    max_items,
                    saw_method,
                    json_payload.len,
                    &out,
                );
                switch (params_status) {
                    .early_done => return finishFormattedOut(allocator, &out),
                    .ok => saw_params = true,
                    .mismatch_or_invalid => {
                        out.deinit(allocator);
                        return .{ .matched = false, .formatted = &.{} };
                    },
                }
            } else {
                if (!cursor.skipValue(0)) {
                    out.deinit(allocator);
                    return .{ .matched = false, .formatted = &.{} };
                }
            }

            cursor.skipWs();
            if (cursor.consume(',')) continue;
            if (cursor.consume('}')) break;
            out.deinit(allocator);
            return .{ .matched = false, .formatted = &.{} };
        }
    }

    if (!saw_method or !saw_params) {
        out.deinit(allocator);
        return .{ .matched = false, .formatted = &.{} };
    }
    return finishFormattedOut(allocator, &out);
}

const ParamsStatus = enum {
    early_done,
    ok,
    mismatch_or_invalid,
};

fn parseParamsSinglePass(
    allocator: std.mem.Allocator,
    cursor: *JsonCursor,
    expected_uri: ?[]const u8,
    max_items: usize,
    saw_method: bool,
    payload_len: usize,
    out: *std.ArrayList(u8),
) !ParamsStatus {
    if (!cursor.consume('{')) return .mismatch_or_invalid;

    var uri_stack_buf: [512]u8 = undefined;
    var uri_heap: ?[]u8 = null;
    defer if (uri_heap) |h| allocator.free(h);

    var saw_uri = false;
    var display_path: []const u8 = "";
    var streamed_diags = false;
    var deferred_diags: ?[]const u8 = null;

    cursor.skipWs();
    if (!cursor.consume('}')) {
        while (true) {
            cursor.skipWs();
            const key = cursor.readRawString() orelse return .mismatch_or_invalid;
            cursor.skipWs();
            if (!cursor.consume(':')) return .mismatch_or_invalid;
            cursor.skipWs();

            if (key.len == 3 and std.mem.eql(u8, key, "uri")) {
                const uri_info = cursor.readRawStringInfo() orelse return .mismatch_or_invalid;
                if (uri_heap) |h| {
                    allocator.free(h);
                    uri_heap = null;
                }
                const uri: []const u8 = blk: {
                    if (!uri_info.has_escape) break :blk uri_info.slice;
                    if (uri_info.slice.len <= uri_stack_buf.len) {
                        break :blk unescapeJsonIntoBuf(uri_info.slice, &uri_stack_buf);
                    }
                    var tmp: std.ArrayList(u8) = .empty;
                    errdefer tmp.deinit(allocator);
                    try appendUnescapedJsonString(allocator, &tmp, uri_info.slice);
                    uri_heap = try tmp.toOwnedSlice(allocator);
                    break :blk uri_heap.?;
                };
                if (!uriMatchesExpected(uri, expected_uri)) {
                    return .mismatch_or_invalid;
                }
                display_path = stripFileScheme(uri);
                saw_uri = true;
            } else if (key.len == 11 and std.mem.eql(u8, key, "diagnostics")) {
                if (saw_uri) {
                    if (max_items == 0) {
                        if (saw_method) return .early_done;
                        if (cursor.captureContainer('[', ']') == null) return .mismatch_or_invalid;
                    } else {
                        const ok = try streamDiagnosticsArray(
                            allocator,
                            cursor,
                            display_path,
                            max_items,
                            payload_len,
                            !saw_method,
                            out,
                        );
                        if (!ok) return .mismatch_or_invalid;
                        if (saw_method) return .early_done;
                    }
                    streamed_diags = true;
                } else {
                    // Rare out-of-order case: `diagnostics` appeared before `uri`.
                    deferred_diags = cursor.captureContainer('[', ']') orelse return .mismatch_or_invalid;
                }
            } else {
                if (!cursor.skipValue(0)) return .mismatch_or_invalid;
            }

            cursor.skipWs();
            if (cursor.consume(',')) continue;
            if (cursor.consume('}')) break;
            return .mismatch_or_invalid;
        }
    }

    if (!saw_uri and !uriMatchesExpected("", expected_uri)) {
        return .mismatch_or_invalid;
    }

    if (!streamed_diags) {
        if (deferred_diags) |diags| {
            if (max_items > 0) {
                var dcur = JsonCursor{ .src = diags };
                const ok = try streamDiagnosticsArray(
                    allocator,
                    &dcur,
                    display_path,
                    max_items,
                    payload_len,
                    false,
                    out,
                );
                if (!ok) return .mismatch_or_invalid;
            }
        }
    }

    return .ok;
}

fn streamDiagnosticsArray(
    allocator: std.mem.Allocator,
    cursor: *JsonCursor,
    display_path: []const u8,
    max_items: usize,
    payload_len: usize,
    must_finish_array: bool,
    out: *std.ArrayList(u8),
) !bool {
    if (!cursor.consume('[')) return false;
    cursor.skipWs();
    if (cursor.consume(']')) return true;

    try out.ensureTotalCapacity(allocator, @min(payload_len, 4096));

    var count: usize = 0;
    while (count < max_items) {
        cursor.skipWs();
        if (!cursor.consume('{')) break;

        var line: u64 = 0;
        var character: u64 = 0;
        var severity: u8 = 1;
        var message_raw: []const u8 = "";
        var message_escaped = false;

        cursor.skipWs();
        if (!cursor.consume('}')) {
            while (true) {
                cursor.skipWs();
                const key = cursor.readRawString() orelse break;
                cursor.skipWs();
                if (!cursor.consume(':')) break;
                cursor.skipWs();

                switch (key.len) {
                    5 => if (std.mem.eql(u8, key, "range")) {
                        parseRangeStart(cursor, &line, &character);
                    } else if (!cursor.skipValue(0)) break,
                    7 => if (std.mem.eql(u8, key, "message")) {
                        if (cursor.readRawStringInfo()) |info| {
                            message_raw = info.slice;
                            message_escaped = info.has_escape;
                        } else {
                            message_raw = "";
                            message_escaped = false;
                        }
                    } else if (!cursor.skipValue(0)) break,
                    8 => if (std.mem.eql(u8, key, "severity")) {
                        if (cursor.readUint()) |sev| {
                            severity = if (sev <= 255) @intCast(sev) else 0;
                        } else {
                            _ = cursor.skipValue(0);
                        }
                    } else if (!cursor.skipValue(0)) break,
                    else => if (!cursor.skipValue(0)) break,
                }

                cursor.skipWs();
                if (cursor.consume(',')) continue;
                if (cursor.consume('}')) break;
                break;
            }
        }

        const sev_suffix: []const u8 = switch (severity) {
            1 => ": [error] ",
            2 => ": [warning] ",
            3 => ": [info] ",
            4 => ": [hint] ",
            else => ": [info] ",
        };

        var line_buf: [24]u8 = undefined;
        const line_str = formatUintDec(&line_buf, line +| 1);
        var col_buf: [24]u8 = undefined;
        const col_str = formatUintDec(&col_buf, character +| 1);

        try out.ensureUnusedCapacity(
            allocator,
            display_path.len + 1 + line_str.len + 1 + col_str.len + sev_suffix.len + message_raw.len + 1,
        );
        const base = out.items.ptr;
        var pos = out.items.len;
        @memcpy(base[pos .. pos + display_path.len], display_path);
        pos += display_path.len;
        base[pos] = ':';
        pos += 1;
        @memcpy(base[pos .. pos + line_str.len], line_str);
        pos += line_str.len;
        base[pos] = ':';
        pos += 1;
        @memcpy(base[pos .. pos + col_str.len], col_str);
        pos += col_str.len;
        @memcpy(base[pos .. pos + sev_suffix.len], sev_suffix);
        pos += sev_suffix.len;
        if (!message_escaped) {
            @memcpy(base[pos .. pos + message_raw.len], message_raw);
            pos += message_raw.len;
            base[pos] = '\n';
            pos += 1;
            out.items.len = pos;
        } else {
            out.items.len = pos;
            try appendUnescapedJsonString(allocator, out, message_raw);
            try out.append(allocator, '\n');
        }

        count += 1;

        cursor.skipWs();
        if (cursor.consume(',')) {
            if (count < max_items) continue;
            if (must_finish_array) {
                while (true) {
                    cursor.skipWs();
                    if (!cursor.skipValue(0)) return false;
                    cursor.skipWs();
                    if (cursor.consume(',')) continue;
                    if (cursor.consume(']')) break;
                    return false;
                }
            }
            break;
        }
        _ = cursor.consume(']');
        break;
    }

    return true;
}

inline fn parseRangeStart(cursor: *JsonCursor, line: *u64, character: *u64) void {
    if (!cursor.consume('{')) {
        _ = cursor.skipValue(0);
        return;
    }
    cursor.skipWs();
    if (cursor.consume('}')) return;

    while (true) {
        cursor.skipWs();
        const key = cursor.readRawString() orelse return;
        cursor.skipWs();
        if (!cursor.consume(':')) return;
        cursor.skipWs();

        if (key.len == 5 and std.mem.eql(u8, key, "start")) {
            parsePosition(cursor, line, character);
        } else {
            if (!cursor.skipValue(0)) return;
        }

        cursor.skipWs();
        if (cursor.consume(',')) continue;
        _ = cursor.consume('}');
        return;
    }
}

inline fn parsePosition(cursor: *JsonCursor, line: *u64, character: *u64) void {
    if (!cursor.consume('{')) {
        _ = cursor.skipValue(0);
        return;
    }
    cursor.skipWs();
    if (cursor.consume('}')) return;

    while (true) {
        cursor.skipWs();
        const key = cursor.readRawString() orelse return;
        cursor.skipWs();
        if (!cursor.consume(':')) return;
        cursor.skipWs();

        if (key.len == 4 and std.mem.eql(u8, key, "line")) {
            if (cursor.readUint()) |v| {
                line.* = v;
            } else {
                _ = cursor.skipValue(0);
            }
        } else if (key.len == 9 and std.mem.eql(u8, key, "character")) {
            if (cursor.readUint()) |v| {
                character.* = v;
            } else {
                _ = cursor.skipValue(0);
            }
        } else {
            if (!cursor.skipValue(0)) return;
        }

        cursor.skipWs();
        if (cursor.consume(',')) continue;
        _ = cursor.consume('}');
        return;
    }
}

const JsonCursor = struct {
    src: []const u8,
    pos: usize = 0,

    const RawString = struct {
        slice: []const u8,
        has_escape: bool,
    };

    inline fn skipWs(self: *JsonCursor) void {
        while (self.pos < self.src.len and self.src[self.pos] <= ' ') {
            switch (self.src[self.pos]) {
                ' ', '\t', '\r', '\n' => self.pos += 1,
                else => return,
            }
        }
    }

    inline fn consume(self: *JsonCursor, ch: u8) bool {
        if (self.pos < self.src.len and self.src[self.pos] == ch) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    inline fn readRawStringInfo(self: *JsonCursor) ?RawString {
        const src = self.src;
        if (self.pos >= src.len or src[self.pos] != '"') return null;
        const start = self.pos + 1;
        var i = start;
        var has_escape = false;

        const Vec = @Vector(16, u8);
        const quote_vec: Vec = @splat('"');
        const bs_vec: Vec = @splat('\\');

        while (i + 16 <= src.len) {
            const chunk: Vec = src[i..][0..16].*;
            const mask: u16 = @bitCast((chunk == quote_vec) | (chunk == bs_vec));
            if (mask != 0) {
                const found = i + @ctz(mask);
                if (src[found] == '"') {
                    self.pos = found + 1;
                    return .{ .slice = src[start..found], .has_escape = has_escape };
                }
                has_escape = true;
                i = found + 2;
                if (i > src.len) return null;
                continue;
            }
            i += 16;
        }

        while (std.mem.indexOfAnyPos(u8, src, i, "\"\\")) |found| {
            if (src[found] == '"') {
                self.pos = found + 1;
                return .{ .slice = src[start..found], .has_escape = has_escape };
            }
            has_escape = true;
            i = found + 2;
            if (i > src.len) return null;
        }
        return null;
    }

    inline fn readRawString(self: *JsonCursor) ?[]const u8 {
        const info = self.readRawStringInfo() orelse return null;
        return info.slice;
    }

    inline fn readUint(self: *JsonCursor) ?u64 {
        if (self.pos >= self.src.len) return null;
        const first = self.src[self.pos];
        if (first < '0' or first > '9') return null;
        var val: u64 = first - '0';
        var i = self.pos + 1;
        while (i < self.src.len) : (i += 1) {
            const c = self.src[i];
            if (c < '0' or c > '9') break;
            val = val *| 10 +| (c - '0');
        }
        // Skip any fractional/exponent tail if a server sent a float.
        if (i < self.src.len and (self.src[i] == '.' or self.src[i] == 'e' or self.src[i] == 'E')) {
            i += 1;
            while (i < self.src.len) : (i += 1) {
                switch (self.src[i]) {
                    '0'...'9', '.', 'e', 'E', '+', '-' => {},
                    else => break,
                }
            }
        }
        self.pos = i;
        return val;
    }

    fn captureContainer(self: *JsonCursor, comptime open_ch: u8, comptime close_ch: u8) ?[]const u8 {
        const src = self.src;
        if (self.pos >= src.len or src[self.pos] != open_ch) return null;
        const start = self.pos;
        var depth: usize = 1;
        var i = start + 1;

        const Vec = @Vector(16, u8);
        const quote_vec: Vec = @splat('"');
        const bs_vec: Vec = @splat('\\');
        const open_vec: Vec = @splat(open_ch);
        const close_vec: Vec = @splat(close_ch);

        while (i < src.len) {
            var found: usize = undefined;
            scan: {
                while (i + 16 <= src.len) {
                    const chunk: Vec = src[i..][0..16].*;
                    const mask: u16 = @bitCast((chunk == quote_vec) | (chunk == open_vec) | (chunk == close_vec));
                    if (mask != 0) {
                        found = i + @ctz(mask);
                        break :scan;
                    }
                    i += 16;
                }
                const needles = [_]u8{ '"', open_ch, close_ch };
                found = std.mem.indexOfAnyPos(u8, src, i, &needles) orelse return null;
            }

            const c = src[found];
            if (c == '"') {
                i = found + 1;
                while (i + 16 <= src.len) {
                    const chunk: Vec = src[i..][0..16].*;
                    const mask: u16 = @bitCast((chunk == quote_vec) | (chunk == bs_vec));
                    if (mask != 0) {
                        const sf = i + @ctz(mask);
                        if (src[sf] == '"') {
                            i = sf + 1;
                            break;
                        }
                        i = sf + 2;
                        if (i > src.len) return null;
                        continue;
                    }
                    i += 16;
                } else {
                    while (std.mem.indexOfAnyPos(u8, src, i, "\"\\")) |sf| {
                        if (src[sf] == '"') {
                            i = sf + 1;
                            break;
                        }
                        i = sf + 2;
                        if (i > src.len) return null;
                    } else return null;
                }
                continue;
            }
            if (c == open_ch) {
                depth += 1;
                if (depth > max_json_depth) return null;
            } else {
                depth -= 1;
                if (depth == 0) {
                    self.pos = found + 1;
                    return src[start .. found + 1];
                }
            }
            i = found + 1;
        }
        return null;
    }

    fn skipValue(self: *JsonCursor, depth: usize) bool {
        if (depth > max_json_depth) return false;
        self.skipWs();
        if (self.pos >= self.src.len) return false;
        switch (self.src[self.pos]) {
            '"' => return self.readRawString() != null,
            '{' => return self.captureContainer('{', '}') != null,
            '[' => return self.captureContainer('[', ']') != null,
            't' => {
                if (self.pos + 4 <= self.src.len and std.mem.eql(u8, self.src[self.pos .. self.pos + 4], "true")) {
                    self.pos += 4;
                    return true;
                }
                return false;
            },
            'f' => {
                if (self.pos + 5 <= self.src.len and std.mem.eql(u8, self.src[self.pos .. self.pos + 5], "false")) {
                    self.pos += 5;
                    return true;
                }
                return false;
            },
            'n' => {
                if (self.pos + 4 <= self.src.len and std.mem.eql(u8, self.src[self.pos .. self.pos + 4], "null")) {
                    self.pos += 4;
                    return true;
                }
                return false;
            },
            '-', '0'...'9' => {
                self.pos += 1;
                while (self.pos < self.src.len) {
                    switch (self.src[self.pos]) {
                        '0'...'9', '.', 'e', 'E', '+', '-' => self.pos += 1,
                        else => break,
                    }
                }
                return true;
            },
            else => return false,
        }
    }
};

fn trimAsciiSpace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t");
}

fn stripFileScheme(uri: []const u8) []const u8 {
    const prefix = "file://";
    if (std.mem.startsWith(u8, uri, prefix)) return uri[prefix.len..];
    return uri;
}

fn jsonStringEql(raw: []const u8, expected: []const u8) bool {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) {
        return std.mem.eql(u8, raw, expected);
    }
    var buf: [128]u8 = undefined;
    if (raw.len > buf.len) return false;
    return std.mem.eql(u8, unescapeJsonIntoBuf(raw, &buf), expected);
}

fn unescapeJsonIntoBuf(raw: []const u8, buf: []u8) []const u8 {
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < raw.len and out_len < buf.len) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            const esc = raw[i];
            i += 1;
            switch (esc) {
                '"', '\\', '/' => {
                    buf[out_len] = esc;
                    out_len += 1;
                },
                'b' => {
                    buf[out_len] = 0x08;
                    out_len += 1;
                },
                'f' => {
                    buf[out_len] = 0x0c;
                    out_len += 1;
                },
                'n' => {
                    buf[out_len] = '\n';
                    out_len += 1;
                },
                'r' => {
                    buf[out_len] = '\r';
                    out_len += 1;
                },
                't' => {
                    buf[out_len] = '\t';
                    out_len += 1;
                },
                'u' => {
                    if (i + 4 <= raw.len) {
                        if (parseHex4(raw[i .. i + 4])) |cp| {
                            i += 4;
                            var utf8_tmp: [4]u8 = undefined;
                            if (std.unicode.utf8Encode(cp, &utf8_tmp)) |n| {
                                if (out_len + n <= buf.len) {
                                    @memcpy(buf[out_len .. out_len + n], utf8_tmp[0..n]);
                                    out_len += n;
                                }
                            } else |_| {}
                        }
                    }
                },
                else => {
                    buf[out_len] = esc;
                    out_len += 1;
                },
            }
        } else {
            buf[out_len] = raw[i];
            out_len += 1;
            i += 1;
        }
    }
    return buf[0..out_len];
}

fn appendUnescapedJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) {
        try out.appendSlice(allocator, raw);
        return;
    }
    var i: usize = 0;
    while (i < raw.len) {
        const next_bs = std.mem.indexOfScalarPos(u8, raw, i, '\\') orelse {
            try out.appendSlice(allocator, raw[i..]);
            return;
        };
        if (next_bs > i) {
            try out.appendSlice(allocator, raw[i..next_bs]);
        }
        i = next_bs + 1;
        if (i >= raw.len) break;
        const esc = raw[i];
        i += 1;
        switch (esc) {
            '"', '\\', '/' => try out.append(allocator, esc),
            'b' => try out.append(allocator, 0x08),
            'f' => try out.append(allocator, 0x0c),
            'n' => try out.append(allocator, '\n'),
            'r' => try out.append(allocator, '\r'),
            't' => try out.append(allocator, '\t'),
            'u' => {
                if (i + 4 <= raw.len) {
                    if (parseHex4(raw[i .. i + 4])) |first| {
                        i += 4;
                        var codepoint: u21 = first;
                        if (first >= 0xD800 and first <= 0xDBFF and i + 6 <= raw.len and
                            raw[i] == '\\' and raw[i + 1] == 'u')
                        {
                            if (parseHex4(raw[i + 2 .. i + 6])) |second| {
                                if (second >= 0xDC00 and second <= 0xDFFF) {
                                    i += 6;
                                    codepoint = 0x10000 +
                                        ((@as(u21, first - 0xD800) << 10) | @as(u21, second - 0xDC00));
                                }
                            }
                        }
                        var utf8_buf: [4]u8 = undefined;
                        if (std.unicode.utf8Encode(codepoint, &utf8_buf)) |n| {
                            try out.appendSlice(allocator, utf8_buf[0..n]);
                        } else |_| {}
                    }
                }
            },
            else => try out.append(allocator, esc),
        }
    }
}

fn parseHex4(s: []const u8) ?u16 {
    if (s.len != 4) return null;
    var v: u16 = 0;
    for (s) |c| {
        const d: u16 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        v = (v << 4) | d;
    }
    return v;
}

fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const esc: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\x08' => "\\b",
            '\x0c' => "\\f",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => if (c < 0x20) "" else null,
        };
        if (esc) |seq| {
            if (i > start) try out.appendSlice(allocator, s[start..i]);
            if (seq.len > 0) {
                try out.appendSlice(allocator, seq);
            } else {
                const hex = "0123456789abcdef";
                const u_esc = [6]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0x0f] };
                try out.appendSlice(allocator, &u_esc);
            }
            start = i + 1;
        }
    }
    if (start < s.len) try out.appendSlice(allocator, s[start..]);
    try out.append(allocator, '"');
}

fn buildInitializeMessage(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    root_uri: []const u8,
) !void {
    try out.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"processId\":null,\"rootUri\":");
    try appendJsonString(allocator, out, root_uri);
    try out.appendSlice(allocator, ",\"capabilities\":{\"textDocument\":{\"publishDiagnostics\":{}}}}}");
}

fn buildDidOpenMessage(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    file_uri: []const u8,
    language_id: []const u8,
    file_text: []const u8,
) !void {
    try out.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{\"textDocument\":{\"uri\":");
    try appendJsonString(allocator, out, file_uri);
    try out.appendSlice(allocator, ",\"languageId\":");
    try appendJsonString(allocator, out, language_id);
    try out.appendSlice(allocator, ",\"version\":1,\"text\":");
    try appendJsonString(allocator, out, file_text);
    try out.appendSlice(allocator, "}}}");
}

test "parseFrameHeader valid, multi-header, and case-insensitive" {
    const basic = "Content-Length: 42\r\n\r\n{\"jsonrpc\":\"2.0\"}";
    const h1 = parseFrameHeader(basic) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 22), h1.body_start);
    try std.testing.expectEqual(@as(usize, 42), h1.content_length);

    const mixed = "Content-Type: application/vscode-jsonrpc; charset=utf-8\r\ncOnTeNt-LeNgTh:   128 \r\n\r\nbody";
    const h2 = parseFrameHeader(mixed) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, mixed.len - 4), h2.body_start);
    try std.testing.expectEqual(@as(usize, 128), h2.content_length);

    const at_cap = "content-length: 1048576\r\n\r\n";
    const h3 = parseFrameHeader(at_cap) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(max_frame_bytes, h3.content_length);
}

test "parseFrameHeader rejects incomplete, missing, malformed, and oversized headers" {
    try std.testing.expect(parseFrameHeader("") == null);
    try std.testing.expect(parseFrameHeader("Content-Length: 10\r\n") == null);
    try std.testing.expect(parseFrameHeader("Content-Length: 10\r\n\r") == null);
    try std.testing.expect(parseFrameHeader("Content-Type: application/json\r\n\r\n") == null);
    try std.testing.expect(parseFrameHeader("Content-Length: abc\r\n\r\n") == null);
    try std.testing.expect(parseFrameHeader("Content-Length: -5\r\n\r\n") == null);
    try std.testing.expect(parseFrameHeader("Content-Length: \r\n\r\n") == null);
    try std.testing.expect(parseFrameHeader("Content-Length: 1048577\r\n\r\n") == null);
    try std.testing.expect(parseFrameHeader("Content-Length: 999999999999999999999999\r\n\r\n") == null);
    try std.testing.expect(parseFrameHeader("Content-Length: 10\r\nContent-Length: 10\r\n\r\n") == null);
}

test "writeFrame encodes Content-Length framing" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    try writeFrame(gpa, &buf, "{\"ok\":true}");
    try std.testing.expectEqualStrings("Content-Length: 11\r\n\r\n{\"ok\":true}", buf.items);

    const hdr = parseFrameHeader(buf.items) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 11), hdr.content_length);
    try std.testing.expectEqualStrings("{\"ok\":true}", buf.items[hdr.body_start .. hdr.body_start + hdr.content_length]);
}

test "formatPublishDiagnostics formats severities, escapes, cap, and ignores other methods" {
    const gpa = std.testing.allocator;

    const payload =
        \\{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///workspace/src/main.zig","diagnostics":[
        \\{"range":{"start":{"line":9,"character":4},"end":{"line":9,"character":10}},"severity":1,"message":"expected ';' after \"return\""},
        \\{"range":{"start":{"line":19,"character":0},"end":{"line":19,"character":3}},"severity":2,"message":"unused variable"},
        \\{"range":{"start":{"line":0,"character":2},"end":{"line":0,"character":5}},"severity":3,"message":"note info"},
        \\{"range":{"start":{"line":3,"character":7},"end":{"line":3,"character":8}},"severity":4,"message":"consider const"}
        \\]}}
    ;

    const formatted = try formatPublishDiagnostics(gpa, payload, max_diagnostics);
    defer gpa.free(formatted);
    try std.testing.expectEqualStrings(
        "/workspace/src/main.zig:10:5: [error] expected ';' after \"return\"\n" ++
            "/workspace/src/main.zig:20:1: [warning] unused variable\n" ++
            "/workspace/src/main.zig:1:3: [info] note info\n" ++
            "/workspace/src/main.zig:4:8: [hint] consider const\n",
        formatted,
    );

    // Cap at 2 items.
    const capped = try formatPublishDiagnostics(gpa, payload, 2);
    defer gpa.free(capped);
    try std.testing.expectEqualStrings(
        "/workspace/src/main.zig:10:5: [error] expected ';' after \"return\"\n" ++
            "/workspace/src/main.zig:20:1: [warning] unused variable\n",
        capped,
    );

    // Non-matching method returns empty slice.
    const other = try formatPublishDiagnostics(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"method\":\"window/logMessage\",\"params\":{\"type\":3,\"message\":\"hi\"}}",
        max_diagnostics,
    );
    defer gpa.free(other);
    try std.testing.expectEqual(@as(usize, 0), other.len);

    // Empty diagnostics array returns empty slice.
    const empty = try formatPublishDiagnostics(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///a.zig\",\"diagnostics\":[]}}",
        max_diagnostics,
    );
    defer gpa.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "queryDiagnostics end-to-end with mock /bin/sh LSP server" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Mock LSP server: replies to initialize, sends a diagnostics notification
    // for an unrelated file, then sends the matching publishDiagnostics frame.
    const mock_script =
        \\init='{"jsonrpc":"2.0","id":1,"result":{"capabilities":{}}}'
        \\other='{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///other.zig","diagnostics":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"severity":1,"message":"wrong file"}]}}'
        \\diag='{"jsonrpc":"2.0","method":"textDocument/publishDiagnostics","params":{"uri":"file:///tmp/demo.zig","diagnostics":[{"range":{"start":{"line":2,"character":6},"end":{"line":2,"character":12}},"severity":1,"message":"undeclared identifier"},{"range":{"start":{"line":5,"character":1},"end":{"line":5,"character":4}},"severity":2,"message":"unused local"}]}}'
        \\printf 'Content-Length: %d\r\n\r\n%s' "${#init}" "$init"
        \\printf 'Content-Length: %d\r\n\r\n%s' "${#other}" "$other"
        \\printf 'Content-Length: %d\r\n\r\n%s' "${#diag}" "$diag"
        \\sleep 2
    ;

    const argv = [_][]const u8{ "/bin/sh", "-c", mock_script };
    const out = try queryDiagnostics(
        io,
        gpa,
        &argv,
        "file:///tmp",
        "file:///tmp/demo.zig",
        "zig",
        "const std = @import(\"std\");\n",
        5_000,
    );
    defer gpa.free(out);

    try std.testing.expectEqualStrings(
        "/tmp/demo.zig:3:7: [error] undeclared identifier\n" ++
            "/tmp/demo.zig:6:2: [warning] unused local\n",
        out,
    );
}

test "formatPublishDiagnostics handles out-of-order fields and bare paths" {
    const gpa = std.testing.allocator;
    const payload =
        \\{"params":{"diagnostics":[{"message":"bad token","severity":1,"range":{"end":{"line":1,"character":5},"start":{"character":3,"line":1}}}],"uri":"src/foo.zig"},"method":"textDocument/publishDiagnostics","jsonrpc":"2.0"}
    ;
    const out = try formatPublishDiagnostics(gpa, payload, max_diagnostics);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("src/foo.zig:2:4: [error] bad token\n", out);
}

test "queryDiagnostics returns empty slice cleanly on timeout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const argv = [_][]const u8{ "/bin/sh", "-c", "sleep 5" };
    const out = try queryDiagnostics(
        io,
        gpa,
        &argv,
        "file:///tmp",
        "file:///tmp/slow.zig",
        "zig",
        "const x = 1;\n",
        100,
    );
    defer gpa.free(out);
    try std.testing.expectEqual(@as(usize, 0), out.len);
}
