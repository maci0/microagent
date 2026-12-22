//! Fast file and directory metadata tool with SIMD line counting.
//!
//! Standalone leaf module importing only `std`.

const std = @import("std");

/// Maximum file size (4 MiB) for which `statPath` reads contents to count lines.
pub const max_line_count_bytes: u64 = 4 * 1024 * 1024;

/// Counts `'\n'` bytes in `bytes` using a 4x16-byte batched SSE2 accumulator
/// (zero per-chunk `@popCount` on `-mcpu=baseline`).
fn countNewlines(bytes: []const u8) usize {
    const Vec = @Vector(16, u8);
    const nl: Vec = @splat('\n');
    const ones: Vec = @splat(1);
    const zero: Vec = @splat(0);

    var i: usize = 0;
    var count: usize = 0;

    while (i + 64 <= bytes.len) {
        var acc: Vec = zero;
        var iter: usize = 0;
        while (iter < 63 and i + 64 <= bytes.len) : ({
            iter += 1;
            i += 64;
        }) {
            const c0: Vec = bytes[i..][0..16].*;
            const c1: Vec = bytes[i + 16 ..][0..16].*;
            const c2: Vec = bytes[i + 32 ..][0..16].*;
            const c3: Vec = bytes[i + 48 ..][0..16].*;
            acc +%= @select(u8, c0 == nl, ones, zero);
            acc +%= @select(u8, c1 == nl, ones, zero);
            acc +%= @select(u8, c2 == nl, ones, zero);
            acc +%= @select(u8, c3 == nl, ones, zero);
        }
        count += @reduce(.Add, @as(@Vector(16, u16), acc));
    }

    while (i + 16 <= bytes.len) : (i += 16) {
        const chunk: Vec = bytes[i..][0..16].*;
        const mask: u16 = @bitCast(chunk == nl);
        count += @popCount(mask);
    }

    for (bytes[i..]) |b| {
        if (b == '\n') count += 1;
    }

    return count;
}

/// Counts lines in `bytes` using a 16-byte SIMD (`@Vector(16, u8)`) newline scan.
///
/// Returns `0` for empty input. Counts every `'\n'` byte and adds `1` if the
/// buffer is non-empty and does not end with `'\n'`.
pub fn countLines(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;

    var count = countNewlines(bytes);
    if (bytes[bytes.len - 1] != '\n') {
        count += 1;
    }

    return count;
}

/// Formats file/directory metadata into a compact multi-field summary.
///
/// Example output:
/// ```
/// path: src/main.zig
/// kind: file
/// size: 1234
/// lines: 42
/// mode: 0644
/// mtime: 1700000000
/// ```
pub fn formatStat(
    allocator: std.mem.Allocator,
    path: []const u8,
    kind: []const u8,
    size: u64,
    mtime_sec: i64,
    mode: u32,
    lines: ?usize,
    symlink_target: ?[]const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, 96 + path.len + kind.len + (if (symlink_target) |t| 18 + t.len else 0));

    var buf: [128]u8 = undefined;

    try out.appendSlice(allocator, "path: ");
    try out.appendSlice(allocator, path);
    try out.appendSlice(allocator, "\nkind: ");
    try out.appendSlice(allocator, kind);

    const size_line = try std.fmt.bufPrint(&buf, "\nsize: {d}", .{size});
    try out.appendSlice(allocator, size_line);

    if (lines) |n| {
        const lines_line = try std.fmt.bufPrint(&buf, "\nlines: {d}", .{n});
        try out.appendSlice(allocator, lines_line);
    }

    const mode_line = try std.fmt.bufPrint(&buf, "\nmode: {o:0>4}", .{mode & 0o7777});
    try out.appendSlice(allocator, mode_line);

    const mtime_line = try std.fmt.bufPrint(&buf, "\nmtime: {d}\n", .{mtime_sec});
    try out.appendSlice(allocator, mtime_line);

    if (symlink_target) |target| {
        try out.appendSlice(allocator, "symlink_target: ");
        try out.appendSlice(allocator, target);
        try out.append(allocator, '\n');
    }

    return out.toOwnedSlice(allocator);
}

/// Queries metadata for `path` without following symlinks and returns a
/// formatted summary owned by the caller.
///
/// - When `path` does not exist, returns `"exists: false\npath: <path>\n"`.
/// - When `path` is a regular file, `count_lines` is `true`, and `size <= 4 MiB`,
///   reads the file and includes a `lines:` count computed via `countLines`.
/// - When `path` is a symbolic link, reads its target via `readLink`.
pub noinline fn statPath(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    count_lines: bool,
) ![]u8 {
    @branchHint(.cold);

    const cwd = std.Io.Dir.cwd();
    const st = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return std.fmt.allocPrint(allocator, "exists: false\npath: {s}\n", .{path}),
        else => return err,
    };

    const mode: u32 = if (@hasDecl(std.Io.File.Permissions, "toMode"))
        @intCast(st.permissions.toMode() & 0o7777)
    else
        0;
    const mtime_sec: i64 = st.mtime.toSeconds();

    var lines: ?usize = null;
    if (st.kind == .file and count_lines and st.size <= max_line_count_bytes) {
        if (cwd.openFile(io, path, .{})) |file| {
            defer file.close(io);
            var read_buf: [64 * 1024]u8 = undefined;
            var total_read: u64 = 0;
            var newline_count: usize = 0;
            var last_byte: u8 = '\n';
            var ok = true;
            while (true) {
                var bufs = [_][]u8{&read_buf};
                const n = file.readStreaming(io, &bufs) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => {
                        ok = false;
                        break;
                    },
                };
                if (n == 0) break;
                total_read += n;
                if (total_read > max_line_count_bytes) {
                    ok = false;
                    break;
                }
                const chunk = read_buf[0..n];
                newline_count += countNewlines(chunk);
                last_byte = chunk[n - 1];
            }
            if (ok) {
                lines = if (total_read == 0) 0 else newline_count + @intFromBool(last_byte != '\n');
            }
        } else |_| {}
    }

    var symlink_target: ?[]const u8 = null;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (st.kind == .sym_link) {
        if (cwd.readLink(io, path, &link_buf)) |n| {
            symlink_target = link_buf[0..n];
        } else |_| {}
    }

    return formatStat(
        allocator,
        path,
        @tagName(st.kind),
        st.size,
        mtime_sec,
        mode,
        lines,
        symlink_target,
    );
}

test "countLines SIMD edge cases" {
    // Empty and short (< 16 bytes) inputs.
    try std.testing.expectEqual(@as(usize, 0), countLines(""));
    try std.testing.expectEqual(@as(usize, 1), countLines("a"));
    try std.testing.expectEqual(@as(usize, 1), countLines("\n"));
    try std.testing.expectEqual(@as(usize, 2), countLines("\n\n"));
    try std.testing.expectEqual(@as(usize, 2), countLines("hello\nworld"));
    try std.testing.expectEqual(@as(usize, 2), countLines("hello\nworld\n"));
    try std.testing.expectEqual(@as(usize, 3), countLines("a\nb\nc"));

    // Exact 16-byte boundaries (0, 1, 16 newlines).
    try std.testing.expectEqual(@as(usize, 1), countLines("0123456789abcdef"));
    try std.testing.expectEqual(@as(usize, 1), countLines("0123456789abcde\n"));
    try std.testing.expectEqual(@as(usize, 2), countLines("\n123456789abcdef"));
    try std.testing.expectEqual(@as(usize, 16), countLines("\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n"));

    // 15, 16, 17, 31, 32, 33 byte boundaries around SIMD lanes.
    try std.testing.expectEqual(@as(usize, 2), countLines("0123456789abcd\nX"));
    try std.testing.expectEqual(@as(usize, 2), countLines("0123456789abcde\nX"));
    try std.testing.expectEqual(@as(usize, 3), countLines("0123456789abcde\n0123456789abcde\nX"));

    // Multi-chunk input compared against scalar reference.
    const allocator = std.testing.allocator;
    const buf = try allocator.alloc(u8, 1000);
    defer allocator.free(buf);
    var expected_nl: usize = 0;
    for (buf, 0..) |*b, idx| {
        if (idx % 17 == 0 or idx % 31 == 0) {
            b.* = '\n';
            expected_nl += 1;
        } else {
            b.* = 'x';
        }
    }
    const expected_lines = expected_nl + @as(usize, if (buf[buf.len - 1] != '\n') 1 else 0);
    try std.testing.expectEqual(expected_lines, countLines(buf));
}

test "formatStat produces expected compact output" {
    const allocator = std.testing.allocator;

    const file_out = try formatStat(allocator, "src/main.zig", "file", 1234, 1700000000, 0o100644, 42, null);
    defer allocator.free(file_out);
    try std.testing.expectEqualStrings(
        "path: src/main.zig\nkind: file\nsize: 1234\nlines: 42\nmode: 0644\nmtime: 1700000000\n",
        file_out,
    );

    const link_out = try formatStat(allocator, "latest", "sym_link", 7, 1700000001, 0o777, null, "v1.2.3/");
    defer allocator.free(link_out);
    try std.testing.expectEqualStrings(
        "path: latest\nkind: sym_link\nsize: 7\nmode: 0777\nmtime: 1700000001\nsymlink_target: v1.2.3/\n",
        link_out,
    );
}

test "statPath on regular file, directory, symlink, and missing path" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "sample.txt", .data = "line1\nline2\nline3\n" });
    try tmp.dir.createDirPath(io, "subdir");
    try tmp.dir.symLink(io, "sample.txt", "sample.link", .{});

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    // Regular file with line counting enabled.
    const file_path = try std.fmt.allocPrint(allocator, "{s}/sample.txt", .{dir_path});
    defer allocator.free(file_path);
    const file_stat = try statPath(io, allocator, file_path, true);
    defer allocator.free(file_stat);
    try std.testing.expect(std.mem.indexOf(u8, file_stat, "kind: file\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, file_stat, "size: 18\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, file_stat, "lines: 3\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, file_stat, "mode: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, file_stat, "mtime: ") != null);

    // Regular file with line counting disabled omits `lines:`.
    const file_stat_no_lines = try statPath(io, allocator, file_path, false);
    defer allocator.free(file_stat_no_lines);
    try std.testing.expect(std.mem.indexOf(u8, file_stat_no_lines, "lines: ") == null);

    // Directory.
    const sub_path = try std.fmt.allocPrint(allocator, "{s}/subdir", .{dir_path});
    defer allocator.free(sub_path);
    const sub_stat = try statPath(io, allocator, sub_path, true);
    defer allocator.free(sub_stat);
    try std.testing.expect(std.mem.indexOf(u8, sub_stat, "kind: directory\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, sub_stat, "lines: ") == null);

    // Symlink (not followed).
    const link_path = try std.fmt.allocPrint(allocator, "{s}/sample.link", .{dir_path});
    defer allocator.free(link_path);
    const link_stat = try statPath(io, allocator, link_path, true);
    defer allocator.free(link_stat);
    try std.testing.expect(std.mem.indexOf(u8, link_stat, "kind: sym_link\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, link_stat, "symlink_target: sample.txt\n") != null);

    // Missing path.
    const missing_path = try std.fmt.allocPrint(allocator, "{s}/does_not_exist", .{dir_path});
    defer allocator.free(missing_path);
    const missing_stat = try statPath(io, allocator, missing_path, true);
    defer allocator.free(missing_stat);
    const expected_missing = try std.fmt.allocPrint(allocator, "exists: false\npath: {s}\n", .{missing_path});
    defer allocator.free(expected_missing);
    try std.testing.expectEqualStrings(expected_missing, missing_stat);
}
