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

/// Fast single-pass 1-based line slicer using `std.mem.indexOfScalarPos`.
///
/// - `offset_1based` <= 1 starts at line 1 (byte 0).
/// - `limit == 0` returns an empty slice.
/// - If `offset_1based` is past the end of `content`, returns an empty slice.
pub fn sliceLines(content: []const u8, offset_1based: usize, limit: usize) []const u8 {
    if (content.len == 0 or limit == 0) return content[0..0];

    var start: usize = 0;
    if (offset_1based > 1) {
        var skip: usize = offset_1based - 1;
        while (skip > 0) : (skip -= 1) {
            const nl = std.mem.indexOfScalarPos(u8, content, start, '\n') orelse
                return content[content.len..content.len];
            start = nl + 1;
            if (start >= content.len) return content[content.len..content.len];
        }
    }

    if (limit == std.math.maxInt(usize)) return content[start..];

    var end: usize = start;
    var remaining: usize = limit;
    while (remaining > 0 and end < content.len) : (remaining -= 1) {
        const nl = std.mem.indexOfScalarPos(u8, content, end, '\n') orelse
            return content[start..];
        end = nl + 1;
    }

    return content[start..end];
}

/// Reads up to `default_max_files` files from `specs` into a single formatted
/// buffer bounded strictly by `max_total_bytes`.
///
/// Any path for which `is_credential_fn(path)` returns `true` is refused with
/// an inline error entry without aborting the remaining files.
pub noinline fn readMany(
    io: std.Io,
    allocator: std.mem.Allocator,
    specs: []const FileSpec,
    max_total_bytes: usize,
    is_credential_fn: *const fn ([]const u8) bool,
) ![]u8 {
    @branchHint(.cold);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (max_total_bytes == 0 or specs.len == 0) {
        return out.toOwnedSlice(allocator);
    }

    const file_count = @min(specs.len, default_max_files);
    const read_limit = @max(max_total_bytes, max_single_file_read_bytes);

    for (specs[0..file_count]) |spec| {
        if (out.items.len >= max_total_bytes) break;

        if (!try appendCapped(&out, allocator, "== ", max_total_bytes)) break;
        if (!try appendCapped(&out, allocator, spec.path, max_total_bytes)) break;
        if (!try appendCapped(&out, allocator, " ==\n", max_total_bytes)) break;

        if (is_credential_fn(spec.path)) {
            if (!try appendCapped(&out, allocator, "error: refusing to read credentials file\n", max_total_bytes)) break;
            continue;
        }

        const raw = std.Io.Dir.cwd().readFileAlloc(
            io,
            spec.path,
            allocator,
            .limited(read_limit),
        ) catch |err| {
            if (!try appendCapped(&out, allocator, "error: ", max_total_bytes)) break;
            if (!try appendCapped(&out, allocator, @errorName(err), max_total_bytes)) break;
            if (!try appendCapped(&out, allocator, "\n", max_total_bytes)) break;
            continue;
        };
        defer allocator.free(raw);

        const body = if (spec.offset != null or spec.limit != null)
            sliceLines(raw, spec.offset orelse 1, spec.limit orelse std.math.maxInt(usize))
        else
            raw;

        if (!try appendCapped(&out, allocator, body, max_total_bytes)) break;
        if (body.len > 0 and body[body.len - 1] != '\n') {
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

    const combined = try readMany(io, allocator, &specs, default_max_total_bytes, testIsCredential);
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
    const capped = try readMany(io, allocator, &specs, cap, testIsCredential);
    defer allocator.free(capped);
    try std.testing.expectEqual(cap, capped.len);
    try std.testing.expectEqualStrings(expected[0..cap], capped);
}
