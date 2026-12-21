//! Native filesystem operations (`mv`, `cp`, `rm`, `mkdir`) without spawning `/bin/sh`.
//!
//! Standalone leaf module importing only `std`.

const std = @import("std");
const builtin = @import("builtin");

/// Maximum number of bytes copied by a single `cp` operation (64 MiB).
pub const max_copy_bytes: u64 = 64 * 1024 * 1024;

/// Stack buffer size used for streaming file copies (64 KiB).
const copy_chunk_bytes: usize = 64 * 1024;

pub const Op = enum { mv, cp, rm, mkdir };

pub const Options = struct {
    op: Op,
    path: []const u8,
    dest: ?[]const u8 = null,
    recursive: bool = false,
};

/// Validates a filesystem path before executing an operation.
///
/// Rejects empty paths, paths containing NUL bytes, root-only paths (`/`),
/// and dot/parent directory shorthands (`.` and `..`, including with trailing slashes).
pub fn validatePath(path: []const u8) bool {
    if (path.len == 0) return false;

    const first = path[0];
    if (first == '/' or first == '.') {
        var end = path.len;
        while (end > 0 and path[end - 1] == '/') : (end -= 1) {}
        // All-slash paths like "/" or "///" trim to empty.
        if (end == 0) return false;
        if (end == 1 and first == '.') return false;
        if (end == 2 and first == '.' and path[1] == '.') return false;
    }

    if (path.len >= 16) {
        const Vec = @Vector(16, u8);
        const zero: Vec = @splat(0);
        var acc: Vec = path[0..16].*;
        var i: usize = 16;
        while (i + 32 <= path.len) : (i += 32) {
            const c0: Vec = path[i..][0..16].*;
            const c1: Vec = path[i + 16 ..][0..16].*;
            acc = @min(acc, @min(c0, c1));
        }
        if (i + 16 <= path.len) {
            const c: Vec = path[i..][0..16].*;
            acc = @min(acc, c);
            i += 16;
        }
        if (i < path.len) {
            const tail: Vec = path[path.len - 16 ..][0..16].*;
            acc = @min(acc, tail);
        }
        const mask: u16 = @bitCast(acc == zero);
        return mask == 0;
    }

    if (path.len >= 8) {
        const Vec8 = @Vector(8, u8);
        const zero8: Vec8 = @splat(0);
        const a: Vec8 = path[0..8].*;
        const b: Vec8 = path[path.len - 8 ..][0..8].*;
        const mask: u8 = @bitCast(@min(a, b) == zero8);
        return mask == 0;
    }

    for (path) |b| {
        if (b == 0) return false;
    }
    return true;
}

/// Ensures the parent directory of `path` exists, if `path` has a non-root parent.
fn ensureParentDir(io: std.Io, cwd: std.Io.Dir, path: []const u8) !void {
    const parent = std.fs.path.dirname(path) orelse return;
    if (parent.len == 0 or std.mem.eql(u8, parent, ".") or std.mem.eql(u8, parent, "/")) return;
    try cwd.createDirPath(io, parent);
}

/// Executes a native filesystem operation (`mkdir`, `mv`, `cp`, or `rm`) and
/// returns a heap-allocated human-readable status message owned by the caller.
pub noinline fn run(io: std.Io, allocator: std.mem.Allocator, opts: Options) ![]u8 {
    @branchHint(.cold);

    if (!validatePath(opts.path)) return error.InvalidPath;

    const cwd = std.Io.Dir.cwd();

    switch (opts.op) {
        .mkdir => {
            try cwd.createDirPath(io, opts.path);
            return std.fmt.allocPrint(allocator, "ok: mkdir {s}", .{opts.path});
        },
        .mv => {
            const dest = opts.dest orelse return error.MissingDestination;
            if (!validatePath(dest)) return error.InvalidPath;

            cwd.rename(opts.path, cwd, dest, io) catch |err| switch (err) {
                error.FileNotFound => {
                    try ensureParentDir(io, cwd, dest);
                    try cwd.rename(opts.path, cwd, dest, io);
                },
                else => return err,
            };
            return std.fmt.allocPrint(allocator, "ok: mv {s} -> {s}", .{ opts.path, dest });
        },
        .cp => {
            const dest = opts.dest orelse return error.MissingDestination;
            if (!validatePath(dest)) return error.InvalidPath;

            var src_file = try cwd.openFile(io, opts.path, .{});
            defer src_file.close(io);

            const st = try src_file.stat(io);
            if (st.size > max_copy_bytes) return error.FileTooLarge;

            var dst_file = cwd.createFile(io, dest, .{ .truncate = true }) catch |err| switch (err) {
                error.FileNotFound => blk: {
                    try ensureParentDir(io, cwd, dest);
                    break :blk try cwd.createFile(io, dest, .{ .truncate = true });
                },
                else => return err,
            };
            var dst_closed = false;
            defer if (!dst_closed) dst_file.close(io);

            var total: u64 = 0;

            if (builtin.os.tag == .linux) {
                while (true) {
                    const remaining: usize = @intCast(max_copy_bytes + 1 - total);
                    const rc = std.os.linux.copy_file_range(src_file.handle, null, dst_file.handle, null, remaining, 0);
                    switch (std.os.linux.errno(rc)) {
                        .SUCCESS => {
                            if (rc == 0) {
                                return std.fmt.allocPrint(allocator, "ok: cp {s} -> {s} ({d} bytes)", .{ opts.path, dest, total });
                            }
                            total += rc;
                            if (total > max_copy_bytes) {
                                dst_file.close(io);
                                dst_closed = true;
                                cwd.deleteFile(io, dest) catch {};
                                return error.FileTooLarge;
                            }
                        },
                        .INTR => continue,
                        else => break,
                    }
                }
            }

            var buf: [copy_chunk_bytes]u8 = undefined;
            while (true) {
                var bufs = [_][]u8{&buf};
                const n = src_file.readStreaming(io, &bufs) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                if (n == 0) break;
                total += n;
                if (total > max_copy_bytes) {
                    dst_file.close(io);
                    dst_closed = true;
                    cwd.deleteFile(io, dest) catch {};
                    return error.FileTooLarge;
                }
                try dst_file.writeStreamingAll(io, buf[0..n]);
            }

            return std.fmt.allocPrint(allocator, "ok: cp {s} -> {s} ({d} bytes)", .{ opts.path, dest, total });
        },
        .rm => {
            if (opts.recursive) {
                try cwd.deleteTree(io, opts.path);
            } else {
                try cwd.deleteFile(io, opts.path);
            }
            return std.fmt.allocPrint(allocator, "ok: rm {s}", .{opts.path});
        },
    }
}

test "validatePath rejects unsafe and malformed paths and accepts valid paths" {
    try std.testing.expect(!validatePath(""));
    try std.testing.expect(!validatePath("."));
    try std.testing.expect(!validatePath("./"));
    try std.testing.expect(!validatePath(".."));
    try std.testing.expect(!validatePath("../"));
    try std.testing.expect(!validatePath("/"));
    try std.testing.expect(!validatePath("///"));
    try std.testing.expect(!validatePath("foo\x00bar"));
    try std.testing.expect(!validatePath("\x00"));

    try std.testing.expect(validatePath("file.txt"));
    try std.testing.expect(validatePath("./sub/file.txt"));
    try std.testing.expect(validatePath("/tmp/microagent/file.txt"));
    try std.testing.expect(validatePath("dir/sub/"));
    try std.testing.expect(validatePath(".hidden"));
    try std.testing.expect(validatePath("..hidden"));

    // SIMD boundary coverage: valid paths and single NUL at every position across lengths 1..70.
    var buf: [70]u8 = undefined;
    @memset(&buf, 'a');
    for (1..buf.len + 1) |len| {
        try std.testing.expect(validatePath(buf[0..len]));
        for (0..len) |nul_pos| {
            buf[nul_pos] = 0;
            try std.testing.expect(!validatePath(buf[0..len]));
            buf[nul_pos] = 'a';
        }
    }
}

test "run mkdir, cp, mv, and rm end-to-end in tmpDir" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    // 1. mkdir nested directory
    const nested_dir = try std.fmt.allocPrint(allocator, "{s}/a/b/c", .{dir_path});
    defer allocator.free(nested_dir);

    const mkdir_msg = try run(io, allocator, .{ .op = .mkdir, .path = nested_dir });
    defer allocator.free(mkdir_msg);
    const expected_mkdir = try std.fmt.allocPrint(allocator, "ok: mkdir {s}", .{nested_dir});
    defer allocator.free(expected_mkdir);
    try std.testing.expectEqualStrings(expected_mkdir, mkdir_msg);

    const dir_stat = try tmp.dir.statFile(io, "a/b/c", .{});
    try std.testing.expectEqual(std.Io.File.Kind.directory, dir_stat.kind);

    // 2. cp across chunks (> 16 KiB) creating destination parent dirs
    const src_path = try std.fmt.allocPrint(allocator, "{s}/a/b/c/source.bin", .{dir_path});
    defer allocator.free(src_path);
    const cp_dest = try std.fmt.allocPrint(allocator, "{s}/copied/deep/dest.bin", .{dir_path});
    defer allocator.free(cp_dest);

    const payload = try allocator.alloc(u8, 40 * 1024 + 123);
    defer allocator.free(payload);
    for (payload, 0..) |*b, idx| {
        b.* = @truncate(idx *% 31 +% 7);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/c/source.bin", .data = payload });

    const cp_msg = try run(io, allocator, .{ .op = .cp, .path = src_path, .dest = cp_dest });
    defer allocator.free(cp_msg);
    const expected_cp = try std.fmt.allocPrint(
        allocator,
        "ok: cp {s} -> {s} ({d} bytes)",
        .{ src_path, cp_dest, payload.len },
    );
    defer allocator.free(expected_cp);
    try std.testing.expectEqualStrings(expected_cp, cp_msg);

    const copied_bytes = try tmp.dir.readFileAlloc(io, "copied/deep/dest.bin", allocator, .limited(64 * 1024));
    defer allocator.free(copied_bytes);
    try std.testing.expectEqualSlices(u8, payload, copied_bytes);

    // 3. mv creating destination parent dirs
    const mv_dest = try std.fmt.allocPrint(allocator, "{s}/moved/sub/final.bin", .{dir_path});
    defer allocator.free(mv_dest);

    const mv_msg = try run(io, allocator, .{ .op = .mv, .path = cp_dest, .dest = mv_dest });
    defer allocator.free(mv_msg);
    const expected_mv = try std.fmt.allocPrint(allocator, "ok: mv {s} -> {s}", .{ cp_dest, mv_dest });
    defer allocator.free(expected_mv);
    try std.testing.expectEqualStrings(expected_mv, mv_msg);

    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "copied/deep/dest.bin", .{}));
    const moved_bytes = try tmp.dir.readFileAlloc(io, "moved/sub/final.bin", allocator, .limited(64 * 1024));
    defer allocator.free(moved_bytes);
    try std.testing.expectEqualSlices(u8, payload, moved_bytes);

    // 4. rm single file
    const rm_file_msg = try run(io, allocator, .{ .op = .rm, .path = mv_dest });
    defer allocator.free(rm_file_msg);
    const expected_rm_file = try std.fmt.allocPrint(allocator, "ok: rm {s}", .{mv_dest});
    defer allocator.free(expected_rm_file);
    try std.testing.expectEqualStrings(expected_rm_file, rm_file_msg);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "moved/sub/final.bin", .{}));

    // 5. rm recursive directory tree
    const tree_root = try std.fmt.allocPrint(allocator, "{s}/a", .{dir_path});
    defer allocator.free(tree_root);
    const rm_tree_msg = try run(io, allocator, .{ .op = .rm, .path = tree_root, .recursive = true });
    defer allocator.free(rm_tree_msg);
    const expected_rm_tree = try std.fmt.allocPrint(allocator, "ok: rm {s}", .{tree_root});
    defer allocator.free(expected_rm_tree);
    try std.testing.expectEqualStrings(expected_rm_tree, rm_tree_msg);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "a", .{}));
}

test "run rejects invalid paths and missing destinations" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    // Dangerous rm paths must be refused.
    for ([_][]const u8{ "", ".", "./", "..", "../", "/", "///", "bad\x00path" }) |bad| {
        try std.testing.expectError(error.InvalidPath, run(io, allocator, .{
            .op = .rm,
            .path = bad,
            .recursive = true,
        }));
    }

    // Missing destination for mv and cp.
    try std.testing.expectError(error.MissingDestination, run(io, allocator, .{
        .op = .mv,
        .path = "some_file",
    }));
    try std.testing.expectError(error.MissingDestination, run(io, allocator, .{
        .op = .cp,
        .path = "some_file",
    }));

    // Invalid destination for mv and cp.
    try std.testing.expectError(error.InvalidPath, run(io, allocator, .{
        .op = .mv,
        .path = "some_file",
        .dest = "/",
    }));
    try std.testing.expectError(error.InvalidPath, run(io, allocator, .{
        .op = .cp,
        .path = "some_file",
        .dest = "dest\x00bad",
    }));
}
