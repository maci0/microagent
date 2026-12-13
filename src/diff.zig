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
    const diff_pos = std.mem.indexOfDiff(u8, a_text, b_text) orelse {
        return allocator.alloc(u8, 0);
    };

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
        win_start = if (std.mem.lastIndexOfScalar(u8, a_text[0..prev], '\n')) |nl| nl + 1 else 0;
    }
    const line_offset = countNewlinesSimd(a_text[0..win_start]);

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

    const a_split = try splitLines(allocator, a_rem[0..a_win_end]);
    defer allocator.free(a_split.lines);
    const b_split = try splitLines(allocator, b_rem[0..b_win_end]);
    defer allocator.free(b_split.lines);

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

    var changes: std.ArrayList(Change) = .empty;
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
    if (changes.items.len > 0) {
        const last = &changes.items[changes.items.len - 1];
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

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    // Header.
    try out.appendSlice(allocator, "--- ");
    try out.appendSlice(allocator, a_name);
    try out.append(allocator, '\n');
    try out.appendSlice(allocator, "+++ ");
    try out.appendSlice(allocator, b_name);
    try out.append(allocator, '\n');

    // Group adjacent changes into unified-diff hunks.
    var i: usize = 0;
    while (i < changes.items.len) {
        const first = i;
        var last = i;
        while (last + 1 < changes.items.len) {
            const gap = changes.items[last + 1].a_start - changes.items[last].a_end;
            if (gap <= 2 * context_lines) {
                last += 1;
            } else {
                break;
            }
        }

        const hunk_a_start = changes.items[first].a_start - @min(changes.items[first].a_start, context_lines);
        const hunk_a_end = @min(a_lines.len, changes.items[last].a_end + context_lines);
        const hunk_b_start = changes.items[first].b_start - @min(changes.items[first].b_start, context_lines);
        const hunk_b_end = @min(b_lines.len, changes.items[last].b_end + context_lines);

        const old_count = hunk_a_end - hunk_a_start;
        const new_count = hunk_b_end - hunk_b_start;
        const old_start_1 = if (old_count == 0) line_offset + hunk_a_start else line_offset + hunk_a_start + 1;
        const new_start_1 = if (new_count == 0) line_offset + hunk_b_start else line_offset + hunk_b_start + 1;

        var hdr_buf: [96]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "@@ -{d},{d} +{d},{d} @@\n", .{
            old_start_1,
            old_count,
            new_start_1,
            new_count,
        }) catch unreachable;
        try out.appendSlice(allocator, hdr);

        // Leading context.
        for (a_lines[hunk_a_start..changes.items[first].a_start]) |line| {
            try appendPrefixedLine(allocator, &out, ' ', line);
        }

        // Changes and inter-change context.
        var ci = first;
        while (ci <= last) : (ci += 1) {
            const ch = changes.items[ci];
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
                const next_ch = changes.items[ci + 1];
                for (a_lines[ch.a_end..next_ch.a_start]) |line| {
                    try appendPrefixedLine(allocator, &out, ' ', line);
                }
            }
        }

        // Trailing context.
        const trail_start = changes.items[last].a_end;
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

fn countNewlinesSimd(bytes: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    const Vec = @Vector(16, u8);
    const nl_vec: Vec = @splat('\n');
    while (i + 16 <= bytes.len) : (i += 16) {
        const chunk: Vec = bytes[i..][0..16].*;
        const mask: u16 = @bitCast(chunk == nl_vec);
        count += @popCount(mask);
    }
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] == '\n') count += 1;
    }
    return count;
}

fn commonSuffixLen(a: []const u8, b: []const u8) usize {
    const max_len = @min(a.len, b.len);
    var suf: usize = 0;
    while (suf + 16 <= max_len) {
        const va: @Vector(16, u8) = a[a.len - suf - 16 ..][0..16].*;
        const vb: @Vector(16, u8) = b[b.len - suf - 16 ..][0..16].*;
        const eq_mask: u16 = @bitCast(va == vb);
        if (eq_mask != 0xffff) break;
        suf += 16;
    }
    while (suf < max_len and a[a.len - 1 - suf] == b[b.len - 1 - suf]) {
        suf += 1;
    }
    return suf;
}

fn advanceLines(text: []const u8, start: usize, n_lines: usize) usize {
    var pos = start;
    var rem = n_lines;
    while (rem > 0 and pos < text.len) : (rem -= 1) {
        if (std.mem.indexOfScalarPos(u8, text, pos, '\n')) |nl| {
            pos = nl + 1;
        } else {
            return text.len;
        }
    }
    return pos;
}

const Change = struct {
    a_start: usize,
    a_end: usize,
    b_start: usize,
    b_end: usize,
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
    changes: *std.ArrayList(Change),
) !bool {
    const n = a_mid.len;
    const m = b_mid.len;
    const max_d = @min(n + m, max_myers_d);

    // Pre-hash lines so inner snake comparisons reject mismatches in 1 compare.
    const a_hashes = try allocator.alloc(u64, n);
    defer allocator.free(a_hashes);
    for (a_mid, 0..) |line, idx| {
        a_hashes[idx] = hashLine(line);
    }
    const b_hashes = try allocator.alloc(u64, m);
    defer allocator.free(b_hashes);
    for (b_mid, 0..) |line, idx| {
        b_hashes[idx] = hashLine(line);
    }

    const offset: isize = @intCast(max_d + 1);
    const v = try allocator.alloc(i32, 2 * max_d + 3);
    defer allocator.free(v);
    @memset(v, 0);

    var trace: std.ArrayList(i32) = .empty;
    defer trace.deinit(allocator);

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

            v[idx] = x;

            if (x >= n_i32 and y >= m_i32) {
                found_d = d;
                break;
            }
        }

        // Snapshot the d+1 active diagonals for this step: k = -d, -d+2, ..., +d.
        try trace.ensureUnusedCapacity(allocator, d + 1);
        var sk: isize = -d_i;
        while (sk <= d_i) : (sk += 2) {
            const idx: usize = @intCast(offset + sk);
            trace.appendAssumeCapacity(v[idx]);
        }

        if (found_d != null) break;
    }

    const final_d = found_d orelse return false;
    if (final_d == 0) return true;

    // Backtrack from (n, m) to (0, 0) to recover the shortest edit script.
    const steps = try allocator.alloc(EditStep, final_d);
    defer allocator.free(steps);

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
            traceLookup(trace.items, prev_base, prev_d, k - 1) < traceLookup(trace.items, prev_base, prev_d, k + 1)))
            k + 1
        else
            k - 1;

        const prev_x = traceLookup(trace.items, prev_base, prev_d, prev_k);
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
        if (changes.items.len > 0) {
            const cur = &changes.items[changes.items.len - 1];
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
    const d_i: isize = @intCast(d);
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

fn splitLines(allocator: std.mem.Allocator, text: []const u8) !SplitResult {
    if (text.len == 0) {
        return .{
            .lines = try allocator.alloc([]const u8, 0),
            .has_trailing_nl = false,
        };
    }

    const has_trailing_nl = text[text.len - 1] == '\n';
    const content = if (has_trailing_nl) text[0 .. text.len - 1] else text;

    var count: usize = 1;
    for (content) |b| {
        if (b == '\n') count += 1;
    }

    const lines = try allocator.alloc([]const u8, count);
    var idx: usize = 0;
    var pos: usize = 0;
    while (pos <= content.len) {
        const nl = std.mem.indexOfScalarPos(u8, content, pos, '\n') orelse content.len;
        lines[idx] = content[pos..nl];
        idx += 1;
        if (nl == content.len) break;
        pos = nl + 1;
    }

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
