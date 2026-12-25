const std = @import("std");

pub const Op = enum {
    get,
    set,
    delete,
    append,
};

pub const Error = error{
    InvalidPointer,
    PathNotFound,
    TypeMismatch,
    InvalidJson,
    MissingValue,
} || std.mem.Allocator.Error;

const max_json_depth: usize = 512;

const Span = struct {
    start: usize,
    end: usize,
};

const StringScan = struct {
    end: usize,
    has_escape: bool,
};

/// Decodes a single RFC 6901 JSON Pointer reference token (`~1` -> `/`, `~0` -> `~`).
/// Uses a fast copy path when no `~` escape sequence is present.
pub fn decodePointerToken(allocator: std.mem.Allocator, raw: []const u8) (error{InvalidPointer} || std.mem.Allocator.Error)![]u8 {
    if (std.mem.indexOfScalar(u8, raw, '~') == null) {
        return allocator.dupe(u8, raw);
    }

    const out = try allocator.alloc(u8, raw.len);
    errdefer allocator.free(out);

    const write_idx = try decodePointerTokenInto(raw, out);
    if (write_idx == out.len) return out;
    return allocator.realloc(out, write_idx);
}

fn decodePointerTokenInto(raw: []const u8, out: []u8) error{InvalidPointer}!usize {
    var write_idx: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '~') {
            if (i + 1 >= raw.len) return error.InvalidPointer;
            switch (raw[i + 1]) {
                '0' => out[write_idx] = '~',
                '1' => out[write_idx] = '/',
                else => return error.InvalidPointer,
            }
            write_idx += 1;
            i += 2;
        } else {
            out[write_idx] = raw[i];
            write_idx += 1;
            i += 1;
        }
    }
    return write_idx;
}

const DecodedToken = struct {
    slice: []const u8,
    allocated: ?[]u8 = null,

    fn deinit(self: DecodedToken, allocator: std.mem.Allocator) void {
        if (self.allocated) |buf| allocator.free(buf);
    }
};

/// Fast internal decoder: zero-alloc when no `~` is present or when `raw` fits in `stack_buf`.
inline fn decodePointerTokenFast(
    allocator: std.mem.Allocator,
    raw: []const u8,
    stack_buf: []u8,
) (error{InvalidPointer} || std.mem.Allocator.Error)!DecodedToken {
    if (std.mem.indexOfScalar(u8, raw, '~') == null) {
        return .{ .slice = raw };
    }
    if (raw.len <= stack_buf.len) {
        const len = try decodePointerTokenInto(raw, stack_buf);
        return .{ .slice = stack_buf[0..len] };
    }
    const owned = try decodePointerToken(allocator, raw);
    return .{ .slice = owned, .allocated = owned };
}

/// Parses an RFC 6901 array index (`"0"` or `[1-9][0-9]*`).
inline fn parseArrayIndex(token: []const u8) error{InvalidPointer}!usize {
    if (token.len == 1) {
        const c = token[0];
        if (c >= '0' and c <= '9') return c - '0';
        return error.InvalidPointer;
    }
    if (token.len == 0 or token[0] == '0') return error.InvalidPointer;
    var val: usize = 0;
    for (token) |c| {
        if (c < '0' or c > '9') return error.InvalidPointer;
        val = std.math.mul(usize, val, 10) catch return error.InvalidPointer;
        val = std.math.add(usize, val, c - '0') catch return error.InvalidPointer;
    }
    return val;
}

inline fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

inline fn isHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

inline fn hexVal(c: u8) u16 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    return c - 'A' + 10;
}

inline fn parseHex4(s: *const [4]u8) u16 {
    return (hexVal(s[0]) << 12) | (hexVal(s[1]) << 8) | (hexVal(s[2]) << 4) | hexVal(s[3]);
}

noinline fn skipWsLong(input: []const u8, pos: usize) usize {
    @branchHint(.cold);
    var i = pos;
    const Vec = @Vector(16, u8);
    const sp: Vec = @splat(' ');
    const tb: Vec = @splat('\t');
    const nl: Vec = @splat('\n');
    const cr: Vec = @splat('\r');
    while (i + 16 <= input.len) {
        const chunk: Vec = input[i..][0..16].*;
        const ws_mask = (chunk == sp) | (chunk == tb) | (chunk == nl) | (chunk == cr);
        const non_ws: u16 = ~@as(u16, @bitCast(ws_mask));
        if (non_ws != 0) {
            return i + @ctz(non_ws);
        }
        i += 16;
    }
    while (i < input.len and isWs(input[i])) : (i += 1) {}
    return i;
}

/// Skips RFC 8259 JSON whitespace, keeping the compact-JSON fast path scalar.
inline fn skipWs(input: []const u8, pos: usize) usize {
    if (pos < input.len and !isWs(input[pos])) return pos;
    if (pos >= input.len) return pos;
    const next = pos + 1;
    if (next < input.len and !isWs(input[next])) return next;
    return skipWsLong(input, next);
}

/// Scans a JSON string starting at `input[start] == '"'`, using 16-byte SIMD to skip
/// unescaped string interiors. Returns the byte index right after the closing `"` and
/// whether any backslash escape was seen.
fn scanJsonString(input: []const u8, start: usize) error{InvalidJson}!StringScan {
    std.debug.assert(start < input.len and input[start] == '"');
    var i = start + 1;
    var has_escape = false;
    const Vec = @Vector(16, u8);
    const quote_v: Vec = @splat('"');
    const slash_v: Vec = @splat('\\');
    const ctrl_v: Vec = @splat(0x20);

    while (true) {
        while (i + 16 <= input.len) {
            const chunk: Vec = input[i..][0..16].*;
            const special = (chunk == quote_v) | (chunk == slash_v) | (chunk < ctrl_v);
            const bits: u16 = @bitCast(special);
            if (bits != 0) {
                i += @ctz(bits);
                break;
            }
            i += 16;
        }
        while (i < input.len) {
            const c = input[i];
            if (c == '"') return .{ .end = i + 1, .has_escape = has_escape };
            if (c == '\\') {
                has_escape = true;
                i += 1;
                if (i >= input.len) return error.InvalidJson;
                switch (input[i]) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => i += 1,
                    'u' => {
                        if (i + 5 > input.len) return error.InvalidJson;
                        inline for (1..5) |k| {
                            if (!isHex(input[i + k])) return error.InvalidJson;
                        }
                        i += 5;
                    },
                    else => return error.InvalidJson,
                }
                break;
            }
            if (c < 0x20) return error.InvalidJson;
            i += 1;
        } else {
            return error.InvalidJson;
        }
    }
}

/// Compares the raw interior of a validated JSON string key against an unescaped pointer token
/// without allocating.
inline fn jsonKeyEquals(raw_key: []const u8, has_escape: bool, token: []const u8) bool {
    if (!has_escape) {
        if (raw_key.len != token.len) return false;
        if (raw_key.len <= 8) {
            if (raw_key.len >= 4) {
                return std.mem.readInt(u32, raw_key[0..4], .little) == std.mem.readInt(u32, token[0..4], .little) and
                    std.mem.readInt(u32, raw_key[raw_key.len - 4 ..][0..4], .little) == std.mem.readInt(u32, token[token.len - 4 ..][0..4], .little);
            }
            if (raw_key.len >= 2) {
                return std.mem.readInt(u16, raw_key[0..2], .little) == std.mem.readInt(u16, token[0..2], .little) and
                    raw_key[raw_key.len - 1] == token[token.len - 1];
            }
            return raw_key.len == 0 or raw_key[0] == token[0];
        }
        return std.mem.eql(u8, raw_key, token);
    }
    return jsonKeyEqualsEscaped(raw_key, token);
}

noinline fn jsonKeyEqualsEscaped(raw_key: []const u8, token: []const u8) bool {
    @branchHint(.cold);
    var ri: usize = 0;
    var ti: usize = 0;
    while (ri < raw_key.len) {
        if (raw_key[ri] != '\\') {
            if (ti >= token.len or token[ti] != raw_key[ri]) return false;
            ri += 1;
            ti += 1;
            continue;
        }
        ri += 1;
        switch (raw_key[ri]) {
            '"', '\\', '/' => |ch| {
                if (ti >= token.len or token[ti] != ch) return false;
                ri += 1;
                ti += 1;
            },
            'b' => {
                if (ti >= token.len or token[ti] != 0x08) return false;
                ri += 1;
                ti += 1;
            },
            'f' => {
                if (ti >= token.len or token[ti] != 0x0C) return false;
                ri += 1;
                ti += 1;
            },
            'n' => {
                if (ti >= token.len or token[ti] != '\n') return false;
                ri += 1;
                ti += 1;
            },
            'r' => {
                if (ti >= token.len or token[ti] != '\r') return false;
                ri += 1;
                ti += 1;
            },
            't' => {
                if (ti >= token.len or token[ti] != '\t') return false;
                ri += 1;
                ti += 1;
            },
            'u' => {
                const unit1 = parseHex4(raw_key[ri + 1 ..][0..4]);
                ri += 5;
                var cp: u21 = undefined;
                if (unit1 >= 0xD800 and unit1 <= 0xDBFF) {
                    if (ri + 6 <= raw_key.len and raw_key[ri] == '\\' and raw_key[ri + 1] == 'u') {
                        const unit2 = parseHex4(raw_key[ri + 2 ..][0..4]);
                        if (unit2 >= 0xDC00 and unit2 <= 0xDFFF) {
                            ri += 6;
                            cp = 0x10000 + ((@as(u21, unit1 - 0xD800) << 10) | @as(u21, unit2 - 0xDC00));
                        } else {
                            return false;
                        }
                    } else {
                        return false;
                    }
                } else if (unit1 >= 0xDC00 and unit1 <= 0xDFFF) {
                    return false;
                } else {
                    cp = @intCast(unit1);
                }
                var utf8_buf: [4]u8 = undefined;
                const utf8_len = std.unicode.utf8Encode(cp, &utf8_buf) catch return false;
                if (ti + utf8_len > token.len) return false;
                if (!std.mem.eql(u8, token[ti..][0..utf8_len], utf8_buf[0..utf8_len])) return false;
                ti += utf8_len;
            },
            else => unreachable,
        }
    }
    return ti == token.len;
}

/// Validates and skips an RFC 8259 JSON number starting at `start`.
fn skipJsonNumber(input: []const u8, start: usize) error{InvalidJson}!usize {
    var i = start;
    if (i < input.len and input[i] == '-') i += 1;
    if (i >= input.len) return error.InvalidJson;
    if (input[i] == '0') {
        i += 1;
    } else if (input[i] >= '1' and input[i] <= '9') {
        i += 1;
        while (i < input.len and input[i] >= '0' and input[i] <= '9') : (i += 1) {}
    } else {
        return error.InvalidJson;
    }
    if (i < input.len and input[i] == '.') {
        i += 1;
        if (i >= input.len or input[i] < '0' or input[i] > '9') return error.InvalidJson;
        i += 1;
        while (i < input.len and input[i] >= '0' and input[i] <= '9') : (i += 1) {}
    }
    if (i < input.len and (input[i] == 'e' or input[i] == 'E')) {
        i += 1;
        if (i < input.len and (input[i] == '+' or input[i] == '-')) i += 1;
        if (i >= input.len or input[i] < '0' or input[i] > '9') return error.InvalidJson;
        i += 1;
        while (i < input.len and input[i] >= '0' and input[i] <= '9') : (i += 1) {}
    }
    return i;
}

/// Validates and skips a complete RFC 8259 JSON value starting at `start` (non-whitespace).
fn skipJsonValue(input: []const u8, start: usize, depth: usize) error{InvalidJson}!usize {
    const Frame = enum { object_after_value, array_after_value };
    var stack: [max_json_depth + 1]Frame = undefined;
    var sp: usize = 0;
    var i = start;

    value_loop: while (true) {
        if (i >= input.len or depth + sp > max_json_depth) return error.InvalidJson;
        switch (input[i]) {
            '"' => i = (try scanJsonString(input, i)).end,
            '{' => {
                i = skipWs(input, i + 1);
                if (i >= input.len) return error.InvalidJson;
                if (input[i] == '}') {
                    i += 1;
                } else {
                    if (input[i] != '"') return error.InvalidJson;
                    i = (try scanJsonString(input, i)).end;
                    i = skipWs(input, i);
                    if (i >= input.len or input[i] != ':') return error.InvalidJson;
                    i = skipWs(input, i + 1);
                    stack[sp] = .object_after_value;
                    sp += 1;
                    continue :value_loop;
                }
            },
            '[' => {
                i = skipWs(input, i + 1);
                if (i >= input.len) return error.InvalidJson;
                if (input[i] == ']') {
                    i += 1;
                } else {
                    stack[sp] = .array_after_value;
                    sp += 1;
                    continue :value_loop;
                }
            },
            't' => {
                if (i + 4 <= input.len and std.mem.eql(u8, input[i..][0..4], "true")) {
                    i += 4;
                } else {
                    return error.InvalidJson;
                }
            },
            'f' => {
                if (i + 5 <= input.len and std.mem.eql(u8, input[i..][0..5], "false")) {
                    i += 5;
                } else {
                    return error.InvalidJson;
                }
            },
            'n' => {
                if (i + 4 <= input.len and std.mem.eql(u8, input[i..][0..4], "null")) {
                    i += 4;
                } else {
                    return error.InvalidJson;
                }
            },
            '-', '0'...'9' => i = try skipJsonNumber(input, i),
            else => return error.InvalidJson,
        }

        while (sp > 0) {
            i = skipWs(input, i);
            if (i >= input.len) return error.InvalidJson;
            switch (stack[sp - 1]) {
                .object_after_value => {
                    if (input[i] == '}') {
                        i += 1;
                        sp -= 1;
                        continue;
                    }
                    if (input[i] != ',') return error.InvalidJson;
                    i = skipWs(input, i + 1);
                    if (i >= input.len or input[i] != '"') return error.InvalidJson;
                    i = (try scanJsonString(input, i)).end;
                    i = skipWs(input, i);
                    if (i >= input.len or input[i] != ':') return error.InvalidJson;
                    i = skipWs(input, i + 1);
                    continue :value_loop;
                },
                .array_after_value => {
                    if (input[i] == ']') {
                        i += 1;
                        sp -= 1;
                        continue;
                    }
                    if (input[i] != ',') return error.InvalidJson;
                    i = skipWs(input, i + 1);
                    continue :value_loop;
                },
            }
        }
        return i;
    }
}

/// Validates that `text` contains a single valid JSON value (with optional surrounding whitespace)
/// and returns the trimmed `[start, end)` byte span.
fn validateJsonValue(text: []const u8) error{InvalidJson}!Span {
    const start = skipWs(text, 0);
    if (start >= text.len) return error.InvalidJson;
    const end = if (text[start] == '"')
        (try scanJsonString(text, start)).end
    else
        try skipJsonValue(text, start, 0);
    if (skipWs(text, end) != text.len) return error.InvalidJson;
    return .{ .start = start, .end = end };
}

/// Finds the start byte offset of the value for `token` in the JSON object starting at `obj_start`.
fn findObjectKeyValueStart(input: []const u8, obj_start: usize, token: []const u8) error{InvalidJson}!?usize {
    var i = skipWs(input, obj_start + 1);
    if (i >= input.len) return error.InvalidJson;
    if (input[i] == '}') return null;
    while (true) {
        if (i >= input.len or input[i] != '"') return error.InvalidJson;
        const key_scan = try scanJsonString(input, i);
        const key_raw = input[i + 1 .. key_scan.end - 1];
        i = skipWs(input, key_scan.end);
        if (i >= input.len or input[i] != ':') return error.InvalidJson;
        const val_start = skipWs(input, i + 1);
        if (val_start >= input.len) return error.InvalidJson;
        if (jsonKeyEquals(key_raw, key_scan.has_escape, token)) {
            return val_start;
        }
        i = try skipJsonValue(input, val_start, 0);
        i = skipWs(input, i);
        if (i >= input.len) return error.InvalidJson;
        if (input[i] == '}') return null;
        if (input[i] != ',') return error.InvalidJson;
        i = skipWs(input, i + 1);
    }
}

/// Walks only the RFC 6901 pointer tokens from `root_start` and returns the byte offset
/// of the target value's first byte.
fn findPointerStart(
    allocator: std.mem.Allocator,
    input: []const u8,
    root_start: usize,
    pointer: []const u8,
) Error!usize {
    if (pointer.len == 0) return root_start;
    if (pointer[0] != '/') return error.InvalidPointer;

    var cur = root_start;
    var tok_buf: [256]u8 = undefined;
    var p: usize = 1;
    while (true) {
        var seg_end = p;
        while (seg_end < pointer.len and pointer[seg_end] != '/') : (seg_end += 1) {}
        const raw_token = pointer[p..seg_end];
        const decoded = try decodePointerTokenFast(allocator, raw_token, &tok_buf);
        defer decoded.deinit(allocator);
        const token = decoded.slice;

        if (cur >= input.len) return error.InvalidJson;
        switch (input[cur]) {
            '{' => {
                cur = (try findObjectKeyValueStart(input, cur, token)) orelse return error.PathNotFound;
            },
            '[' => {
                if (std.mem.eql(u8, token, "-")) return error.PathNotFound;
                const target_idx = try parseArrayIndex(token);
                var i = skipWs(input, cur + 1);
                if (i >= input.len) return error.InvalidJson;
                if (input[i] == ']') return error.PathNotFound;
                var idx: usize = 0;
                while (true) {
                    if (idx == target_idx) {
                        cur = i;
                        break;
                    }
                    i = try skipJsonValue(input, i, 0);
                    i = skipWs(input, i);
                    if (i >= input.len) return error.InvalidJson;
                    if (input[i] == ']') return error.PathNotFound;
                    if (input[i] != ',') return error.InvalidJson;
                    i = skipWs(input, i + 1);
                    idx += 1;
                }
            },
            else => {
                _ = try skipJsonValue(input, cur, 0);
                return error.TypeMismatch;
            },
        }
        if (seg_end == pointer.len) break;
        p = seg_end + 1;
    }
    return cur;
}

/// Single-allocation splice: `prefix ++ middle ++ suffix` with trailing `\n` ensured.
fn spliceOutput(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    middle: []const u8,
    suffix: []const u8,
) std.mem.Allocator.Error![]u8 {
    const last_byte: ?u8 = if (suffix.len > 0)
        suffix[suffix.len - 1]
    else if (middle.len > 0)
        middle[middle.len - 1]
    else if (prefix.len > 0)
        prefix[prefix.len - 1]
    else
        null;
    const needs_nl = last_byte == null or last_byte.? != '\n';
    const total = prefix.len + middle.len + suffix.len + @intFromBool(needs_nl);
    const out = try allocator.alloc(u8, total);
    @memcpy(out[0..prefix.len], prefix);
    @memcpy(out[prefix.len..][0..middle.len], middle);
    @memcpy(out[prefix.len + middle.len ..][0..suffix.len], suffix);
    if (needs_nl) out[total - 1] = '\n';
    return out;
}

fn jsonEscapedLen(s: []const u8) usize {
    var len: usize = 0;
    for (s) |c| {
        len += switch (c) {
            '"', '\\', '\n', '\r', '\t', 0x08, 0x0C => 2,
            0x00...0x07, 0x0B, 0x0E...0x1F => 6,
            else => 1,
        };
    }
    return len;
}

fn writeJsonEscaped(dst: []u8, s: []const u8) usize {
    const hex = "0123456789abcdef";
    var w: usize = 0;
    for (s) |c| {
        switch (c) {
            '"' => {
                dst[w] = '\\';
                dst[w + 1] = '"';
                w += 2;
            },
            '\\' => {
                dst[w] = '\\';
                dst[w + 1] = '\\';
                w += 2;
            },
            '\n' => {
                dst[w] = '\\';
                dst[w + 1] = 'n';
                w += 2;
            },
            '\r' => {
                dst[w] = '\\';
                dst[w + 1] = 'r';
                w += 2;
            },
            '\t' => {
                dst[w] = '\\';
                dst[w + 1] = 't';
                w += 2;
            },
            0x08 => {
                dst[w] = '\\';
                dst[w + 1] = 'b';
                w += 2;
            },
            0x0C => {
                dst[w] = '\\';
                dst[w + 1] = 'f';
                w += 2;
            },
            0x00...0x07, 0x0B, 0x0E...0x1F => {
                dst[w] = '\\';
                dst[w + 1] = 'u';
                dst[w + 2] = '0';
                dst[w + 3] = '0';
                dst[w + 4] = hex[c >> 4];
                dst[w + 5] = hex[c & 0x0F];
                w += 6;
            },
            else => {
                dst[w] = c;
                w += 1;
            },
        }
    }
    return w;
}

/// Single-allocation splice inserting a new object key-value pair.
fn spliceInsertObjectKey(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    has_entries: bool,
    key: []const u8,
    clean_val: []const u8,
    suffix: []const u8,
) std.mem.Allocator.Error![]u8 {
    const open_key: []const u8 = if (has_entries) ", \"" else "\"";
    const mid_sep: []const u8 = "\": ";
    const esc_len = jsonEscapedLen(key);
    const needs_nl = suffix.len == 0 or suffix[suffix.len - 1] != '\n';
    const total = prefix.len + open_key.len + esc_len + mid_sep.len + clean_val.len + suffix.len + @intFromBool(needs_nl);
    const out = try allocator.alloc(u8, total);
    var w: usize = 0;
    @memcpy(out[w..][0..prefix.len], prefix);
    w += prefix.len;
    @memcpy(out[w..][0..open_key.len], open_key);
    w += open_key.len;
    if (esc_len == key.len) {
        @memcpy(out[w..][0..key.len], key);
        w += key.len;
    } else {
        w += writeJsonEscaped(out[w..], key);
    }
    @memcpy(out[w..][0..mid_sep.len], mid_sep);
    w += mid_sep.len;
    @memcpy(out[w..][0..clean_val.len], clean_val);
    w += clean_val.len;
    @memcpy(out[w..][0..suffix.len], suffix);
    w += suffix.len;
    if (needs_nl) out[w] = '\n';
    return out;
}

/// Appends `clean_val` to the JSON array starting at `arr_start` in a single allocation.
fn appendToArray(
    allocator: std.mem.Allocator,
    json_text: []const u8,
    arr_start: usize,
    clean_val: []const u8,
) Error![]u8 {
    var i = skipWs(json_text, arr_start + 1);
    if (i >= json_text.len) return error.InvalidJson;
    if (json_text[i] == ']') {
        return spliceOutput(allocator, json_text[0..i], clean_val, json_text[i..]);
    }
    var last_end: usize = undefined;
    while (true) {
        last_end = try skipJsonValue(json_text, i, 0);
        i = skipWs(json_text, last_end);
        if (i >= json_text.len) return error.InvalidJson;
        if (json_text[i] == ']') {
            const prefix = json_text[0..last_end];
            const suffix = json_text[last_end..];
            const needs_nl = suffix.len == 0 or suffix[suffix.len - 1] != '\n';
            const total = prefix.len + 2 + clean_val.len + suffix.len + @intFromBool(needs_nl);
            const out = try allocator.alloc(u8, total);
            var w: usize = 0;
            @memcpy(out[w..][0..prefix.len], prefix);
            w += prefix.len;
            out[w] = ',';
            out[w + 1] = ' ';
            w += 2;
            @memcpy(out[w..][0..clean_val.len], clean_val);
            w += clean_val.len;
            @memcpy(out[w..][0..suffix.len], suffix);
            w += suffix.len;
            if (needs_nl) out[w] = '\n';
            return out;
        }
        if (json_text[i] != ',') return error.InvalidJson;
        i = skipWs(json_text, i + 1);
    }
}

/// Reads or edits JSON documents using RFC 6901 JSON Pointer syntax.
///
/// Uses a zero-DOM SIMD byte-range scanner and single-splice output emitter.
pub fn editJson(
    allocator: std.mem.Allocator,
    json_text: []const u8,
    op: Op,
    pointer: []const u8,
    value_json: ?[]const u8,
) Error![]u8 {
    if (pointer.len > 0 and pointer[0] != '/') return error.InvalidPointer;

    const root_start = skipWs(json_text, 0);
    if (root_start >= json_text.len) return error.InvalidJson;

    switch (op) {
        .get => {
            if (pointer.len == 0) {
                const span = try validateJsonValue(json_text);
                return allocator.dupe(u8, json_text[span.start..span.end]);
            }
            const val_start = try findPointerStart(allocator, json_text, root_start, pointer);
            const val_end = try skipJsonValue(json_text, val_start, 0);
            const after = skipWs(json_text, val_end);
            if (after >= json_text.len or (json_text[after] != ',' and json_text[after] != '}' and json_text[after] != ']')) {
                return error.InvalidJson;
            }
            return allocator.dupe(u8, json_text[val_start..val_end]);
        },
        .set => {
            const val_text = value_json orelse return error.MissingValue;
            const val_span = try validateJsonValue(val_text);
            const clean_val = val_text[val_span.start..val_span.end];

            if (pointer.len == 0) {
                _ = try validateJsonValue(json_text);
                return spliceOutput(allocator, clean_val, "", "");
            }

            const last_slash = std.mem.lastIndexOfScalar(u8, pointer, '/').?;
            const parent_pointer = pointer[0..last_slash];
            const raw_token = pointer[last_slash + 1 ..];

            const parent_start = try findPointerStart(allocator, json_text, root_start, parent_pointer);
            var tok_buf: [256]u8 = undefined;
            const decoded = try decodePointerTokenFast(allocator, raw_token, &tok_buf);
            defer decoded.deinit(allocator);
            const token = decoded.slice;

            switch (json_text[parent_start]) {
                '{' => {
                    var i = skipWs(json_text, parent_start + 1);
                    if (i >= json_text.len) return error.InvalidJson;
                    if (json_text[i] == '}') {
                        return spliceInsertObjectKey(allocator, json_text[0..i], false, token, clean_val, json_text[i..]);
                    }
                    var last_val_end: usize = undefined;
                    while (true) {
                        if (i >= json_text.len or json_text[i] != '"') return error.InvalidJson;
                        const key_scan = try scanJsonString(json_text, i);
                        const key_raw = json_text[i + 1 .. key_scan.end - 1];
                        i = skipWs(json_text, key_scan.end);
                        if (i >= json_text.len or json_text[i] != ':') return error.InvalidJson;
                        const val_start = skipWs(json_text, i + 1);
                        if (val_start >= json_text.len) return error.InvalidJson;
                        if (jsonKeyEquals(key_raw, key_scan.has_escape, token)) {
                            const val_end = try skipJsonValue(json_text, val_start, 0);
                            const after = skipWs(json_text, val_end);
                            if (after >= json_text.len or (json_text[after] != ',' and json_text[after] != '}')) {
                                return error.InvalidJson;
                            }
                            return spliceOutput(allocator, json_text[0..val_start], clean_val, json_text[val_end..]);
                        }
                        last_val_end = try skipJsonValue(json_text, val_start, 0);
                        i = skipWs(json_text, last_val_end);
                        if (i >= json_text.len) return error.InvalidJson;
                        if (json_text[i] == '}') {
                            return spliceInsertObjectKey(allocator, json_text[0..last_val_end], true, token, clean_val, json_text[last_val_end..]);
                        }
                        if (json_text[i] != ',') return error.InvalidJson;
                        i = skipWs(json_text, i + 1);
                    }
                },
                '[' => {
                    if (std.mem.eql(u8, token, "-")) {
                        return appendToArray(allocator, json_text, parent_start, clean_val);
                    }
                    const target_idx = try parseArrayIndex(token);
                    var i = skipWs(json_text, parent_start + 1);
                    if (i >= json_text.len) return error.InvalidJson;
                    if (json_text[i] == ']') return error.PathNotFound;
                    var idx: usize = 0;
                    while (true) {
                        if (idx == target_idx) {
                            const val_end = try skipJsonValue(json_text, i, 0);
                            const after = skipWs(json_text, val_end);
                            if (after >= json_text.len or (json_text[after] != ',' and json_text[after] != ']')) {
                                return error.InvalidJson;
                            }
                            return spliceOutput(allocator, json_text[0..i], clean_val, json_text[val_end..]);
                        }
                        i = try skipJsonValue(json_text, i, 0);
                        i = skipWs(json_text, i);
                        if (i >= json_text.len) return error.InvalidJson;
                        if (json_text[i] == ']') return error.PathNotFound;
                        if (json_text[i] != ',') return error.InvalidJson;
                        i = skipWs(json_text, i + 1);
                        idx += 1;
                    }
                },
                else => {
                    _ = try skipJsonValue(json_text, parent_start, 0);
                    return error.TypeMismatch;
                },
            }
        },
        .delete => {
            if (pointer.len == 0) return error.InvalidPointer;

            const last_slash = std.mem.lastIndexOfScalar(u8, pointer, '/').?;
            const parent_pointer = pointer[0..last_slash];
            const raw_token = pointer[last_slash + 1 ..];

            const parent_start = try findPointerStart(allocator, json_text, root_start, parent_pointer);
            var tok_buf: [256]u8 = undefined;
            const decoded = try decodePointerTokenFast(allocator, raw_token, &tok_buf);
            defer decoded.deinit(allocator);
            const token = decoded.slice;

            switch (json_text[parent_start]) {
                '{' => {
                    var i = skipWs(json_text, parent_start + 1);
                    if (i >= json_text.len) return error.InvalidJson;
                    if (json_text[i] == '}') return error.PathNotFound;
                    var prev_val_end: ?usize = null;
                    while (true) {
                        if (i >= json_text.len or json_text[i] != '"') return error.InvalidJson;
                        const entry_start = i;
                        const key_scan = try scanJsonString(json_text, i);
                        const key_raw = json_text[i + 1 .. key_scan.end - 1];
                        i = skipWs(json_text, key_scan.end);
                        if (i >= json_text.len or json_text[i] != ':') return error.InvalidJson;
                        const val_start = skipWs(json_text, i + 1);
                        if (val_start >= json_text.len) return error.InvalidJson;
                        const val_end = try skipJsonValue(json_text, val_start, 0);
                        const after = skipWs(json_text, val_end);
                        if (after >= json_text.len) return error.InvalidJson;

                        if (jsonKeyEquals(key_raw, key_scan.has_escape, token)) {
                            if (json_text[after] == ',') {
                                const next_start = skipWs(json_text, after + 1);
                                if (next_start >= json_text.len or json_text[next_start] != '"') return error.InvalidJson;
                                return spliceOutput(allocator, json_text[0..entry_start], "", json_text[next_start..]);
                            }
                            if (json_text[after] == '}') {
                                const cut_start = prev_val_end orelse entry_start;
                                return spliceOutput(allocator, json_text[0..cut_start], "", json_text[val_end..]);
                            }
                            return error.InvalidJson;
                        }

                        prev_val_end = val_end;
                        if (json_text[after] == '}') return error.PathNotFound;
                        if (json_text[after] != ',') return error.InvalidJson;
                        i = skipWs(json_text, after + 1);
                    }
                },
                '[' => {
                    if (std.mem.eql(u8, token, "-")) return error.PathNotFound;
                    const target_idx = try parseArrayIndex(token);
                    var i = skipWs(json_text, parent_start + 1);
                    if (i >= json_text.len) return error.InvalidJson;
                    if (json_text[i] == ']') return error.PathNotFound;
                    var prev_elem_end: ?usize = null;
                    var idx: usize = 0;
                    while (true) {
                        const elem_start = i;
                        const elem_end = try skipJsonValue(json_text, elem_start, 0);
                        const after = skipWs(json_text, elem_end);
                        if (after >= json_text.len) return error.InvalidJson;

                        if (idx == target_idx) {
                            if (json_text[after] == ',') {
                                const next_start = skipWs(json_text, after + 1);
                                if (next_start >= json_text.len or json_text[next_start] == ']') return error.InvalidJson;
                                return spliceOutput(allocator, json_text[0..elem_start], "", json_text[next_start..]);
                            }
                            if (json_text[after] == ']') {
                                const cut_start = prev_elem_end orelse elem_start;
                                return spliceOutput(allocator, json_text[0..cut_start], "", json_text[elem_end..]);
                            }
                            return error.InvalidJson;
                        }

                        prev_elem_end = elem_end;
                        if (json_text[after] == ']') return error.PathNotFound;
                        if (json_text[after] != ',') return error.InvalidJson;
                        i = skipWs(json_text, after + 1);
                        idx += 1;
                    }
                },
                else => {
                    _ = try skipJsonValue(json_text, parent_start, 0);
                    return error.TypeMismatch;
                },
            }
        },
        .append => {
            const val_text = value_json orelse return error.MissingValue;
            const val_span = try validateJsonValue(val_text);
            const clean_val = val_text[val_span.start..val_span.end];

            const target_start: usize = blk: {
                if (std.mem.endsWith(u8, pointer, "/-")) {
                    const parent_ptr = pointer[0 .. pointer.len - 2];
                    const parent_start = try findPointerStart(allocator, json_text, root_start, parent_ptr);
                    switch (json_text[parent_start]) {
                        '[' => break :blk parent_start,
                        '{' => {
                            break :blk (try findObjectKeyValueStart(json_text, parent_start, "-")) orelse return error.PathNotFound;
                        },
                        else => {
                            _ = try skipJsonValue(json_text, parent_start, 0);
                            return error.TypeMismatch;
                        },
                    }
                }
                break :blk try findPointerStart(allocator, json_text, root_start, pointer);
            };

            if (json_text[target_start] != '[') {
                _ = try skipJsonValue(json_text, target_start, 0);
                return error.TypeMismatch;
            }
            return appendToArray(allocator, json_text, target_start, clean_val);
        },
    }
}

test "decodePointerToken handles plain tokens and RFC 6901 escapes" {
    const alloc = std.testing.allocator;

    const plain = try decodePointerToken(alloc, "cells");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("cells", plain);

    const slash = try decodePointerToken(alloc, "a~1b");
    defer alloc.free(slash);
    try std.testing.expectEqualStrings("a/b", slash);

    const tilde = try decodePointerToken(alloc, "m~0n");
    defer alloc.free(tilde);
    try std.testing.expectEqualStrings("m~n", tilde);

    // RFC 6901: ~01 must decode to ~1, not /
    const order = try decodePointerToken(alloc, "~01");
    defer alloc.free(order);
    try std.testing.expectEqualStrings("~1", order);

    try std.testing.expectError(error.InvalidPointer, decodePointerToken(alloc, "bad~"));
    try std.testing.expectError(error.InvalidPointer, decodePointerToken(alloc, "bad~2"));
}

test "editJson get, set, delete, append" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc =
        \\{
        \\  "name": "microagent",
        \\  "items": [10, 20, 30],
        \\  "nested": {"flag": true}
        \\}
    ;

    // get scalar, array element, root
    try std.testing.expectEqualStrings("\"microagent\"", try editJson(arena, doc, .get, "/name", null));
    try std.testing.expectEqualStrings("20", try editJson(arena, doc, .get, "/items/1", null));
    try std.testing.expectEqualStrings("true", try editJson(arena, doc, .get, "/nested/flag", null));

    const root_out = try editJson(arena, doc, .get, "", null);
    try std.testing.expect(std.mem.indexOf(u8, root_out, "\"microagent\"") != null);

    // set existing key, new key, array element, and array append via /-
    const set_key = try editJson(arena, doc, .set, "/nested/count", "42");
    try std.testing.expect(std.mem.endsWith(u8, set_key, "\n"));
    try std.testing.expectEqualStrings("42", try editJson(arena, set_key, .get, "/nested/count", null));

    const set_elem = try editJson(arena, doc, .set, "/items/1", "99");
    try std.testing.expectEqualStrings("99", try editJson(arena, set_elem, .get, "/items/1", null));

    const set_dash = try editJson(arena, doc, .set, "/items/-", "40");
    try std.testing.expectEqualStrings("40", try editJson(arena, set_dash, .get, "/items/3", null));

    // append with both /items and /items/-
    const app1 = try editJson(arena, doc, .append, "/items", "40");
    try std.testing.expectEqualStrings("40", try editJson(arena, app1, .get, "/items/3", null));

    const app2 = try editJson(arena, doc, .append, "/items/-", "50");
    try std.testing.expectEqualStrings("50", try editJson(arena, app2, .get, "/items/3", null));

    // delete object key and array element
    const del_key = try editJson(arena, doc, .delete, "/nested/flag", null);
    try std.testing.expectError(error.PathNotFound, editJson(arena, del_key, .get, "/nested/flag", null));

    const del_elem = try editJson(arena, doc, .delete, "/items/1", null);
    try std.testing.expectEqualStrings("30", try editJson(arena, del_elem, .get, "/items/1", null));
    try std.testing.expectError(error.PathNotFound, editJson(arena, del_elem, .get, "/items/2", null));
}

test "editJson RFC 6901 ~0 and ~1 escaping" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc =
        \\{
        \\  "a/b": 1,
        \\  "m~n": 2,
        \\  "~1": 3,
        \\  "": 4
        \\}
    ;

    try std.testing.expectEqualStrings("1", try editJson(arena, doc, .get, "/a~1b", null));
    try std.testing.expectEqualStrings("2", try editJson(arena, doc, .get, "/m~0n", null));
    try std.testing.expectEqualStrings("3", try editJson(arena, doc, .get, "/~01", null));
    try std.testing.expectEqualStrings("4", try editJson(arena, doc, .get, "/", null));

    const updated = try editJson(arena, doc, .set, "/a~1b", "10");
    try std.testing.expectEqualStrings("10", try editJson(arena, updated, .get, "/a~1b", null));

    const deleted = try editJson(arena, updated, .delete, "/m~0n", null);
    try std.testing.expectError(error.PathNotFound, editJson(arena, deleted, .get, "/m~0n", null));
}

test "editJson Jupyter .ipynb cell editing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ipynb =
        \\{
        \\  "cells": [
        \\    {
        \\      "cell_type": "markdown",
        \\      "metadata": {},
        \\      "source": ["# Title\n"]
        \\    },
        \\    {
        \\      "cell_type": "code",
        \\      "execution_count": null,
        \\      "metadata": {},
        \\      "outputs": [],
        \\      "source": ["x = 1\n"]
        \\    }
        \\  ],
        \\  "metadata": {"kernelspec": {"name": "python3"}},
        \\  "nbformat": 4,
        \\  "nbformat_minor": 5
        \\}
    ;

    // Update code cell source
    const edited = try editJson(arena, ipynb, .set, "/cells/1/source", "[\"x = 2\\n\", \"print(x)\\n\"]");
    try std.testing.expectEqualStrings("\"print(x)\\n\"", try editJson(arena, edited, .get, "/cells/1/source/1", null));

    // Append a new cell using /cells/-
    const new_cell =
        \\{"cell_type":"code","execution_count":null,"metadata":{},"outputs":[],"source":["y = x + 1\n"]}
    ;
    const with_cell = try editJson(arena, edited, .append, "/cells/-", new_cell);
    try std.testing.expectEqualStrings("\"y = x + 1\\n\"", try editJson(arena, with_cell, .get, "/cells/2/source/0", null));

    // Delete first markdown cell
    const trimmed = try editJson(arena, with_cell, .delete, "/cells/0", null);
    try std.testing.expectEqualStrings("\"code\"", try editJson(arena, trimmed, .get, "/cells/0/cell_type", null));
}

test "editJson error cases" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc = "{\"a\": 1, \"arr\": [1, 2]}";

    try std.testing.expectError(error.InvalidPointer, editJson(arena, doc, .get, "a", null));
    try std.testing.expectError(error.InvalidPointer, editJson(arena, doc, .get, "/arr/01", null));
    try std.testing.expectError(error.InvalidPointer, editJson(arena, doc, .get, "/arr/foo", null));
    try std.testing.expectError(error.InvalidPointer, editJson(arena, doc, .delete, "", null));
    try std.testing.expectError(error.PathNotFound, editJson(arena, doc, .get, "/missing", null));
    try std.testing.expectError(error.PathNotFound, editJson(arena, doc, .get, "/arr/5", null));
    try std.testing.expectError(error.PathNotFound, editJson(arena, doc, .get, "/arr/-", null));
    try std.testing.expectError(error.PathNotFound, editJson(arena, doc, .delete, "/missing", null));
    try std.testing.expectError(error.TypeMismatch, editJson(arena, doc, .get, "/a/b", null));
    try std.testing.expectError(error.TypeMismatch, editJson(arena, doc, .append, "/a", "3"));
    try std.testing.expectError(error.InvalidJson, editJson(arena, "{bad", .get, "", null));
    try std.testing.expectError(error.InvalidJson, editJson(arena, doc, .set, "/a", "{bad"));
    try std.testing.expectError(error.MissingValue, editJson(arena, doc, .set, "/a", null));
    try std.testing.expectError(error.MissingValue, editJson(arena, doc, .append, "/arr", null));
}

test "editJson edge cases: empty containers, escaped JSON keys, trailing whitespace, malformed JSON" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Empty object insert + get + delete back to empty
    const empty_obj = "  {  }  \n";
    const obj1 = try editJson(arena, empty_obj, .set, "/k\"1\\x", "\"hello\"");
    try std.testing.expectEqualStrings("\"hello\"", try editJson(arena, obj1, .get, "/k\"1\\x", null));
    const obj2 = try editJson(arena, obj1, .set, "/second", "123.45e-2");
    try std.testing.expectEqualStrings("123.45e-2", try editJson(arena, obj2, .get, "/second", null));
    // Delete last key, then only remaining key
    const obj3 = try editJson(arena, obj2, .delete, "/second", null);
    try std.testing.expectError(error.PathNotFound, editJson(arena, obj3, .get, "/second", null));
    try std.testing.expectEqualStrings("\"hello\"", try editJson(arena, obj3, .get, "/k\"1\\x", null));
    const obj4 = try editJson(arena, obj3, .delete, "/k\"1\\x", null);
    try std.testing.expectError(error.PathNotFound, editJson(arena, obj4, .get, "/k\"1\\x", null));

    // Empty array append + set + delete first/last/only
    const empty_arr = "  [  ]  ";
    const arr1 = try editJson(arena, empty_arr, .append, "", "1");
    try std.testing.expectEqualStrings("1", try editJson(arena, arr1, .get, "/0", null));
    const arr2 = try editJson(arena, arr1, .append, "/-", "2");
    try std.testing.expectEqualStrings("2", try editJson(arena, arr2, .get, "/1", null));
    const arr3 = try editJson(arena, arr2, .delete, "/1", null);
    try std.testing.expectError(error.PathNotFound, editJson(arena, arr3, .get, "/1", null));
    const arr4 = try editJson(arena, arr3, .delete, "/0", null);
    try std.testing.expectError(error.PathNotFound, editJson(arena, arr4, .get, "/0", null));

    // JSON-escaped keys (\uXXXX, \/, \n) and long SIMD-skipped strings
    const esc_doc =
        \\{
        \\  "long_prefix_0123456789abcdef0123456789abcdef": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"escaped\"",
        \\  "a\/b": 7,
        \\  "\u006b\u0065\u0079": [true, false, null],
        \\  "-": [100]
        \\}
    ;
    try std.testing.expectEqualStrings("7", try editJson(arena, esc_doc, .get, "/a~1b", null));
    try std.testing.expectEqualStrings("false", try editJson(arena, esc_doc, .get, "/key/1", null));
    // Append to object key "-" via "/-"
    const dash_app = try editJson(arena, esc_doc, .append, "/-", "200");
    try std.testing.expectEqualStrings("200", try editJson(arena, dash_app, .get, "/-/1", null));

    // Replace root
    const replaced_root = try editJson(arena, "{\"a\":1}", .set, "", "  [1, 2, 3]  ");
    try std.testing.expectEqualStrings("[1, 2, 3]\n", replaced_root);

    // Malformed JSON edge cases
    try std.testing.expectError(error.InvalidJson, editJson(arena, "", .get, "", null));
    try std.testing.expectError(error.InvalidJson, editJson(arena, "   ", .get, "", null));
    try std.testing.expectError(error.InvalidJson, editJson(arena, "{\"a\": 1} extra", .get, "", null));
    try std.testing.expectError(error.InvalidJson, editJson(arena, "{\"a\": \"unterminated}", .get, "/a", null));
    try std.testing.expectError(error.InvalidJson, editJson(arena, "{\"a\": \"bad\nescape\"}", .get, "/a", null));
    try std.testing.expectError(error.InvalidJson, editJson(arena, "{\"a\": 01}", .get, "/a", null));
    try std.testing.expectError(error.InvalidJson, editJson(arena, "{\"a\": 1}", .set, "/a", "1 2"));
    try std.testing.expectError(error.InvalidJson, editJson(arena, "{\"a\": 1}", .set, "/a", "\"\\u123G\""));
    try std.testing.expectError(error.InvalidJson, editJson(arena, "{\"a\": 1,}", .delete, "/a", null));
}
