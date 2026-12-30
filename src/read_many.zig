//! Batch multi-file / line-range reader under a shared byte budget.
//!
//! Standalone leaf module importing only `std`.

const std = @import("std");

pub const default_max_total_bytes: usize = 64 * 1024;
pub const default_max_files: usize = 20;

/// Maximum bytes read from a single file before line-slicing so a huge file
/// cannot exhaust memory even when a large `offset` is requested.
const max_single_file_read_bytes: usize = 512 * 1024;

pub const FileSpec = struct {
    path: []const u8,
    offset: ?usize = null,
    limit: ?usize = null,
};

/// Result of scanning for the `target`-th newline (`'\n'`).
const ScanResult = union(enum) {
    /// Byte index immediately after the `target`-th newline.
    found: usize,
    /// Reached end of slice after encountering fewer than `target` newlines.
    exhausted: usize,
};

inline fn nthSetBit64(mask: u64, n_1based: usize) usize {
    var bits = mask;
    var k = n_1based - 1;
    while (k > 0) : (k -= 1) {
        bits &= bits - 1;
    }
    return @ctz(bits);
}

/// Scans `content[start..]` for the `target`-th `'\n'` (`target >= 1`) using
/// 32-byte SIMD vectors with 64-bit popcount accumulation, extracting the
/// exact byte position with `@ctz` only on the vector containing the target.
fn scanNewlines(content: []const u8, start: usize, target: usize) ScanResult {
    const Vec = @Vector(32, u8);
    const nl_vec: Vec = @splat('\n');

    var i = start;
    var rem = target;

    // 128-byte unrolled SIMD loop (4 x 32B vectors, 2 x 64-bit popcounts).
    while (i + 128 <= content.len) : (i += 128) {
        const v0: Vec = content[i..][0..32].*;
        const v1: Vec = content[i + 32 ..][0..32].*;
        const v2: Vec = content[i + 64 ..][0..32].*;
        const v3: Vec = content[i + 96 ..][0..32].*;

        const m0: u64 = @as(u64, @as(u32, @bitCast(v0 == nl_vec))) |
            (@as(u64, @as(u32, @bitCast(v1 == nl_vec))) << 32);
        const m1: u64 = @as(u64, @as(u32, @bitCast(v2 == nl_vec))) |
            (@as(u64, @as(u32, @bitCast(v3 == nl_vec))) << 32);

        const c0: usize = @popCount(m0);
        const c1: usize = @popCount(m1);
        const c_tot = c0 + c1;
        if (c_tot >= rem) {
            if (c0 >= rem) {
                return .{ .found = i + nthSetBit64(m0, rem) + 1 };
            }
            return .{ .found = i + 64 + nthSetBit64(m1, rem - c0) + 1 };
        }
        rem -= c_tot;
    }

    // 64-byte SIMD step.
    if (i + 64 <= content.len) {
        const v0: Vec = content[i..][0..32].*;
        const v1: Vec = content[i + 32 ..][0..32].*;
        const m0: u64 = @as(u64, @as(u32, @bitCast(v0 == nl_vec))) |
            (@as(u64, @as(u32, @bitCast(v1 == nl_vec))) << 32);
        const c0: usize = @popCount(m0);
        if (c0 >= rem) {
            return .{ .found = i + nthSetBit64(m0, rem) + 1 };
        }
        rem -= c0;
        i += 64;
    }

    // 32-byte SIMD step.
    if (i + 32 <= content.len) {
        const v0: Vec = content[i..][0..32].*;
        const m0: u32 = @bitCast(v0 == nl_vec);
        const c0: usize = @popCount(m0);
        if (c0 >= rem) {
            return .{ .found = i + nthSetBit64(m0, rem) + 1 };
        }
        rem -= c0;
        i += 32;
    }

    // Scalar tail.
    while (i < content.len) : (i += 1) {
        if (content[i] == '\n') {
            rem -= 1;
            if (rem == 0) return .{ .found = i + 1 };
        }
    }

    return .{ .exhausted = target - rem };
}

/// Fast single-pass 1-based line slicer using SIMD newline popcount scanning.
///
/// - `offset_1based` <= 1 starts at line 1 (byte 0).
/// - `limit == 0` returns an empty slice.
/// - If `offset_1based` is past the end of `content`, returns an empty slice.
pub fn sliceLines(content: []const u8, offset_1based: usize, limit: usize) []const u8 {
    if (content.len == 0 or limit == 0) return content[0..0];

    var start: usize = 0;
    if (offset_1based > 1) {
        switch (scanNewlines(content, 0, offset_1based - 1)) {
            .found => |pos| {
                if (pos >= content.len) return content[content.len..content.len];
                start = pos;
            },
            .exhausted => return content[content.len..content.len],
        }
    }

    if (limit == std.math.maxInt(usize)) return content[start..];

    const end = switch (scanNewlines(content, start, limit)) {
        .found => |pos| pos,
        .exhausted => content.len,
    };

    return content[start..end];
}

/// Reads up to `default_max_files` files from `specs` into a single formatted
/// buffer bounded strictly by `max_total_bytes`.
///
/// Any path for which `is_credential_fn(path)` returns `true` is refused with
/// an inline error entry without aborting the remaining files. A file whose
/// first bytes `image_type_fn` knows is named as an image instead of printed:
/// only `read` can attach one.
pub noinline fn readMany(
    io: std.Io,
    allocator: std.mem.Allocator,
    specs: []const FileSpec,
    max_total_bytes: usize,
    is_credential_fn: *const fn ([]const u8) bool,
    image_type_fn: *const fn ([]const u8) ?[]const u8,
) ![]u8 {
    @branchHint(.cold);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (max_total_bytes == 0 or specs.len == 0) {
        return out.toOwnedSlice(allocator);
    }

    const file_count: usize = @min(specs.len, default_max_files);
    const read_limit = @max(max_total_bytes, max_single_file_read_bytes);

    // Pre-size output buffer to reduce reallocations while avoiding over-allocating
    // when max_total_bytes is very large for a handful of small files.
    const initial_cap = @min(max_total_bytes, @max(@as(usize, 4096), file_count * 1024));
    try out.ensureTotalCapacity(allocator, initial_cap);

    // Single reusable stack scratch buffer for streaming file reads; avoids
    // leaking up to 512 KiB/file into the caller's arena.
    var scratch: [16 * 1024]u8 = undefined;

    for (specs[0..file_count]) |spec| {
        if (out.items.len >= max_total_bytes) break;

        if (!try appendCapped(&out, allocator, "== ", max_total_bytes)) break;
        if (!try appendCapped(&out, allocator, spec.path, max_total_bytes)) break;
        if (!try appendCapped(&out, allocator, " ==\n", max_total_bytes)) break;

        if (is_credential_fn(spec.path)) {
            if (!try appendCapped(&out, allocator, "error: refusing to read credentials file\n", max_total_bytes)) break;
            continue;
        }

        var file = std.Io.Dir.cwd().openFile(io, spec.path, .{}) catch |err| {
            if (!try appendCapped(&out, allocator, "error: ", max_total_bytes)) break;
            if (!try appendCapped(&out, allocator, @errorName(err), max_total_bytes)) break;
            if (!try appendCapped(&out, allocator, "\n", max_total_bytes)) break;
            continue;
        };
        defer file.close(io);

        const offset_1based = spec.offset orelse 1;
        const limit = spec.limit orelse std.math.maxInt(usize);
        if (limit == 0) continue;

        var skip_lines: usize = if (offset_1based > 1) offset_1based - 1 else 0;
        var rem_lines: usize = limit;
        var total_read: usize = 0;
        var wrote_any = false;
        var last_byte: u8 = '\n';
        var hit_cap = false;

        while (total_read < read_limit and rem_lines > 0 and out.items.len < max_total_bytes) {
            const budget_rem = max_total_bytes - out.items.len;
            const file_rem = read_limit - total_read;
            const want = if (skip_lines == 0)
                @min(scratch.len, @min(file_rem, budget_rem))
            else
                @min(scratch.len, file_rem);
            if (want == 0) break;

            const n = file.readStreaming(io, &.{scratch[0..want]}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => {
                    if (!try appendCapped(&out, allocator, "error: ", max_total_bytes)) {
                        hit_cap = true;
                        break;
                    }
                    if (!try appendCapped(&out, allocator, @errorName(err), max_total_bytes)) {
                        hit_cap = true;
                        break;
                    }
                    if (!try appendCapped(&out, allocator, "\n", max_total_bytes)) {
                        hit_cap = true;
                        break;
                    }
                    wrote_any = false;
                    break;
                },
            };
            if (n == 0) break;
            if (total_read == 0) if (image_type_fn(scratch[0..n])) |mime| {
                for ([_][]const u8{ "[", mime, ": open it with the read tool to see it]\n" }) |part| {
                    if (!try appendCapped(&out, allocator, part, max_total_bytes)) {
                        hit_cap = true;
                        break;
                    }
                }
                break;
            };
            total_read += n;

            var chunk: []const u8 = scratch[0..n];
            if (skip_lines > 0) {
                switch (scanNewlines(chunk, 0, skip_lines)) {
                    .found => |pos| {
                        skip_lines = 0;
                        chunk = chunk[pos..];
                    },
                    .exhausted => |seen| {
                        skip_lines -= seen;
                        continue;
                    },
                }
                if (chunk.len == 0) continue;
            }

            if (rem_lines != std.math.maxInt(usize)) {
                switch (scanNewlines(chunk, 0, rem_lines)) {
                    .found => |pos| {
                        chunk = chunk[0..pos];
                        rem_lines = 0;
                    },
                    .exhausted => |seen| {
                        rem_lines -= seen;
                    },
                }
            }

            if (chunk.len > 0) {
                wrote_any = true;
                last_byte = chunk[chunk.len - 1];
                if (!try appendCapped(&out, allocator, chunk, max_total_bytes)) {
                    hit_cap = true;
                    break;
                }
            }
        }

        if (hit_cap) break;
        if (wrote_any and last_byte != '\n') {
            if (!try appendCapped(&out, allocator, "\n", max_total_bytes)) break;
        }
    }

    return out.toOwnedSlice(allocator);
}

/// Appends up to the remaining budget in `max_total_bytes`.
/// Returns `true` if all of `bytes` fit, `false` if truncated at the cap.
fn appendCapped(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    bytes: []const u8,
    max_total_bytes: usize,
) std.mem.Allocator.Error!bool {
    if (bytes.len == 0) return true;
    const avail = max_total_bytes -| out.items.len;
    if (avail == 0) return false;
    const take = @min(bytes.len, avail);
    try out.appendSlice(allocator, bytes[0..take]);
    return take == bytes.len;
}

test "sliceLines basic offset, limit, EOF, and empty inputs" {
    const sample = "line1\nline2\nline3\nline4\n";

    try std.testing.expectEqualStrings("line1\nline2\n", sliceLines(sample, 1, 2));
    try std.testing.expectEqualStrings("line2\nline3\n", sliceLines(sample, 2, 2));
    try std.testing.expectEqualStrings("line3\nline4\n", sliceLines(sample, 3, 10));
    try std.testing.expectEqualStrings("line4\n", sliceLines(sample, 4, 1));
    try std.testing.expectEqualStrings("", sliceLines(sample, 5, 1));
    try std.testing.expectEqualStrings("", sliceLines(sample, 100, 5));
    try std.testing.expectEqualStrings("", sliceLines(sample, 1, 0));
    try std.testing.expectEqualStrings("line1\n", sliceLines(sample, 0, 1));
    try std.testing.expectEqualStrings("", sliceLines("", 1, 10));

    // File without trailing newline.
    const no_nl = "alpha\nbeta\ngamma";
    try std.testing.expectEqualStrings("beta\ngamma", sliceLines(no_nl, 2, 2));
    try std.testing.expectEqualStrings("gamma", sliceLines(no_nl, 3, 5));
    try std.testing.expectEqualStrings("", sliceLines(no_nl, 4, 1));
}

fn testIsCredential(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".env") or std.mem.indexOf(u8, path, "secret") != null;
}

test "readMany reads valid files, refuses credentials, and enforces shared byte cap" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a1\na2\na3\na4\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "API_KEY=supersecret\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b1\nb2\n" });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];

    const path_a = try std.fmt.allocPrint(allocator, "{s}/a.txt", .{dir_path});
    defer allocator.free(path_a);
    const path_env = try std.fmt.allocPrint(allocator, "{s}/.env", .{dir_path});
    defer allocator.free(path_env);
    const path_b = try std.fmt.allocPrint(allocator, "{s}/b.txt", .{dir_path});
    defer allocator.free(path_b);
    const path_missing = try std.fmt.allocPrint(allocator, "{s}/missing.txt", .{dir_path});
    defer allocator.free(path_missing);

    const specs = [_]FileSpec{
        .{ .path = path_a, .offset = 2, .limit = 2 },
        .{ .path = path_env },
        .{ .path = path_missing },
        .{ .path = path_b },
    };

    const combined = try readMany(io, allocator, &specs, default_max_total_bytes, testIsCredential, testImageType);
    defer allocator.free(combined);

    const expected = try std.fmt.allocPrint(
        allocator,
        "== {s} ==\na2\na3\n== {s} ==\nerror: refusing to read credentials file\n== {s} ==\nerror: FileNotFound\n== {s} ==\nb1\nb2\n",
        .{ path_a, path_env, path_missing, path_b },
    );
    defer allocator.free(expected);

    try std.testing.expectEqualStrings(expected, combined);
    try std.testing.expect(std.mem.indexOf(u8, combined, "supersecret") == null);

    // Shared byte cap strictly bounds total output length.
    const cap: usize = 40;
    const capped = try readMany(io, allocator, &specs, cap, testIsCredential, testImageType);
    defer allocator.free(capped);
    try std.testing.expectEqual(cap, capped.len);
    try std.testing.expectEqualStrings(expected[0..cap], capped);
}

test "sliceLines SIMD boundary lengths and multi-chunk streaming readMany" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Build a > 20 KiB payload with varied line lengths to exercise 128B/64B/32B
    // SIMD loops, multiple newlines per vector, and multi-chunk streaming (> 16 KiB).
    var content_list: std.ArrayList(u8) = .empty;
    defer content_list.deinit(allocator);
    for (0..600) |i| {
        var line_buf: [64]u8 = undefined;
        const line = if (i % 5 == 0)
            try std.fmt.bufPrint(&line_buf, "s{d}\n", .{i})
        else
            try std.fmt.bufPrint(&line_buf, "line_{d:0>4}_abcdefghijklmnopqrstuvwxyz0123456789\n", .{i});
        try content_list.appendSlice(allocator, line);
    }
    const content = content_list.items;
    try std.testing.expect(content.len > 20 * 1024);

    // Compare sliceLines against a simple scalar reference across offsets/limits.
    const queries = [_]struct { off: usize, lim: usize }{
        .{ .off = 1, .lim = 1 },
        .{ .off = 1, .lim = 10 },
        .{ .off = 2, .lim = 5 },
        .{ .off = 50, .lim = 25 },
        .{ .off = 450, .lim = 40 },
        .{ .off = 599, .lim = 5 },
        .{ .off = 600, .lim = 1 },
        .{ .off = 601, .lim = 10 },
    };
    for (queries) |q| {
        var ref_start: usize = 0;
        var skip: usize = if (q.off > 1) q.off - 1 else 0;
        while (skip > 0 and ref_start < content.len) : (skip -= 1) {
            const nl = std.mem.indexOfScalarPos(u8, content, ref_start, '\n') orelse {
                ref_start = content.len;
                break;
            };
            ref_start = nl + 1;
        }
        var ref_end: usize = ref_start;
        var rem: usize = q.lim;
        while (rem > 0 and ref_end < content.len) : (rem -= 1) {
            const nl = std.mem.indexOfScalarPos(u8, content, ref_end, '\n') orelse {
                ref_end = content.len;
                break;
            };
            ref_end = nl + 1;
        }
        const expected = content[ref_start..ref_end];
        try std.testing.expectEqualStrings(expected, sliceLines(content, q.off, q.lim));
    }

    // Exercise streaming readMany across the 16 KiB scratch buffer boundary.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = content });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const path_big = try std.fmt.allocPrint(allocator, "{s}/big.txt", .{dir_buf[0..dir_len]});
    defer allocator.free(path_big);

    const specs = [_]FileSpec{
        .{ .path = path_big, .offset = 450, .limit = 40 },
    };
    const out = try readMany(io, allocator, &specs, default_max_total_bytes, testIsCredential, testImageType);
    defer allocator.free(out);

    const expected_body = sliceLines(content, 450, 40);
    const expected_out = try std.fmt.allocPrint(allocator, "== {s} ==\n{s}", .{ path_big, expected_body });
    defer allocator.free(expected_out);
    try std.testing.expectEqualStrings(expected_out, out);
}

fn testImageType(bytes: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, bytes, "\x89PNG")) "image/png" else null;
}

test "readMany names an image instead of printing its bytes, and reads on" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pixels: [40_000]u8 = @splat(0xff);
    try tmp.dir.writeFile(io, .{ .sub_path = "shot.png", .data = "\x89PNG\r\n\x1a\n" ++ pixels });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "kept\n" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    const shot = try std.fs.path.join(allocator, &.{ dir, "shot.png" });
    defer allocator.free(shot);
    const notes = try std.fs.path.join(allocator, &.{ dir, "notes.txt" });
    defer allocator.free(notes);

    const specs = [_]FileSpec{ .{ .path = shot }, .{ .path = shot, .offset = 3, .limit = 2 }, .{ .path = notes } };
    const out = try readMany(io, allocator, &specs, default_max_total_bytes, testIsCredential, testImageType);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOfScalar(u8, out, 0xff) == null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "[image/png: open it with the read tool to see it]\n"));
    try std.testing.expect(std.mem.endsWith(u8, out, "notes.txt ==\nkept\n"));
}
