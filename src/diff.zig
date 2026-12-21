//! In-process unified line diff generator.
//!
//! Pure leaf module (imports only `std`). Uses O(N) common prefix/suffix line
//! trimming followed by Myers shortest-edit-script diff on the trimmed middle
//! slice, with a bounded fallback when the middle exceeds `max_diff_lines` or
//! `max_myers_d`.

const std = @import("std");

/// Maximum combined trimmed line count (`a_mid.len + b_mid.len`) passed to
/// Myers diff before falling back to a bounded full-hunk replacement.
pub const max_diff_lines: usize = 8192;

/// Maximum Myers edit distance before falling back to a bounded replacement.
const max_myers_d: usize = 1024;

const no_newline_marker = "\\ No newline at end of file\n";

/// Maximum line count per side (and Myers edit distance) handled entirely on
/// the stack before spilling to heap allocations.
const stack_window_limit: usize = 64;

/// Computes a standard unified diff between `a_text` and `b_text` with
/// `context_lines` lines of surrounding context.
///
/// Returns an empty allocated slice when `a_text` and `b_text` are identical.
/// Caller owns the returned slice and must free it with `allocator.free`.
pub fn unifiedDiff(
    allocator: std.mem.Allocator,
    a_name: []const u8,
    b_name: []const u8,
    a_text: []const u8,
    b_text: []const u8,
    context_lines: usize,
) ![]u8 {
    // Fused SIMD pass: locate the first differing byte while counting newlines
    // in `a_text[0..diff_pos]` in a single pass.
    const pd = fusedPrefixDiffAndNewlines(a_text, b_text) orelse {
        return allocator.alloc(u8, 0);
    };
    const diff_pos = pd.diff_pos;
    var line_offset = pd.nl_count;

    // Byte-level prefix/suffix windowing: only split lines inside the changed
    // window plus `context_lines + 1` surrounding lines, avoiding O(N) line-slice
    // allocation across unchanged regions of large files.
    const keep_ctx = context_lines + 1;
    var win_start: usize = if (diff_pos > 0)
        if (std.mem.lastIndexOfScalar(u8, a_text[0..diff_pos], '\n')) |nl| nl + 1 else 0
    else
        0;
    var back: usize = 0;
    while (back < keep_ctx and win_start > 0) : (back += 1) {
        const prev = win_start - 1;
        line_offset -= 1;
        win_start = if (std.mem.lastIndexOfScalar(u8, a_text[0..prev], '\n')) |nl| nl + 1 else 0;
    }

    const a_rem = a_text[win_start..];
    const b_rem = b_text[win_start..];
    const common_suf = commonSuffixLen(a_rem, b_rem);

    var a_win_end = a_rem.len - common_suf;
    var b_win_end = b_rem.len - common_suf;
    // Advance past the current line containing the last differing byte, plus `keep_ctx` lines.
    a_win_end = advanceLines(a_rem, a_win_end, keep_ctx + 1);
    b_win_end = advanceLines(b_rem, b_win_end, keep_ctx + 1);

    const a_win_at_eof = (win_start + a_win_end == a_text.len);
    const b_win_at_eof = (win_start + b_win_end == b_text.len);

    var a_lines_stack: [stack_window_limit][]const u8 = undefined;
    const a_split = try splitLinesInto(allocator, a_rem[0..a_win_end], &a_lines_stack);
    defer a_split.deinit(allocator);

    var b_lines_stack: [stack_window_limit][]const u8 = undefined;
    const b_split = try splitLinesInto(allocator, b_rem[0..b_win_end], &b_lines_stack);
    defer b_split.deinit(allocator);

    const a_lines = a_split.lines;
    const b_lines = b_split.lines;
    const a_has_nl = if (a_win_at_eof) a_split.has_trailing_nl else true;
    const b_has_nl = if (b_win_at_eof) b_split.has_trailing_nl else true;

    // O(N) common prefix trimming.
    const min_len = @min(a_lines.len, b_lines.len);
    var prefix: usize = 0;
    while (prefix < min_len and std.mem.eql(u8, a_lines[prefix], b_lines[prefix])) {
        prefix += 1;
    }

    // O(N) common suffix trimming.
    const max_suffix = min_len - prefix;
    var suffix: usize = 0;
    while (suffix < max_suffix and std.mem.eql(
        u8,
        a_lines[a_lines.len - 1 - suffix],
        b_lines[b_lines.len - 1 - suffix],
    )) {
        suffix += 1;
    }

    const a_mid = a_lines[prefix .. a_lines.len - suffix];
    const b_mid = b_lines[prefix .. b_lines.len - suffix];

    var changes: ChangeList = .{};
    defer changes.deinit(allocator);

    if (a_mid.len == 0 and b_mid.len == 0) {
        // Lines are identical; only trailing newline differs.
        if (a_has_nl != b_has_nl and a_lines.len > 0 and b_lines.len > 0) {
            try changes.append(allocator, .{
                .a_start = a_lines.len - 1,
                .a_end = a_lines.len,
                .b_start = b_lines.len - 1,
                .b_end = b_lines.len,
            });
        } else {
            return allocator.alloc(u8, 0);
        }
    } else if (a_mid.len == 0) {
        try changes.append(allocator, .{
            .a_start = prefix,
            .a_end = prefix,
            .b_start = prefix,
            .b_end = prefix + b_mid.len,
        });
    } else if (b_mid.len == 0) {
        try changes.append(allocator, .{
            .a_start = prefix,
            .a_end = prefix + a_mid.len,
            .b_start = prefix,
            .b_end = prefix,
        });
    } else if (a_mid.len + b_mid.len > max_diff_lines) {
        // Bounded-memory fallback for very large middle regions.
        try changes.append(allocator, .{
            .a_start = prefix,
            .a_end = prefix + a_mid.len,
            .b_start = prefix,
            .b_end = prefix + b_mid.len,
        });
    } else {
        const ok = try computeMyersChanges(allocator, a_mid, b_mid, prefix, &changes);
        if (!ok) {
            changes.clearRetainingCapacity();
            try changes.append(allocator, .{
                .a_start = prefix,
                .a_end = prefix + a_mid.len,
                .b_start = prefix,
                .b_end = prefix + b_mid.len,
            });
        }
    }

    // Ensure trailing-newline semantics on the final line always round-trip:
    // - Pure deletion at EOF when `b` lacks a trailing newline: include `b`'s
    //   surviving last line so it emits `\ No newline at end of file`.
    // - Pure insertion at EOF when `a` lacks a trailing newline: include `a`'s
    //   last line so it emits `\ No newline at end of file`.
    // - Trailing newline status changed on an untouched final line: append a
    //   change covering the final line.
    if (changes.items().len > 0) {
        const ch_items = changes.items();
        const last = &ch_items[ch_items.len - 1];
        if (!b_has_nl and b_lines.len > 0 and last.b_start == last.b_end and last.b_end == b_lines.len and last.a_start > 0) {
            last.a_start -= 1;
            last.b_start -= 1;
        } else if (!a_has_nl and a_lines.len > 0 and last.a_start == last.a_end and last.a_end == a_lines.len and last.b_start > 0) {
            last.a_start -= 1;
            last.b_start -= 1;
        } else if (a_has_nl != b_has_nl and a_lines.len > 0 and b_lines.len > 0) {
            if (last.a_end < a_lines.len or last.b_end < b_lines.len) {
                try changes.append(allocator, .{
                    .a_start = a_lines.len - 1,
                    .a_end = a_lines.len,
                    .b_start = b_lines.len - 1,
                    .b_end = b_lines.len,
                });
            }
        }
    }

    const change_slice = changes.items();

    // Pre-size output buffer from estimated hunk size to avoid growth reallocs,
    // capping the window term so sparse multi-hunk diffs in huge files don't over-allocate.
    var est_bytes: usize = 10 + a_name.len + b_name.len +
        @min(a_win_end + b_win_end, @as(usize, 64 * 1024)) +
        change_slice.len * 128;
    if (!a_has_nl or !b_has_nl) est_bytes += no_newline_marker.len * 2;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, est_bytes);

    // Header.
    try out.appendSlice(allocator, "--- ");
    try out.appendSlice(allocator, a_name);
    try out.append(allocator, '\n');
    try out.appendSlice(allocator, "+++ ");
    try out.appendSlice(allocator, b_name);
    try out.append(allocator, '\n');

    // Group adjacent changes into unified-diff hunks.
    var i: usize = 0;
    while (i < change_slice.len) {
        const first = i;
        var last = i;
        while (last + 1 < change_slice.len) {
            const gap = change_slice[last + 1].a_start - change_slice[last].a_end;
            if (gap <= 2 * context_lines) {
                last += 1;
            } else {
                break;
            }
        }

        const hunk_a_start = change_slice[first].a_start - @min(change_slice[first].a_start, context_lines);
        const hunk_a_end = @min(a_lines.len, change_slice[last].a_end + context_lines);
        const hunk_b_start = change_slice[first].b_start - @min(change_slice[first].b_start, context_lines);
        const hunk_b_end = @min(b_lines.len, change_slice[last].b_end + context_lines);

        const old_count = hunk_a_end - hunk_a_start;
        const new_count = hunk_b_end - hunk_b_start;
        const old_start_1 = if (old_count == 0) line_offset + hunk_a_start else line_offset + hunk_a_start + 1;
        const new_start_1 = if (new_count == 0) line_offset + hunk_b_start else line_offset + hunk_b_start + 1;

        var hdr_buf: [96]u8 = undefined;
        const hdr = try std.fmt.bufPrint(&hdr_buf, "@@ -{d},{d} +{d},{d} @@\n", .{
            old_start_1,
            old_count,
            new_start_1,
            new_count,
        });
        try out.appendSlice(allocator, hdr);

        // Leading context.
        for (a_lines[hunk_a_start..change_slice[first].a_start]) |line| {
            try appendPrefixedLine(allocator, &out, ' ', line);
        }

        // Changes and inter-change context.
        var ci = first;
        while (ci <= last) : (ci += 1) {
            const ch = change_slice[ci];
            for (a_lines[ch.a_start..ch.a_end]) |line| {
                try appendPrefixedLine(allocator, &out, '-', line);
            }
            if (ch.a_end == a_lines.len and !a_has_nl and ch.a_end > ch.a_start) {
                try out.appendSlice(allocator, no_newline_marker);
            }

            for (b_lines[ch.b_start..ch.b_end]) |line| {
                try appendPrefixedLine(allocator, &out, '+', line);
            }
            if (ch.b_end == b_lines.len and !b_has_nl and ch.b_end > ch.b_start) {
                try out.appendSlice(allocator, no_newline_marker);
            }

            if (ci < last) {
                const next_ch = change_slice[ci + 1];
                for (a_lines[ch.a_end..next_ch.a_start]) |line| {
                    try appendPrefixedLine(allocator, &out, ' ', line);
                }
            }
        }

        // Trailing context.
        const trail_start = change_slice[last].a_end;
        for (a_lines[trail_start..hunk_a_end]) |line| {
            try appendPrefixedLine(allocator, &out, ' ', line);
        }
        if (hunk_a_end == a_lines.len and hunk_a_end > trail_start and !a_has_nl) {
            try out.appendSlice(allocator, no_newline_marker);
        }

        i = last + 1;
    }

    return out.toOwnedSlice(allocator);
}

const PrefixDiff = struct {
    diff_pos: usize,
    nl_count: usize,
};

/// Fused 64B/32B SIMD scan that locates the first differing byte between `a`
/// and `b` while simultaneously counting `'\n'` bytes in `a[0..diff_pos]`.
/// Returns `null` when `a` and `b` are byte-for-byte identical.
fn fusedPrefixDiffAndNewlines(a: []const u8, b: []const u8) ?PrefixDiff {
    const min_len = @min(a.len, b.len);
    const Vec = @Vector(32, u8);
    const nl_vec: Vec = @splat('\n');
    var i: usize = 0;
    var nl_count: usize = 0;

    while (i + 64 <= min_len) : (i += 64) {
        const va0: Vec = a[i..][0..32].*;
        const vb0: Vec = b[i..][0..32].*;
        const va1: Vec = a[i + 32 ..][0..32].*;
        const vb1: Vec = b[i + 32 ..][0..32].*;

        const eq0: u32 = @bitCast(va0 == vb0);
        const eq1: u32 = @bitCast(va1 == vb1);
        if ((eq0 & eq1) != 0xffff_ffff) {
            if (eq0 != 0xffff_ffff) {
                const off: u5 = @intCast(@ctz(~eq0));
                const nl0: u32 = @bitCast(va0 == nl_vec);
                const before_mask: u32 = (@as(u32, 1) << off) - 1;
                return .{ .diff_pos = i + off, .nl_count = nl_count + @popCount(nl0 & before_mask) };
            }
            const nl0: u32 = @bitCast(va0 == nl_vec);
            const off: u5 = @intCast(@ctz(~eq1));
            const nl1: u32 = @bitCast(va1 == nl_vec);
            const before_mask: u32 = (@as(u32, 1) << off) - 1;
            return .{ .diff_pos = i + 32 + off, .nl_count = nl_count + @popCount(nl0) + @popCount(nl1 & before_mask) };
        }

        const m64: u64 = @as(u64, @as(u32, @bitCast(va0 == nl_vec))) |
            (@as(u64, @as(u32, @bitCast(va1 == nl_vec))) << 32);
        nl_count += @popCount(m64);
    }

    if (i + 32 <= min_len) {
        const va0: Vec = a[i..][0..32].*;
        const vb0: Vec = b[i..][0..32].*;
        const eq0: u32 = @bitCast(va0 == vb0);
        if (eq0 != 0xffff_ffff) {
            const off: u5 = @intCast(@ctz(~eq0));
            const nl0: u32 = @bitCast(va0 == nl_vec);
            const before_mask: u32 = (@as(u32, 1) << off) - 1;
            return .{ .diff_pos = i + off, .nl_count = nl_count + @popCount(nl0 & before_mask) };
        }
        const nl0: u32 = @bitCast(va0 == nl_vec);
        nl_count += @popCount(nl0);
        i += 32;
    }

    while (i < min_len) : (i += 1) {
        if (a[i] != b[i]) return .{ .diff_pos = i, .nl_count = nl_count };
        if (a[i] == '\n') nl_count += 1;
    }

    if (a.len == b.len) return null;
    return .{ .diff_pos = min_len, .nl_count = nl_count };
}

fn countNewlinesSimd(bytes: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    const Vec = @Vector(32, u8);
    const nl_vec: Vec = @splat('\n');
    while (i + 64 <= bytes.len) : (i += 64) {
        const v0: Vec = bytes[i..][0..32].*;
        const v1: Vec = bytes[i + 32 ..][0..32].*;
        const m64: u64 = @as(u64, @as(u32, @bitCast(v0 == nl_vec))) |
            (@as(u64, @as(u32, @bitCast(v1 == nl_vec))) << 32);
        count += @popCount(m64);
    }
    if (i + 32 <= bytes.len) {
        const v0: Vec = bytes[i..][0..32].*;
        const mask: u32 = @bitCast(v0 == nl_vec);
        count += @popCount(mask);
        i += 32;
    }
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] == '\n') count += 1;
    }
    return count;
}

fn commonSuffixLen(a: []const u8, b: []const u8) usize {
    const max_len = @min(a.len, b.len);
    const Vec = @Vector(32, u8);
    var suf: usize = 0;

    while (suf + 64 <= max_len) : (suf += 64) {
        const va0: Vec = a[a.len - suf - 32 ..][0..32].*;
        const vb0: Vec = b[b.len - suf - 32 ..][0..32].*;
        const va1: Vec = a[a.len - suf - 64 ..][0..32].*;
        const vb1: Vec = b[b.len - suf - 64 ..][0..32].*;
        const eq0: u32 = @bitCast(va0 == vb0);
        const eq1: u32 = @bitCast(va1 == vb1);
        if ((eq0 & eq1) != 0xffff_ffff) {
            if (eq0 != 0xffff_ffff) return suf + @clz(~eq0);
            return suf + 32 + @clz(~eq1);
        }
    }

    if (suf + 32 <= max_len) {
        const va0: Vec = a[a.len - suf - 32 ..][0..32].*;
        const vb0: Vec = b[b.len - suf - 32 ..][0..32].*;
        const eq0: u32 = @bitCast(va0 == vb0);
        if (eq0 != 0xffff_ffff) return suf + @clz(~eq0);
        suf += 32;
    }

    while (suf < max_len and a[a.len - 1 - suf] == b[b.len - 1 - suf]) {
        suf += 1;
    }
    return suf;
}

inline fn nthSetBit32(mask: u32, n_1based: usize) usize {
    var bits = mask;
    var k = n_1based - 1;
    while (k > 0) : (k -= 1) {
        bits &= bits - 1;
    }
    return @ctz(bits);
}

fn advanceLines(text: []const u8, start: usize, n_lines: usize) usize {
    if (n_lines == 0 or start >= text.len) return start;
    const Vec = @Vector(32, u8);
    const nl_vec: Vec = @splat('\n');
    var i = start;
    var rem = n_lines;

    while (i + 32 <= text.len) : (i += 32) {
        const chunk: Vec = text[i..][0..32].*;
        const mask: u32 = @bitCast(chunk == nl_vec);
        const c: usize = @popCount(mask);
        if (c >= rem) {
            return i + nthSetBit32(mask, rem) + 1;
        }
        rem -= c;
    }

    while (i < text.len) : (i += 1) {
        if (text[i] == '\n') {
            rem -= 1;
            if (rem == 0) return i + 1;
        }
    }
    return text.len;
}

const Change = struct {
    a_start: usize,
    a_end: usize,
    b_start: usize,
    b_end: usize,
};

const ChangeList = struct {
    stack: [32]Change = undefined,
    len: usize = 0,
    use_heap: bool = false,
    heap: std.ArrayList(Change) = .empty,

    fn deinit(self: *ChangeList, allocator: std.mem.Allocator) void {
        if (self.use_heap) self.heap.deinit(allocator);
    }

    inline fn items(self: *ChangeList) []Change {
        return if (self.use_heap) self.heap.items else self.stack[0..self.len];
    }

    fn append(self: *ChangeList, allocator: std.mem.Allocator, ch: Change) !void {
        if (!self.use_heap) {
            if (self.len < self.stack.len) {
                self.stack[self.len] = ch;
                self.len += 1;
                return;
            }
            try self.heap.ensureTotalCapacity(allocator, self.stack.len * 2);
            self.heap.appendSliceAssumeCapacity(&self.stack);
            self.use_heap = true;
        }
        try self.heap.append(allocator, ch);
    }

    fn clearRetainingCapacity(self: *ChangeList) void {
        if (self.use_heap) {
            self.heap.clearRetainingCapacity();
        } else {
            self.len = 0;
        }
    }
};

const EditStep = struct {
    is_insert: bool,
    a_pos: usize,
    b_pos: usize,
};

fn computeMyersChanges(
    allocator: std.mem.Allocator,
    a_mid: []const []const u8,
    b_mid: []const []const u8,
    prefix: usize,
    changes: *ChangeList,
) !bool {
    const n = a_mid.len;
    const m = b_mid.len;
    const max_d = @min(n + m, max_myers_d);

    // Skip Wyhash for small edit windows where direct slice/len comparison is faster.
    const use_hashes = (n * m > 64);

    var a_hash_stack: [stack_window_limit]u64 = undefined;
    var a_hashes_heap: ?[]u64 = null;
    defer if (a_hashes_heap) |h| allocator.free(h);

    var b_hash_stack: [stack_window_limit]u64 = undefined;
    var b_hashes_heap: ?[]u64 = null;
    defer if (b_hashes_heap) |h| allocator.free(h);

    var a_hashes: []u64 = &.{};
    var b_hashes: []u64 = &.{};
    if (use_hashes) {
        if (n <= stack_window_limit) {
            a_hashes = a_hash_stack[0..n];
        } else {
            const h = try allocator.alloc(u64, n);
            a_hashes_heap = h;
            a_hashes = h;
        }
        for (a_mid, 0..) |line, idx| {
            a_hashes[idx] = hashLine(line);
        }

        if (m <= stack_window_limit) {
            b_hashes = b_hash_stack[0..m];
        } else {
            const h = try allocator.alloc(u64, m);
            b_hashes_heap = h;
            b_hashes = h;
        }
        for (b_mid, 0..) |line, idx| {
            b_hashes[idx] = hashLine(line);
        }
    }

    const offset: isize = @intCast(max_d + 1);
    const v_len = 2 * max_d + 3;
    var v_stack: [2 * stack_window_limit + 3]i32 = undefined;
    var v_heap: ?[]i32 = null;
    defer if (v_heap) |vh| allocator.free(vh);

    const v: []i32 = if (v_len <= v_stack.len) v_stack[0..v_len] else blk: {
        const vh = try allocator.alloc(i32, v_len);
        v_heap = vh;
        break :blk vh;
    };
    @memset(v, 0);

    // Stack-backed trace covers up to d <= stack_window_limit without heap allocation.
    const trace_stack_cap = (stack_window_limit + 1) * (stack_window_limit + 2) / 2;
    var trace_stack: [trace_stack_cap]i32 = undefined;
    var trace_len: usize = 0;
    var trace_use_heap = false;
    var trace_heap: std.ArrayList(i32) = .empty;
    defer if (trace_use_heap) trace_heap.deinit(allocator);

    var found_d: ?usize = null;
    const n_i32: i32 = @intCast(n);
    const m_i32: i32 = @intCast(m);

    var d: usize = 0;
    while (d <= max_d) : (d += 1) {
        const d_i: isize = @intCast(d);
        var k: isize = -d_i;
        while (k <= d_i) : (k += 2) {
            const idx: usize = @intCast(offset + k);
            var x: i32 = undefined;
            if (d == 0) {
                x = 0;
            } else if (k == -d_i or (k != d_i and v[idx - 1] < v[idx + 1])) {
                x = v[idx + 1];
            } else {
                x = v[idx - 1] + 1;
            }
            var y: i32 = x - @as(i32, @intCast(k));

            if (use_hashes) {
                while (x < n_i32 and y < m_i32) {
                    const ux: usize = @intCast(x);
                    const uy: usize = @intCast(y);
                    if (a_hashes[ux] == b_hashes[uy] and std.mem.eql(u8, a_mid[ux], b_mid[uy])) {
                        x += 1;
                        y += 1;
                    } else {
                        break;
                    }
                }
            } else {
                while (x < n_i32 and y < m_i32) {
                    const ux: usize = @intCast(x);
                    const uy: usize = @intCast(y);
                    if (std.mem.eql(u8, a_mid[ux], b_mid[uy])) {
                        x += 1;
                        y += 1;
                    } else {
                        break;
                    }
                }
            }

            v[idx] = x;

            if (x >= n_i32 and y >= m_i32) {
                found_d = d;
                break;
            }
        }

        // Snapshot the d+1 active diagonals for this step: k = -d, -d+2, ..., +d.
        const need = d + 1;
        if (!trace_use_heap and trace_len + need <= trace_stack.len) {
            var sk: isize = -d_i;
            while (sk <= d_i) : (sk += 2) {
                const idx: usize = @intCast(offset + sk);
                trace_stack[trace_len] = v[idx];
                trace_len += 1;
            }
        } else {
            if (!trace_use_heap) {
                try trace_heap.ensureTotalCapacity(allocator, @max(trace_len + need, trace_stack.len * 2));
                trace_heap.appendSliceAssumeCapacity(trace_stack[0..trace_len]);
                trace_use_heap = true;
            }
            try trace_heap.ensureUnusedCapacity(allocator, need);
            var sk: isize = -d_i;
            while (sk <= d_i) : (sk += 2) {
                const idx: usize = @intCast(offset + sk);
                trace_heap.appendAssumeCapacity(v[idx]);
            }
        }

        if (found_d != null) break;
    }

    const final_d = found_d orelse return false;
    if (final_d == 0) return true;

    const trace_slice: []const i32 = if (trace_use_heap) trace_heap.items else trace_stack[0..trace_len];

    // Backtrack from (n, m) to (0, 0) to recover the shortest edit script.
    var steps_stack: [stack_window_limit]EditStep = undefined;
    var steps_heap: ?[]EditStep = null;
    defer if (steps_heap) |sh| allocator.free(sh);

    const steps: []EditStep = if (final_d <= steps_stack.len) steps_stack[0..final_d] else blk: {
        const sh = try allocator.alloc(EditStep, final_d);
        steps_heap = sh;
        break :blk sh;
    };

    var x: i32 = n_i32;
    var y: i32 = m_i32;
    var step_idx: usize = final_d;

    var bd: usize = final_d;
    while (bd > 0) : (bd -= 1) {
        const bd_i: isize = @intCast(bd);
        const k: isize = @as(isize, x) - @as(isize, y);
        const prev_d = bd - 1;
        const prev_base = prev_d * (prev_d + 1) / 2;

        const prev_k: isize = if (k == -bd_i or (k != bd_i and
            traceLookup(trace_slice, prev_base, prev_d, k - 1) < traceLookup(trace_slice, prev_base, prev_d, k + 1)))
            k + 1
        else
            k - 1;

        const prev_x = traceLookup(trace_slice, prev_base, prev_d, prev_k);
        const prev_y = prev_x - @as(i32, @intCast(prev_k));

        while (x > prev_x and y > prev_y) {
            x -= 1;
            y -= 1;
        }

        step_idx -= 1;
        if (x == prev_x) {
            steps[step_idx] = .{
                .is_insert = true,
                .a_pos = @intCast(prev_x),
                .b_pos = @intCast(prev_y),
            };
        } else {
            steps[step_idx] = .{
                .is_insert = false,
                .a_pos = @intCast(prev_x),
                .b_pos = @intCast(prev_y),
            };
        }

        x = prev_x;
        y = prev_y;
    }

    // Coalesce contiguous edits into Change blocks in full-file coordinates.
    for (steps) |st| {
        const a_p = prefix + st.a_pos;
        const b_p = prefix + st.b_pos;
        const ch_items = changes.items();
        if (ch_items.len > 0) {
            const cur = &ch_items[ch_items.len - 1];
            if (cur.a_end == a_p and cur.b_end == b_p) {
                if (st.is_insert) {
                    cur.b_end += 1;
                } else {
                    cur.a_end += 1;
                }
                continue;
            }
        }
        try changes.append(allocator, .{
            .a_start = a_p,
            .a_end = if (st.is_insert) a_p else a_p + 1,
            .b_start = b_p,
            .b_end = if (st.is_insert) b_p + 1 else b_p,
        });
    }

    return true;
}

inline fn traceLookup(trace: []const i32, base: usize, d: usize, k: isize) i32 {
    const d_i: isize = std.math.cast(isize, d) orelse return 0;
    const slot: usize = @intCast(@divExact(k + d_i, 2));
    return trace[base + slot];
}

inline fn hashLine(line: []const u8) u64 {
    return std.hash.Wyhash.hash(0, line);
}

fn appendPrefixedLine(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    tag: u8,
    line: []const u8,
) !void {
    try out.ensureUnusedCapacity(allocator, line.len + 2);
    out.appendAssumeCapacity(tag);
    out.appendSliceAssumeCapacity(line);
    out.appendAssumeCapacity('\n');
}

const SplitResult = struct {
    lines: [][]const u8,
    has_trailing_nl: bool,
};

const StackSplitResult = struct {
    lines: [][]const u8,
    has_trailing_nl: bool,
    heap_allocated: bool,

    fn deinit(self: StackSplitResult, allocator: std.mem.Allocator) void {
        if (self.heap_allocated) allocator.free(self.lines);
    }
};

/// Fills `lines[start_idx..]` with line slices from `content[start_pos..]`
/// using 32-byte SIMD newline bitmask extraction.
fn fillSplitLines(content: []const u8, start_pos: usize, lines: [][]const u8, start_idx: usize) void {
    const Vec = @Vector(32, u8);
    const nl_vec: Vec = @splat('\n');
    var idx = start_idx;
    var line_start = start_pos;
    var i = start_pos;

    while (i + 32 <= content.len) : (i += 32) {
        const chunk: Vec = content[i..][0..32].*;
        var mask: u32 = @bitCast(chunk == nl_vec);
        while (mask != 0) {
            const bit: usize = @ctz(mask);
            mask &= mask - 1;
            const nl_pos = i + bit;
            lines[idx] = content[line_start..nl_pos];
            idx += 1;
            line_start = nl_pos + 1;
        }
    }

    while (i < content.len) : (i += 1) {
        if (content[i] == '\n') {
            lines[idx] = content[line_start..i];
            idx += 1;
            line_start = i + 1;
        }
    }

    lines[idx] = content[line_start..content.len];
}

/// Splits `text` into line slices in a single 32B SIMD pass into `stack_buf`,
/// spilling to a heap allocation only when the line count exceeds `stack_buf.len`.
fn splitLinesInto(
    allocator: std.mem.Allocator,
    text: []const u8,
    stack_buf: *[stack_window_limit][]const u8,
) !StackSplitResult {
    if (text.len == 0) {
        return .{
            .lines = stack_buf[0..0],
            .has_trailing_nl = false,
            .heap_allocated = false,
        };
    }

    const has_trailing_nl = text[text.len - 1] == '\n';
    const content = if (has_trailing_nl) text[0 .. text.len - 1] else text;

    const Vec = @Vector(32, u8);
    const nl_vec: Vec = @splat('\n');
    var idx: usize = 0;
    var line_start: usize = 0;
    var i: usize = 0;

    while (i + 32 <= content.len) : (i += 32) {
        const chunk: Vec = content[i..][0..32].*;
        var mask: u32 = @bitCast(chunk == nl_vec);
        while (mask != 0) {
            const bit: usize = @ctz(mask);
            mask &= mask - 1;
            const nl_pos = i + bit;
            if (idx == stack_buf.len) {
                const rem_nl = countNewlinesSimd(content[nl_pos + 1 ..]);
                const total = idx + 1 + rem_nl + 1;
                const lines = try allocator.alloc([]const u8, total);
                @memcpy(lines[0..idx], stack_buf[0..idx]);
                lines[idx] = content[line_start..nl_pos];
                fillSplitLines(content, nl_pos + 1, lines, idx + 1);
                return .{ .lines = lines, .has_trailing_nl = has_trailing_nl, .heap_allocated = true };
            }
            stack_buf[idx] = content[line_start..nl_pos];
            idx += 1;
            line_start = nl_pos + 1;
        }
    }

    while (i < content.len) : (i += 1) {
        if (content[i] == '\n') {
            if (idx == stack_buf.len) {
                const rem_nl = countNewlinesSimd(content[i + 1 ..]);
                const total = idx + 1 + rem_nl + 1;
                const lines = try allocator.alloc([]const u8, total);
                @memcpy(lines[0..idx], stack_buf[0..idx]);
                lines[idx] = content[line_start..i];
                fillSplitLines(content, i + 1, lines, idx + 1);
                return .{ .lines = lines, .has_trailing_nl = has_trailing_nl, .heap_allocated = true };
            }
            stack_buf[idx] = content[line_start..i];
            idx += 1;
            line_start = i + 1;
        }
    }

    if (idx == stack_buf.len) {
        const lines = try allocator.alloc([]const u8, idx + 1);
        @memcpy(lines[0..idx], stack_buf[0..idx]);
        lines[idx] = content[line_start..content.len];
        return .{ .lines = lines, .has_trailing_nl = has_trailing_nl, .heap_allocated = true };
    }

    stack_buf[idx] = content[line_start..content.len];
    idx += 1;
    return .{
        .lines = stack_buf[0..idx],
        .has_trailing_nl = has_trailing_nl,
        .heap_allocated = false,
    };
}

fn splitLines(allocator: std.mem.Allocator, text: []const u8) !SplitResult {
    if (text.len == 0) {
        return .{
            .lines = try allocator.alloc([]const u8, 0),
            .has_trailing_nl = false,
        };
    }

    const has_trailing_nl = text[text.len - 1] == '\n';
    const content = if (has_trailing_nl) text[0 .. text.len - 1] else text;
    const count = countNewlinesSimd(content) + 1;

    const lines = try allocator.alloc([]const u8, count);
    fillSplitLines(content, 0, lines, 0);

    return .{
        .lines = lines,
        .has_trailing_nl = has_trailing_nl,
    };
}

// ============================================================================
// Unit Tests
// ============================================================================

/// Minimal self-contained unified-diff applier used only by unit tests so
/// `src/diff.zig` stays a strict leaf module with zero sibling imports.
fn testApplyUnifiedDiff(allocator: std.mem.Allocator, original: []const u8, diff_text: []const u8) ![]u8 {
    if (diff_text.len == 0) return allocator.dupe(u8, original);

    const orig_split = try splitLines(allocator, original);
    defer allocator.free(orig_split.lines);
    const orig_lines = orig_split.lines;

    var out_lines: std.ArrayList([]const u8) = .empty;
    defer out_lines.deinit(allocator);

    var pos: usize = 0;
    var cursor: usize = 0;
    var saw_header = false;
    var last_hunk_no_nl = false;

    while (pos < diff_text.len) {
        const le = std.mem.indexOfScalarPos(u8, diff_text, pos, '\n') orelse diff_text.len;
        const next = if (le < diff_text.len) le + 1 else diff_text.len;
        const line = diff_text[pos..le];
        pos = next;

        if (!saw_header) {
            if (std.mem.startsWith(u8, line, "+++ ")) saw_header = true;
            continue;
        }

        if (!std.mem.startsWith(u8, line, "@@ -")) return error.InvalidTestDiff;
        const rest = line["@@ -".len..];
        const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.InvalidTestDiff;
        const old_spec = rest[0..sp];
        const comma = std.mem.indexOfScalar(u8, old_spec, ',') orelse return error.InvalidTestDiff;
        const old_start = try std.fmt.parseInt(usize, old_spec[0..comma], 10);
        const old_count = try std.fmt.parseInt(usize, old_spec[comma + 1 ..], 10);

        const plus_rest = rest[sp + 1 ..];
        const sp2 = std.mem.indexOfScalar(u8, plus_rest, ' ') orelse return error.InvalidTestDiff;
        const new_spec = plus_rest[1..sp2];
        const comma2 = std.mem.indexOfScalar(u8, new_spec, ',') orelse return error.InvalidTestDiff;
        const new_count = try std.fmt.parseInt(usize, new_spec[comma2 + 1 ..], 10);

        const start_idx = if (old_count == 0) old_start else old_start - 1;
        try out_lines.appendSlice(allocator, orig_lines[cursor..start_idx]);

        var old_seen: usize = 0;
        var new_seen: usize = 0;
        var last_tag: u8 = 0;
        last_hunk_no_nl = false;

        while (pos < diff_text.len and (old_seen < old_count or new_seen < new_count)) {
            const ble = std.mem.indexOfScalarPos(u8, diff_text, pos, '\n') orelse diff_text.len;
            const bnext = if (ble < diff_text.len) ble + 1 else diff_text.len;
            const bl = diff_text[pos..ble];
            pos = bnext;

            switch (bl[0]) {
                ' ' => {
                    try std.testing.expectEqualStrings(orig_lines[start_idx + old_seen], bl[1..]);
                    try out_lines.append(allocator, bl[1..]);
                    old_seen += 1;
                    new_seen += 1;
                    last_tag = ' ';
                    last_hunk_no_nl = false;
                },
                '-' => {
                    try std.testing.expectEqualStrings(orig_lines[start_idx + old_seen], bl[1..]);
                    old_seen += 1;
                    last_tag = '-';
                },
                '+' => {
                    try out_lines.append(allocator, bl[1..]);
                    new_seen += 1;
                    last_tag = '+';
                    last_hunk_no_nl = false;
                },
                '\\' => {
                    if (last_tag == '+' or last_tag == ' ') last_hunk_no_nl = true;
                },
                else => return error.InvalidTestDiff,
            }
        }
        while (pos < diff_text.len and diff_text[pos] == '\\') {
            const ble = std.mem.indexOfScalarPos(u8, diff_text, pos, '\n') orelse diff_text.len;
            pos = if (ble < diff_text.len) ble + 1 else diff_text.len;
            if (last_tag == '+' or last_tag == ' ') last_hunk_no_nl = true;
        }

        try std.testing.expectEqual(old_count, old_seen);
        try std.testing.expectEqual(new_count, new_seen);
        cursor = start_idx + old_count;
    }

    const copied_tail = cursor < orig_lines.len;
    if (copied_tail) {
        try out_lines.appendSlice(allocator, orig_lines[cursor..]);
    }

    if (out_lines.items.len == 0) return allocator.alloc(u8, 0);

    const out_has_nl = if (copied_tail) orig_split.has_trailing_nl else !last_hunk_no_nl;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (out_lines.items, 0..) |l, idx| {
        try out.appendSlice(allocator, l);
        if (idx + 1 < out_lines.items.len or out_has_nl) {
            try out.append(allocator, '\n');
        }
    }
    return out.toOwnedSlice(allocator);
}

test "identical inputs return empty diff" {
    const gpa = std.testing.allocator;
    const text = "alpha\nbeta\ngamma\n";
    const diff = try unifiedDiff(gpa, "a/f.txt", "b/f.txt", text, text, 3);
    defer gpa.free(diff);
    try std.testing.expectEqual(@as(usize, 0), diff.len);
}

test "single-line change" {
    const gpa = std.testing.allocator;
    const a = "one\ntwo\nthree\n";
    const b = "one\nTWO\nthree\n";
    const diff = try unifiedDiff(gpa, "a/f.txt", "b/f.txt", a, b, 3);
    defer gpa.free(diff);

    const expected =
        \\--- a/f.txt
        \\+++ b/f.txt
        \\@@ -1,3 +1,3 @@
        \\ one
        \\-two
        \\+TWO
        \\ three
        \\
    ;
    try std.testing.expectEqualStrings(expected, diff);

    const applied = try testApplyUnifiedDiff(gpa, a, diff);
    defer gpa.free(applied);
    try std.testing.expectEqualStrings(b, applied);
}

test "insertions and deletions" {
    const gpa = std.testing.allocator;
    const a = "a\nb\nc\nd\n";
    const b = "a\nb\nx\ny\nd\n";
    const diff = try unifiedDiff(gpa, "a/f.txt", "b/f.txt", a, b, 1);
    defer gpa.free(diff);

    const applied = try testApplyUnifiedDiff(gpa, a, diff);
    defer gpa.free(applied);
    try std.testing.expectEqualStrings(b, applied);

    // Pure insertion from empty file.
    const diff_new = try unifiedDiff(gpa, "/dev/null", "b/new.txt", "", "hello\nworld\n", 3);
    defer gpa.free(diff_new);
    try std.testing.expect(std.mem.indexOf(u8, diff_new, "@@ -0,0 +1,2 @@\n") != null);
    const applied_new = try testApplyUnifiedDiff(gpa, "", diff_new);
    defer gpa.free(applied_new);
    try std.testing.expectEqualStrings("hello\nworld\n", applied_new);

    // Pure deletion to empty file.
    const diff_del = try unifiedDiff(gpa, "a/old.txt", "/dev/null", "hello\nworld\n", "", 3);
    defer gpa.free(diff_del);
    try std.testing.expect(std.mem.indexOf(u8, diff_del, "@@ -1,2 +0,0 @@\n") != null);
    const applied_del = try testApplyUnifiedDiff(gpa, "hello\nworld\n", diff_del);
    defer gpa.free(applied_del);
    try std.testing.expectEqualStrings("", applied_del);
}

test "multi-hunk separation" {
    const gpa = std.testing.allocator;
    const a =
        \\l1
        \\l2
        \\l3
        \\l4
        \\l5
        \\l6
        \\l7
        \\l8
        \\l9
        \\l10
        \\l11
        \\l12
        \\
    ;
    const b =
        \\l1
        \\L2
        \\l3
        \\l4
        \\l5
        \\l6
        \\l7
        \\l8
        \\l9
        \\l10
        \\L11
        \\l12
        \\
    ;
    const diff = try unifiedDiff(gpa, "a/m.txt", "b/m.txt", a, b, 2);
    defer gpa.free(diff);

    // Count hunk headers — should produce 2 distinct hunks.
    var hunk_count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, diff, pos, "@@ ")) |idx| {
        hunk_count += 1;
        pos = idx + 3;
    }
    try std.testing.expectEqual(@as(usize, 2), hunk_count);

    const applied = try testApplyUnifiedDiff(gpa, a, diff);
    defer gpa.free(applied);
    try std.testing.expectEqualStrings(b, applied);
}

test "round-trip trailing newline edge cases" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { a: []const u8, b: []const u8 }{
        .{ .a = "alpha\nbeta\n", .b = "alpha\nbeta" },
        .{ .a = "alpha\nbeta", .b = "alpha\nbeta\n" },
        .{ .a = "a\nb\nc\nd\ne\n", .b = "A\nb\nc\nd\ne" },
        .{ .a = "", .b = "no_newline" },
        .{ .a = "no_newline", .b = "" },
    };

    for (cases) |c| {
        const diff = try unifiedDiff(gpa, "a/t.txt", "b/t.txt", c.a, c.b, 1);
        defer gpa.free(diff);
        const applied = try testApplyUnifiedDiff(gpa, c.a, diff);
        defer gpa.free(applied);
        try std.testing.expectEqualStrings(c.b, applied);
    }
}

test "SIMD prefix/suffix boundaries and heap-spill large edit window round-trip" {
    const gpa = std.testing.allocator;

    // 1. Large prefix/suffix (> 128B) with single-byte edits at varied alignments.
    var a_list: std.ArrayList(u8) = .empty;
    defer a_list.deinit(gpa);
    for (0..80) |i| {
        var buf: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "line_{d:0>3}_0123456789abcdef\n", .{i});
        try a_list.appendSlice(gpa, line);
    }
    const a_base = a_list.items;
    const b_buf = try gpa.dupe(u8, a_base);
    defer gpa.free(b_buf);

    // Mutate bytes at offsets spanning 32B/64B vector boundaries.
    const edit_positions = [_]usize{ 0, 31, 32, 63, 64, 512, a_base.len - 65, a_base.len - 33, a_base.len - 2 };
    for (edit_positions) |pos| {
        const orig = b_buf[pos];
        if (orig == '\n') continue;
        b_buf[pos] = if (orig == 'X') 'Y' else 'X';
        defer b_buf[pos] = orig;

        const diff = try unifiedDiff(gpa, "a/s.txt", "b/s.txt", a_base, b_buf, 3);
        defer gpa.free(diff);
        const applied = try testApplyUnifiedDiff(gpa, a_base, diff);
        defer gpa.free(applied);
        try std.testing.expectEqualStrings(b_buf, applied);
    }

    // 2. Large edit window (> 64 lines, > 32 distinct changes) exercising heap spills
    // for splitLinesInto, a_hashes/b_hashes, v, trace, steps, and ChangeList.
    var big_a: std.ArrayList(u8) = .empty;
    defer big_a.deinit(gpa);
    var big_b: std.ArrayList(u8) = .empty;
    defer big_b.deinit(gpa);
    for (0..120) |i| {
        var buf: [64]u8 = undefined;
        const la = try std.fmt.bufPrint(&buf, "row_{d:0>3}_orig\n", .{i});
        try big_a.appendSlice(gpa, la);
        if (i >= 10 and i < 110 and (i % 2 == 0)) {
            const lb = try std.fmt.bufPrint(&buf, "row_{d:0>3}_MODIFIED\n", .{i});
            try big_b.appendSlice(gpa, lb);
        } else {
            try big_b.appendSlice(gpa, la);
        }
    }

    const big_diff = try unifiedDiff(gpa, "a/big.txt", "b/big.txt", big_a.items, big_b.items, 1);
    defer gpa.free(big_diff);
    const big_applied = try testApplyUnifiedDiff(gpa, big_a.items, big_diff);
    defer gpa.free(big_applied);
    try std.testing.expectEqualStrings(big_b.items, big_applied);
}
