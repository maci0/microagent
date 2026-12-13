//! Unified-diff parser and in-memory patch applier.
//!
//! Pure leaf module (imports only `std`) so callers such as `src/tool.zig` can
//! parse multi-file unified diffs and apply/verify every file purely in memory
//! before touching disk.

const std = @import("std");

/// A single unified-diff hunk referencing a zero-copy slice of the input diff.
pub const Hunk = struct {
    old_start: usize,
    old_count: usize,
    new_start: usize,
    new_count: usize,
    lines: []const u8,
};

/// A parsed per-file patch containing zero-copy path slices and an owned slice
/// of hunks.
pub const FilePatch = struct {
    old_path: []const u8,
    new_path: []const u8,
    is_new: bool,
    is_delete: bool,
    hunks: []const Hunk,
};

pub const ParseError = error{
    InvalidHunkHeader,
    InvalidHunkLine,
    InvalidHunkCount,
    OutOfMemory,
};

pub const ApplyError = error{
    HunkMismatch,
    OutOfMemory,
};

/// Frees a `[]FilePatch` slice returned by `parseUnifiedDiff` along with each
/// file's `hunks` slice.
pub fn freeFilePatches(allocator: std.mem.Allocator, patches: []FilePatch) void {
    for (patches) |p| {
        allocator.free(p.hunks);
    }
    allocator.free(patches);
}

/// Parses a standard unified diff (single-file or multi-file) in a single pass.
///
/// Returned `old_path`, `new_path`, and `Hunk.lines` are zero-copy slices into
/// `diff_text`. Call `freeFilePatches` to release the allocated `FilePatch` and
/// `Hunk` slices.
pub fn parseUnifiedDiff(allocator: std.mem.Allocator, diff_text: []const u8) ParseError![]FilePatch {
    var files: std.ArrayList(FilePatch) = .empty;
    errdefer {
        for (files.items) |p| allocator.free(p.hunks);
        files.deinit(allocator);
    }

    var pos: usize = 0;
    const len = diff_text.len;

    while (pos < len) {
        const line_end = std.mem.indexOfScalarPos(u8, diff_text, pos, '\n') orelse len;
        const next_pos = if (line_end < len) line_end + 1 else len;
        const line = trimCr(diff_text[pos..line_end]);

        if (!std.mem.startsWith(u8, line, "--- ")) {
            pos = next_pos;
            continue;
        }

        // Verify the immediately following line is `+++ `.
        if (next_pos >= len) {
            pos = next_pos;
            continue;
        }
        const plus_end = std.mem.indexOfScalarPos(u8, diff_text, next_pos, '\n') orelse len;
        const after_plus = if (plus_end < len) plus_end + 1 else len;
        const plus_line = trimCr(diff_text[next_pos..plus_end]);
        if (!std.mem.startsWith(u8, plus_line, "+++ ")) {
            pos = next_pos;
            continue;
        }

        const old_raw = extractHeaderPath(line["--- ".len..]);
        const new_raw = extractHeaderPath(plus_line["+++ ".len..]);
        const is_new = std.mem.eql(u8, old_raw, "/dev/null");
        const is_delete = std.mem.eql(u8, new_raw, "/dev/null");
        const old_path = if (is_new) old_raw else stripPrefix(old_raw, "a/");
        const new_path = if (is_delete) new_raw else stripPrefix(new_raw, "b/");

        pos = after_plus;

        var hunks: std.ArrayList(Hunk) = .empty;
        errdefer hunks.deinit(allocator);

        while (pos < len) {
            const h_end = std.mem.indexOfScalarPos(u8, diff_text, pos, '\n') orelse len;
            const h_next = if (h_end < len) h_end + 1 else len;
            const h_line = trimCr(diff_text[pos..h_end]);

            if (!std.mem.startsWith(u8, h_line, "@@ ")) {
                break;
            }

            const hdr = try parseHunkHeader(h_line);
            pos = h_next;
            const body_start = pos;

            var old_seen: usize = 0;
            var new_seen: usize = 0;

            while (pos < len and (old_seen < hdr.old_count or new_seen < hdr.new_count)) {
                const bl_end = std.mem.indexOfScalarPos(u8, diff_text, pos, '\n') orelse len;
                const bl_next = if (bl_end < len) bl_end + 1 else len;
                const bl = trimCr(diff_text[pos..bl_end]);

                if (bl.len == 0) {
                    // Bare empty line inside a hunk acts as an empty context line.
                    if (old_seen < hdr.old_count and new_seen < hdr.new_count) {
                        old_seen += 1;
                        new_seen += 1;
                        pos = bl_next;
                    } else {
                        return error.InvalidHunkLine;
                    }
                } else switch (bl[0]) {
                    ' ' => {
                        old_seen += 1;
                        new_seen += 1;
                        pos = bl_next;
                    },
                    '-' => {
                        old_seen += 1;
                        pos = bl_next;
                    },
                    '+' => {
                        new_seen += 1;
                        pos = bl_next;
                    },
                    '\\' => {
                        // "\ No newline at end of file" does not increment counts.
                        pos = bl_next;
                    },
                    else => return error.InvalidHunkLine,
                }
            }

            // Consume any trailing "\ No newline at end of file" markers belonging
            // to the last line of the hunk.
            while (pos < len) {
                const bl_end = std.mem.indexOfScalarPos(u8, diff_text, pos, '\n') orelse len;
                const bl_next = if (bl_end < len) bl_end + 1 else len;
                const bl = trimCr(diff_text[pos..bl_end]);
                if (bl.len > 0 and bl[0] == '\\') {
                    pos = bl_next;
                } else {
                    break;
                }
            }

            if (old_seen != hdr.old_count or new_seen != hdr.new_count) {
                return error.InvalidHunkCount;
            }

            try hunks.append(allocator, .{
                .old_start = hdr.old_start,
                .old_count = hdr.old_count,
                .new_start = hdr.new_start,
                .new_count = hdr.new_count,
                .lines = diff_text[body_start..pos],
            });
        }

        try files.append(allocator, .{
            .old_path = old_path,
            .new_path = new_path,
            .is_new = is_new,
            .is_delete = is_delete,
            .hunks = try hunks.toOwnedSlice(allocator),
        });
    }

    return files.toOwnedSlice(allocator);
}

/// Applies all hunks in `patch` to `original` purely in memory.
///
/// Each hunk is matched at its expected line position first, then with a
/// +/- 2-line fuzzy offset search if exact coordinates shifted slightly.
/// Returns `error.HunkMismatch` if any hunk fails context/removal verification.
pub fn applyFilePatch(allocator: std.mem.Allocator, original: []const u8, patch: FilePatch) ApplyError![]u8 {
    if (patch.hunks.len == 0) {
        if (patch.is_delete) return allocator.alloc(u8, 0);
        return allocator.dupe(u8, original);
    }

    if (patch.is_new and original.len != 0) {
        return error.HunkMismatch;
    }

    // Upper bound on output size: all bytes of `original` plus all bytes of
    // every hunk plus at most one separator/trailing newline per hunk.
    var est_cap: usize = original.len + patch.hunks.len + 1;
    for (patch.hunks) |h| {
        est_cap += h.lines.len;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, est_cap);

    var cur_line: usize = 0;
    var cur_byte: usize = 0;
    var last_hunk_no_nl = false;

    const fallback_offsets = [_]isize{ -1, 1, -2, 2 };

    for (patch.hunks) |hunk| {
        var match_line: usize = undefined;
        var match_byte: usize = undefined;
        var hunk_end_byte: usize = undefined;

        if (hunk.old_count == 0) {
            const expected = hunk.old_start;
            if (expected < cur_line) return error.HunkMismatch;
            match_byte = advanceLines(original, cur_byte, expected - cur_line) orelse return error.HunkMismatch;
            match_line = expected;
            hunk_end_byte = match_byte;
        } else {
            if (hunk.old_start == 0) return error.HunkMismatch;
            const expected = hunk.old_start - 1;
            var found = false;

            // Fast path: exact line match (delta == 0).
            if (expected >= cur_line) {
                if (advanceLines(original, cur_byte, expected - cur_line)) |exp_byte| {
                    if (hunkMatchesAtBytes(original, exp_byte, hunk)) |end_byte| {
                        match_line = expected;
                        match_byte = exp_byte;
                        hunk_end_byte = end_byte;
                        found = true;
                    }
                }
            }

            // Fallback: +/- 2-line fuzzy offset search.
            if (!found) {
                for (fallback_offsets) |delta| {
                    const cand_i = @as(isize, @intCast(expected)) + delta;
                    if (cand_i < @as(isize, @intCast(cur_line))) continue;
                    const cand: usize = @intCast(cand_i);
                    const cand_byte = advanceLines(original, cur_byte, cand - cur_line) orelse continue;
                    if (hunkMatchesAtBytes(original, cand_byte, hunk)) |end_byte| {
                        match_line = cand;
                        match_byte = cand_byte;
                        hunk_end_byte = end_byte;
                        found = true;
                        break;
                    }
                }
            }

            if (!found) return error.HunkMismatch;
        }

        // Bulk-copy the entire untouched byte span before this hunk.
        if (match_byte > cur_byte) {
            out.appendSliceAssumeCapacity(original[cur_byte..match_byte]);
        }

        // Emit context and added lines from this hunk directly into `out`.
        var pos: usize = 0;
        const hlen = hunk.lines.len;
        var last_tag: u8 = 0;
        last_hunk_no_nl = false;

        while (pos < hlen) {
            const line_start = pos;
            const le = std.mem.indexOfScalarPos(u8, hunk.lines, pos, '\n') orelse hlen;
            const next = if (le < hlen) le + 1 else hlen;
            const raw = hunk.lines[line_start..le];
            pos = next;

            if (raw.len == 0) {
                if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
                    out.appendAssumeCapacity('\n');
                }
                out.appendAssumeCapacity('\n');
                last_tag = ' ';
                last_hunk_no_nl = false;
            } else switch (raw[0]) {
                ' ', '+' => |tag| {
                    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
                        out.appendAssumeCapacity('\n');
                    }
                    if (le < hlen) {
                        out.appendSliceAssumeCapacity(hunk.lines[line_start + 1 .. le + 1]);
                    } else {
                        out.appendSliceAssumeCapacity(raw[1..]);
                        out.appendAssumeCapacity('\n');
                    }
                    last_tag = tag;
                    last_hunk_no_nl = false;
                },
                '-' => {
                    last_tag = '-';
                },
                '\\' => {
                    if (last_tag == '+' or last_tag == ' ') {
                        last_hunk_no_nl = true;
                    }
                },
                else => return error.HunkMismatch,
            }
        }

        cur_line = match_line + hunk.old_count;
        cur_byte = hunk_end_byte;
    }

    // Bulk-copy remaining untouched tail after the last hunk.
    const copied_tail = cur_byte < original.len;
    if (copied_tail) {
        out.appendSliceAssumeCapacity(original[cur_byte..]);
    } else if (out.items.len > 0) {
        if (last_hunk_no_nl) {
            if (out.items[out.items.len - 1] == '\n') {
                out.items.len -= 1;
            }
        } else {
            if (out.items[out.items.len - 1] != '\n') {
                out.appendAssumeCapacity('\n');
            }
        }
    }

    return out.toOwnedSlice(allocator);
}

const HunkHeader = struct {
    old_start: usize,
    old_count: usize,
    new_start: usize,
    new_count: usize,
};

fn parseHunkHeader(line: []const u8) ParseError!HunkHeader {
    // Expected: "@@ -old_start[,old_count] +new_start[,new_count] @@[ optional]"
    if (!std.mem.startsWith(u8, line, "@@ -")) return error.InvalidHunkHeader;
    var rest = line["@@ -".len..];

    const old_range_end = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.InvalidHunkHeader;
    const old_range = try parseRange(rest[0..old_range_end]);
    rest = rest[old_range_end + 1 ..];

    if (rest.len == 0 or rest[0] != '+') return error.InvalidHunkHeader;
    rest = rest[1..];

    const new_range_end = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.InvalidHunkHeader;
    const new_range = try parseRange(rest[0..new_range_end]);
    rest = rest[new_range_end + 1 ..];

    if (!std.mem.startsWith(u8, rest, "@@")) return error.InvalidHunkHeader;

    return .{
        .old_start = old_range.start,
        .old_count = old_range.count,
        .new_start = new_range.start,
        .new_count = new_range.count,
    };
}

const LineRange = struct {
    start: usize,
    count: usize,
};

fn parseRange(spec: []const u8) ParseError!LineRange {
    if (spec.len == 0) return error.InvalidHunkHeader;
    if (std.mem.indexOfScalar(u8, spec, ',')) |comma| {
        const start = std.fmt.parseInt(usize, spec[0..comma], 10) catch return error.InvalidHunkHeader;
        const count = std.fmt.parseInt(usize, spec[comma + 1 ..], 10) catch return error.InvalidHunkHeader;
        return .{ .start = start, .count = count };
    }
    const start = std.fmt.parseInt(usize, spec, 10) catch return error.InvalidHunkHeader;
    return .{ .start = start, .count = 1 };
}

/// Advances `count` lines forward from `start_byte` in `text`, returning the
/// byte offset of the destination line (or `text.len` for past-the-end), or
/// `null` if fewer than `count` lines remain.
fn advanceLines(text: []const u8, start_byte: usize, count: usize) ?usize {
    if (count == 0) return start_byte;
    if (start_byte >= text.len) return null;

    var pos = start_byte;
    var rem = count;
    const len = text.len;

    const Vec = @Vector(32, u8);
    const nl_vec: Vec = @splat('\n');

    while (pos + 32 <= len) {
        const chunk: Vec = text[pos..][0..32].*;
        const mask: u32 = @bitCast(chunk == nl_vec);
        const cnt: usize = @popCount(mask);
        if (cnt < rem) {
            rem -= cnt;
            pos += 32;
        } else {
            var m = mask;
            var k = rem - 1;
            while (k > 0) : (k -= 1) {
                m &= m - 1;
            }
            return pos + @ctz(m) + 1;
        }
    }

    while (pos < len) {
        if (std.mem.indexOfScalarPos(u8, text, pos, '\n')) |nl| {
            pos = nl + 1;
            rem -= 1;
            if (rem == 0) return pos;
        } else {
            return if (rem == 1) len else null;
        }
    }

    // Reached `len` via SIMD chunks: if the file does not end with '\n', the
    // trailing bytes after the last '\n' form one final unterminated line.
    if (rem == 1 and text[len - 1] != '\n') return len;
    return null;
}

/// Verifies that `hunk`'s context and deletion lines match `original` starting
/// at byte offset `start_byte`. Returns the byte offset immediately following
/// the matched lines on success, or `null` on mismatch.
fn hunkMatchesAtBytes(original: []const u8, start_byte: usize, hunk: Hunk) ?usize {
    var pos: usize = 0;
    const hlen = hunk.lines.len;
    var old_i: usize = 0;
    var orig_pos: usize = start_byte;
    const olen = original.len;

    while (pos < hlen) {
        const le = std.mem.indexOfScalarPos(u8, hunk.lines, pos, '\n') orelse hlen;
        const next = if (le < hlen) le + 1 else hlen;
        const raw = hunk.lines[pos..le];
        pos = next;

        if (raw.len == 0) {
            if (old_i >= hunk.old_count) return null;
            if (orig_pos >= olen or original[orig_pos] != '\n') return null;
            orig_pos += 1;
            old_i += 1;
        } else switch (raw[0]) {
            ' ', '-' => {
                if (old_i >= hunk.old_count) return null;
                if (orig_pos >= olen) return null;
                const expected_line = raw[1..];
                if (orig_pos + expected_line.len > olen) return null;
                if (!std.mem.eql(u8, original[orig_pos .. orig_pos + expected_line.len], expected_line)) return null;
                const after = orig_pos + expected_line.len;
                if (after == olen) {
                    orig_pos = olen;
                } else if (original[after] == '\n') {
                    orig_pos = after + 1;
                } else {
                    return null;
                }
                old_i += 1;
            },
            '+', '\\' => {},
            else => return null,
        }
    }

    if (old_i != hunk.old_count) return null;
    return orig_pos;
}

fn trimCr(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') {
        return line[0 .. line.len - 1];
    }
    return line;
}

fn extractHeaderPath(raw: []const u8) []const u8 {
    // Strip optional timestamp separated by a tab (standard `diff -u` format).
    if (std.mem.indexOfScalar(u8, raw, '\t')) |tab| {
        return raw[0..tab];
    }
    return raw;
}

fn stripPrefix(path: []const u8, prefix: []const u8) []const u8 {
    if (std.mem.startsWith(u8, path, prefix)) {
        return path[prefix.len..];
    }
    return path;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "single-hunk patch parse and apply" {
    const gpa = std.testing.allocator;
    const original =
        \\alpha
        \\beta
        \\gamma
        \\delta
        \\
    ;
    const diff_text =
        \\--- a/sample.txt
        \\+++ b/sample.txt
        \\@@ -1,4 +1,4 @@
        \\ alpha
        \\-beta
        \\+BETA
        \\ gamma
        \\ delta
        \\
    ;

    const patches = try parseUnifiedDiff(gpa, diff_text);
    defer freeFilePatches(gpa, patches);

    try std.testing.expectEqual(@as(usize, 1), patches.len);
    try std.testing.expectEqualStrings("sample.txt", patches[0].old_path);
    try std.testing.expectEqualStrings("sample.txt", patches[0].new_path);
    try std.testing.expect(!patches[0].is_new);
    try std.testing.expect(!patches[0].is_delete);
    try std.testing.expectEqual(@as(usize, 1), patches[0].hunks.len);

    const applied = try applyFilePatch(gpa, original, patches[0]);
    defer gpa.free(applied);

    try std.testing.expectEqualStrings("alpha\nBETA\ngamma\ndelta\n", applied);
}

test "multi-hunk patch apply" {
    const gpa = std.testing.allocator;
    const original =
        \\line1
        \\line2
        \\line3
        \\line4
        \\line5
        \\line6
        \\line7
        \\line8
        \\line9
        \\line10
        \\
    ;
    const diff_text =
        \\--- a/multi.txt
        \\+++ b/multi.txt
        \\@@ -1,3 +1,4 @@
        \\ line1
        \\-line2
        \\+line2_mod
        \\+line2_extra
        \\ line3
        \\@@ -8,3 +9,2 @@
        \\ line8
        \\-line9
        \\ line10
        \\
    ;

    const patches = try parseUnifiedDiff(gpa, diff_text);
    defer freeFilePatches(gpa, patches);

    try std.testing.expectEqual(@as(usize, 1), patches.len);
    try std.testing.expectEqual(@as(usize, 2), patches[0].hunks.len);

    const applied = try applyFilePatch(gpa, original, patches[0]);
    defer gpa.free(applied);

    const expected =
        \\line1
        \\line2_mod
        \\line2_extra
        \\line3
        \\line4
        \\line5
        \\line6
        \\line7
        \\line8
        \\line10
        \\
    ;
    try std.testing.expectEqualStrings(expected, applied);
}

test "multi-file diff parse and apply" {
    const gpa = std.testing.allocator;
    const diff_text =
        \\diff --git a/one.txt b/one.txt
        \\index 1111111..2222222 100644
        \\--- a/one.txt
        \\+++ b/one.txt
        \\@@ -1,2 +1,2 @@
        \\-foo
        \\+FOO
        \\ bar
        \\diff --git a/two.txt b/two.txt
        \\index 3333333..4444444 100644
        \\--- a/two.txt
        \\+++ b/two.txt
        \\@@ -1 +1,2 @@
        \\ hello
        \\+world
        \\
    ;

    const patches = try parseUnifiedDiff(gpa, diff_text);
    defer freeFilePatches(gpa, patches);

    try std.testing.expectEqual(@as(usize, 2), patches.len);
    try std.testing.expectEqualStrings("one.txt", patches[0].new_path);
    try std.testing.expectEqualStrings("two.txt", patches[1].new_path);

    const out1 = try applyFilePatch(gpa, "foo\nbar\n", patches[0]);
    defer gpa.free(out1);
    try std.testing.expectEqualStrings("FOO\nbar\n", out1);

    const out2 = try applyFilePatch(gpa, "hello\n", patches[1]);
    defer gpa.free(out2);
    try std.testing.expectEqualStrings("hello\nworld\n", out2);
}

test "new file patch" {
    const gpa = std.testing.allocator;
    const diff_text =
        \\--- /dev/null
        \\+++ b/created.zig
        \\@@ -0,0 +1,2 @@
        \\+pub const x = 1;
        \\+pub const y = 2;
        \\
    ;

    const patches = try parseUnifiedDiff(gpa, diff_text);
    defer freeFilePatches(gpa, patches);

    try std.testing.expectEqual(@as(usize, 1), patches.len);
    try std.testing.expect(patches[0].is_new);
    try std.testing.expect(!patches[0].is_delete);
    try std.testing.expectEqualStrings("created.zig", patches[0].new_path);

    const out = try applyFilePatch(gpa, "", patches[0]);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("pub const x = 1;\npub const y = 2;\n", out);
}

test "delete file patch" {
    const gpa = std.testing.allocator;
    const diff_text =
        \\--- a/obsolete.txt
        \\+++ /dev/null
        \\@@ -1,2 +0,0 @@
        \\-old1
        \\-old2
        \\
    ;

    const patches = try parseUnifiedDiff(gpa, diff_text);
    defer freeFilePatches(gpa, patches);

    try std.testing.expectEqual(@as(usize, 1), patches.len);
    try std.testing.expect(!patches[0].is_new);
    try std.testing.expect(patches[0].is_delete);
    try std.testing.expectEqualStrings("obsolete.txt", patches[0].old_path);

    const out = try applyFilePatch(gpa, "old1\nold2\n", patches[0]);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("", out);
}

test "mismatch rejection" {
    const gpa = std.testing.allocator;
    const diff_text =
        \\--- a/sample.txt
        \\+++ b/sample.txt
        \\@@ -1,3 +1,3 @@
        \\ alpha
        \\-WRONG_LINE
        \\+beta
        \\ gamma
        \\
    ;

    const patches = try parseUnifiedDiff(gpa, diff_text);
    defer freeFilePatches(gpa, patches);

    const res = applyFilePatch(gpa, "alpha\nactual\ngamma\n", patches[0]);
    try std.testing.expectError(error.HunkMismatch, res);
}

test "fuzz offset within +/- 2 lines succeeds and > 2 fails" {
    const gpa = std.testing.allocator;
    const diff_text =
        \\--- a/shifted.txt
        \\+++ b/shifted.txt
        \\@@ -2,3 +2,3 @@
        \\ ctx1
        \\-target
        \\+REPLACED
        \\ ctx2
        \\
    ;

    const patches = try parseUnifiedDiff(gpa, diff_text);
    defer freeFilePatches(gpa, patches);

    // Shifted down by +2 lines (starts at line 4 instead of line 2).
    const shifted_plus2 = "p0\np1\np2\nctx1\ntarget\nctx2\ntail\n";
    const out_plus2 = try applyFilePatch(gpa, shifted_plus2, patches[0]);
    defer gpa.free(out_plus2);
    try std.testing.expectEqualStrings("p0\np1\np2\nctx1\nREPLACED\nctx2\ntail\n", out_plus2);

    // Shifted up by -1 line (starts at line 1 instead of line 2).
    const shifted_minus1 = "ctx1\ntarget\nctx2\ntail\n";
    const out_minus1 = try applyFilePatch(gpa, shifted_minus1, patches[0]);
    defer gpa.free(out_minus1);
    try std.testing.expectEqualStrings("ctx1\nREPLACED\nctx2\ntail\n", out_minus1);

    // Shifted down by +3 lines exceeds +/- 2 fuzz tolerance and must fail.
    const shifted_plus3 = "p0\np1\np2\np3\nctx1\ntarget\nctx2\n";
    try std.testing.expectError(error.HunkMismatch, applyFilePatch(gpa, shifted_plus3, patches[0]));
}

test "no newline at end of file marker" {
    const gpa = std.testing.allocator;
    const diff_add_no_nl =
        \\--- a/nnl.txt
        \\+++ b/nnl.txt
        \\@@ -1,2 +1,2 @@
        \\ first
        \\-second
        \\+SECOND
        \\\ No newline at end of file
        \\
    ;
    const p1 = try parseUnifiedDiff(gpa, diff_add_no_nl);
    defer freeFilePatches(gpa, p1);
    const out1 = try applyFilePatch(gpa, "first\nsecond\n", p1[0]);
    defer gpa.free(out1);
    try std.testing.expectEqualStrings("first\nSECOND", out1);

    const diff_restore_nl =
        \\--- a/nnl.txt
        \\+++ b/nnl.txt
        \\@@ -1,2 +1,2 @@
        \\ first
        \\-SECOND
        \\\ No newline at end of file
        \\+second
        \\
    ;
    const p2 = try parseUnifiedDiff(gpa, diff_restore_nl);
    defer freeFilePatches(gpa, p2);
    const out2 = try applyFilePatch(gpa, "first\nSECOND", p2[0]);
    defer gpa.free(out2);
    try std.testing.expectEqualStrings("first\nsecond\n", out2);
}

test "SIMD advanceLines boundaries and EOF insertion without trailing newline" {
    const gpa = std.testing.allocator;
    // Exactly 64 bytes with no trailing newline (hits SIMD loop end exactly at len).
    const orig64 = "0123456789abcde\n0123456789abcde\n0123456789abcde\n0123456789abcdef";
    try std.testing.expectEqual(@as(usize, 64), orig64.len);

    // Pure insertion at EOF (line 4, 0-based) on a file with no trailing newline.
    const diff_eof_ins =
        \\--- a/eof.txt
        \\+++ b/eof.txt
        \\@@ -4,0 +5,1 @@
        \\+appended
        \\
    ;
    const p1 = try parseUnifiedDiff(gpa, diff_eof_ins);
    defer freeFilePatches(gpa, p1);
    const out1 = try applyFilePatch(gpa, orig64, p1[0]);
    defer gpa.free(out1);
    try std.testing.expectEqualStrings(orig64 ++ "\nappended\n", out1);

    // Patch the final unterminated line across >32-byte SIMD chunks.
    const diff_last =
        \\--- a/eof.txt
        \\+++ b/eof.txt
        \\@@ -3,2 +3,2 @@
        \\ 0123456789abcde
        \\-0123456789abcdef
        \\\ No newline at end of file
        \\+REPLACED_END
        \\\ No newline at end of file
        \\
    ;
    const p2 = try parseUnifiedDiff(gpa, diff_last);
    defer freeFilePatches(gpa, p2);
    const out2 = try applyFilePatch(gpa, orig64, p2[0]);
    defer gpa.free(out2);
    try std.testing.expectEqualStrings(
        "0123456789abcde\n0123456789abcde\n0123456789abcde\nREPLACED_END",
        out2,
    );
}
