//! Bounded ASCII directory tree renderer.
//!
//! Provides a high-throughput ASCII tree line formatter and a deterministic
//! sorted directory walker with depth/entry caps and automatic exclusion of
//! build artifacts, VCS directories, hidden directories, and credential files.

const std = @import("std");
const Io = std.Io;

/// Default maximum recursion depth for `renderTree`.
pub const default_max_depth: usize = 4;
/// Default maximum number of entries rendered by `renderTree`.
pub const default_max_entries: usize = 200;

/// Appends a single formatted ASCII tree line to `out`.
///
/// Format: `<prefix><|-- |`-- ><name>[/][ (<human_size>)]\n`
/// Designed for zero intermediate allocations and minimal overhead.
pub inline fn formatTreeEntry(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    prefix: []const u8,
    is_last: bool,
    name: []const u8,
    is_dir: bool,
    size: ?u64,
) !void {
    // Upper bound: prefix + 4 (connector) + name + 1 ('/') + 30 (" (<u64>.9 GB)") + 1 ('\n').
    const max_len = prefix.len + name.len + 36;
    const len = out.items.len;
    if (out.capacity - len < max_len) {
        @branchHint(.cold);
        try growOut(allocator, out, max_len);
    }

    const base: [*]u8 = out.items.ptr + len;
    copySmall(base, prefix);
    var pos: usize = prefix.len;

    const conn: *const [4]u8 = if (is_last) "`-- " else "|-- ";
    base[pos..][0..4].* = conn.*;
    pos += 4;

    copySmall(base + pos, name);
    pos += name.len;

    if (is_dir) {
        base[pos] = '/';
        pos += 1;
    }

    if (size) |sz| {
        base[pos..][0..2].* = " (".*;
        pos += 2;
        pos += writeHumanSizeSuffix(base + pos, sz);
    } else {
        base[pos] = '\n';
        pos += 1;
    }

    out.items.len = len + pos;
}

noinline fn growOut(allocator: std.mem.Allocator, out: *std.ArrayList(u8), max_len: usize) !void {
    @branchHint(.cold);
    try out.ensureUnusedCapacity(allocator, max_len);
}

inline fn copySmall(dst: [*]u8, src: []const u8) void {
    const n = src.len;
    if (n >= 8 and n <= 16) {
        dst[0..8].* = src[0..8].*;
        dst[n - 8 ..][0..8].* = src[n - 8 ..][0..8].*;
        return;
    }
    if (n < 8) {
        if (n >= 4) {
            dst[0..4].* = src[0..4].*;
            dst[n - 4 ..][0..4].* = src[n - 4 ..][0..4].*;
        } else if (n >= 2) {
            dst[0..2].* = src[0..2].*;
            dst[n - 2 ..][0..2].* = src[n - 2 ..][0..2].*;
        } else if (n == 1) {
            dst[0] = src[0];
        }
        return;
    }
    if (n <= 32) {
        dst[0..16].* = src[0..16].*;
        dst[n - 16 ..][0..16].* = src[n - 16 ..][0..16].*;
        return;
    }
    @memcpy(dst[0..n], src);
}

/// Renders a deterministic, bounded ASCII directory tree rooted at `rel_path`
/// under `root_dir`.
///
/// Automatically skips `.git`, `.zig-cache`, `zig-out`, `node_modules`, `target`,
/// `dist`, `build`, `__pycache__`, hidden directories, and credential files.
pub noinline fn renderTree(
    io: Io,
    allocator: std.mem.Allocator,
    root_dir: []const u8,
    rel_path: []const u8,
    max_depth: usize,
    max_entries: usize,
    show_sizes: bool,
) ![]u8 {
    @branchHint(.cold);

    const depth_limit: usize = if (max_depth == 0) default_max_depth else max_depth;
    const entry_limit: usize = if (max_entries == 0) default_max_entries else max_entries;

    const is_root_rel = rel_path.len == 0 or std.mem.eql(u8, rel_path, ".");
    const is_cwd_root = std.mem.eql(u8, root_dir, ".");

    var target_dir: Io.Dir = undefined;
    if (is_cwd_root and !is_root_rel) {
        target_dir = try Io.Dir.cwd().openDir(io, rel_path, .{ .iterate = true });
    } else {
        var base_dir = if (std.fs.path.isAbsolute(root_dir))
            try Io.Dir.openDirAbsolute(io, root_dir, .{ .iterate = true })
        else
            try Io.Dir.cwd().openDir(io, root_dir, .{ .iterate = true });
        if (is_root_rel) {
            target_dir = base_dir;
        } else {
            defer base_dir.close(io);
            target_dir = try base_dir.openDir(io, rel_path, .{ .iterate = true });
        }
    }
    defer target_dir.close(io);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const header = if (is_root_rel) "." else std.mem.trimEnd(u8, rel_path, "/\\");
    try out.ensureTotalCapacity(allocator, @max(header.len + 2, @as(usize, 4096)));
    out.appendSliceAssumeCapacity(header);
    out.appendSliceAssumeCapacity("/\n");

    var prefix_buf: std.ArrayList(u8) = .empty;
    defer prefix_buf.deinit(allocator);

    var state: WalkState = .{
        .io = io,
        .allocator = allocator,
        .out = &out,
        .prefix = &prefix_buf,
        .max_depth = depth_limit,
        .max_entries = entry_limit,
        .show_sizes = show_sizes,
    };

    try walkDir(&state, target_dir, 1);

    if (state.truncated) {
        try out.appendSlice(allocator, "[truncated]\n");
    }

    return out.toOwnedSlice(allocator);
}

const WalkState = struct {
    io: Io,
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    prefix: *std.ArrayList(u8),
    max_depth: usize,
    max_entries: usize,
    show_sizes: bool,
    entries_emitted: usize = 0,
    truncated: bool = false,
};

const DirEntryItem = struct {
    name_start: u32,
    name_len: u32,
    kind: Io.File.Kind,

    fn lessThan(buf: []const u8, a: DirEntryItem, b: DirEntryItem) bool {
        const an = buf[a.name_start .. a.name_start + a.name_len];
        const bn = buf[b.name_start .. b.name_start + b.name_len];
        return std.mem.order(u8, an, bn) == .lt;
    }
};

fn walkDir(
    state: *WalkState,
    dir: Io.Dir,
    depth: usize,
) !void {
    if (state.truncated) return;

    var entries: std.ArrayList(DirEntryItem) = .empty;
    defer entries.deinit(state.allocator);

    var name_buf: std.ArrayList(u8) = .empty;
    defer name_buf.deinit(state.allocator);

    var it = dir.iterate();
    while (it.next(state.io) catch null) |entry| {
        if (entry.name.len == 0) continue;
        if (entry.kind == .directory) {
            if (shouldSkipDir(entry.name)) continue;
        } else if (entry.kind == .file) {
            if (isCredentialFile(entry.name)) continue;
        } else {
            continue;
        }

        const name_start: u32 = @intCast(name_buf.items.len);
        try name_buf.appendSlice(state.allocator, entry.name);
        try entries.append(state.allocator, .{
            .name_start = name_start,
            .name_len = @intCast(entry.name.len),
            .kind = entry.kind,
        });
    }

    std.mem.sort(DirEntryItem, entries.items, name_buf.items, DirEntryItem.lessThan);

    for (entries.items, 0..) |item, idx| {
        if (state.entries_emitted >= state.max_entries) {
            state.truncated = true;
            return;
        }

        const name = name_buf.items[item.name_start .. item.name_start + item.name_len];
        const is_last = idx + 1 == entries.items.len;
        const is_dir = item.kind == .directory;
        const size: ?u64 = if (state.show_sizes and !is_dir) blk: {
            const st = dir.statFile(state.io, name, .{}) catch break :blk null;
            break :blk st.size;
        } else null;

        try formatTreeEntry(
            state.allocator,
            state.out,
            state.prefix.items,
            is_last,
            name,
            is_dir,
            size,
        );
        state.entries_emitted += 1;

        if (is_dir and depth < state.max_depth) {
            var sub = dir.openDir(state.io, name, .{ .iterate = true }) catch continue;
            defer sub.close(state.io);

            const prev_len = state.prefix.items.len;
            try state.prefix.appendSlice(state.allocator, if (is_last) "    " else "|   ");
            defer state.prefix.shrinkRetainingCapacity(prev_len);

            try walkDir(state, sub, depth + 1);
            if (state.truncated) return;
        }
    }
}

const digit_pairs: [200]u8 = blk: {
    var tbl: [200]u8 = undefined;
    for (0..100) |i| {
        tbl[i * 2] = @intCast('0' + (i / 10));
        tbl[i * 2 + 1] = @intCast('0' + (i % 10));
    }
    break :blk tbl;
};

inline fn writeSmallUint(dst: [*]u8, v: u16) usize {
    if (v < 10) {
        dst[0] = @intCast('0' + v);
        return 1;
    }
    if (v < 100) {
        const idx: usize = @as(usize, v) * 2;
        dst[0..2].* = digit_pairs[idx..][0..2].*;
        return 2;
    }
    if (v < 1000) {
        const q: u16 = v / 100;
        const r: usize = @as(usize, v - q * 100) * 2;
        dst[0] = @intCast('0' + q);
        dst[1..3].* = digit_pairs[r..][0..2].*;
        return 3;
    }
    // 1000..1023
    const r: usize = @as(usize, v - 1000) * 2;
    dst[0..2].* = "10".*;
    dst[2..4].* = digit_pairs[r..][0..2].*;
    return 4;
}

fn writeU64(dst: [*]u8, value: u64) usize {
    var digits: [20]u8 = undefined;
    var v = value;
    var d_start: usize = digits.len;
    while (true) {
        d_start -= 1;
        digits[d_start] = @intCast('0' + (v % 10));
        v /= 10;
        if (v == 0) break;
    }
    const len = digits.len - d_start;
    @memcpy(dst[0..len], digits[d_start..]);
    return len;
}

noinline fn writeGbSuffix(dst: [*]u8, bytes: u64) usize {
    @branchHint(.cold);
    const gb: u64 = 1024 * 1024 * 1024;
    var whole = bytes >> 30;
    const rem = bytes & (gb - 1);
    var frac = (rem * 10 + (gb / 2)) >> 30;
    if (frac >= 10) {
        whole += 1;
        frac = 0;
    }
    const p = if (whole < 1024) writeSmallUint(dst, @intCast(whole)) else writeU64(dst, whole);
    dst[p] = '.';
    dst[p + 1] = @intCast('0' + frac);
    dst[p + 2 ..][0..5].* = " GB)\n".*;
    return p + 7;
}

inline fn writeHumanSizeSuffix(dst: [*]u8, bytes: u64) usize {
    const kb: u64 = 1024;
    const mb: u64 = 1024 * 1024;
    const gb: u64 = 1024 * 1024 * 1024;

    if (bytes < kb) {
        const p = writeSmallUint(dst, @intCast(bytes));
        dst[p..][0..4].* = " B)\n".*;
        return p + 4;
    }

    if (bytes < mb) {
        const tenths: u16 = @intCast((bytes * 10 + (kb / 2)) >> 10);
        if (tenths >= 10240) {
            dst[0..8].* = "1.0 MB)\n".*;
            return 8;
        }
        const whole: u16 = tenths / 10;
        const frac: u8 = @intCast(tenths - whole * 10);
        const p = writeSmallUint(dst, whole);
        dst[p] = '.';
        dst[p + 1] = '0' + frac;
        dst[p + 2 ..][0..5].* = " KB)\n".*;
        return p + 7;
    }

    if (bytes < gb) {
        const tenths: u16 = @intCast((bytes * 10 + (mb / 2)) >> 20);
        if (tenths >= 10240) {
            dst[0..8].* = "1.0 GB)\n".*;
            return 8;
        }
        const whole: u16 = tenths / 10;
        const frac: u8 = @intCast(tenths - whole * 10);
        const p = writeSmallUint(dst, whole);
        dst[p] = '.';
        dst[p + 1] = '0' + frac;
        dst[p + 2 ..][0..5].* = " MB)\n".*;
        return p + 7;
    }

    return writeGbSuffix(dst, bytes);
}

fn shouldSkipDir(name: []const u8) bool {
    if (name.len == 0) return true;
    if (name[0] == '.') return true;
    return std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, "node_modules") or
        std.mem.eql(u8, name, "target") or
        std.mem.eql(u8, name, "dist") or
        std.mem.eql(u8, name, "build") or
        std.mem.eql(u8, name, "__pycache__");
}

fn isCredentialFile(name: []const u8) bool {
    if (std.mem.eql(u8, name, ".env") or
        std.mem.startsWith(u8, name, ".env.") or
        std.mem.eql(u8, name, "id_rsa") or
        std.mem.eql(u8, name, "id_ed25519") or
        std.mem.eql(u8, name, ".secrets") or
        std.mem.eql(u8, name, ".ssh"))
    {
        return true;
    }
    if (std.ascii.endsWithIgnoreCase(name, ".pem") or
        std.ascii.endsWithIgnoreCase(name, ".key"))
    {
        return true;
    }
    return false;
}

test "formatTreeEntry formats dirs, files, and human sizes" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    try formatTreeEntry(std.testing.allocator, &out, "", false, "src", true, null);
    try formatTreeEntry(std.testing.allocator, &out, "|   ", false, "main.zig", false, 4300);
    try formatTreeEntry(std.testing.allocator, &out, "|   ", true, "tiny.txt", false, 512);
    try formatTreeEntry(std.testing.allocator, &out, "", true, "blob.bin", false, 1572864);

    const expected =
        \\|-- src/
        \\|   |-- main.zig (4.2 KB)
        \\|   `-- tiny.txt (512 B)
        \\`-- blob.bin (1.5 MB)
        \\
    ;
    try std.testing.expectEqualStrings(expected, out.items);

    // Edge cases: B/KB/MB/GB boundaries, rounding rollovers, large GB, and >32-byte names/prefixes.
    out.clearRetainingCapacity();
    const long_prefix = "|   |   |   |   |   |   |   |   |   "; // 36 bytes
    const long_name = "very_long_component_filename_exceeding_32_bytes.zig";
    try formatTreeEntry(std.testing.allocator, &out, "", false, "a", false, 0);
    try formatTreeEntry(std.testing.allocator, &out, "x", false, "ab", false, 99);
    try formatTreeEntry(std.testing.allocator, &out, "xy", false, "abc", false, 1023);
    try formatTreeEntry(std.testing.allocator, &out, "xyz", false, "abcd", false, 1024);
    try formatTreeEntry(std.testing.allocator, &out, "", false, "roll_mb", false, 1024 * 1024 - 1);
    try formatTreeEntry(std.testing.allocator, &out, "", false, "roll_gb", false, 1024 * 1024 * 1024 - 1);
    try formatTreeEntry(std.testing.allocator, &out, long_prefix, true, long_name, false, 1500 * 1024 * 1024 * 1024);

    const expected_edges =
        \\|-- a (0 B)
        \\x|-- ab (99 B)
        \\xy|-- abc (1023 B)
        \\xyz|-- abcd (1.0 KB)
        \\|-- roll_mb (1.0 MB)
        \\|-- roll_gb (1.0 GB)
        \\|   |   |   |   |   |   |   |   |   `-- very_long_component_filename_exceeding_32_bytes.zig (1500.0 GB)
        \\
    ;
    try std.testing.expectEqualStrings(expected_edges, out.items);
}

test "renderTree handles nested dirs, skips, depth limit, entry cap, and sizes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = "hello" });
    try tmp.dir.createDirPath(io, "src/sub/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub fn main() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/mod.zig", .data = "pub const x = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sub/deep/leaf.zig", .data = "pub const y = 2;\n" });

    // Skipped dirs & credential files.
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.createDirPath(io, "node_modules/pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/pkg/index.js", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "SECRET=1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tls.pem", .data = "CERT" });
    try tmp.dir.writeFile(io, .{ .sub_path = "id_ed25519", .data = "KEY" });

    // Full tree without sizes.
    const full = try renderTree(io, std.testing.allocator, root_path, ".", 4, 200, false);
    defer std.testing.allocator.free(full);
    const expected_full =
        \\./
        \\|-- README.md
        \\`-- src/
        \\    |-- main.zig
        \\    `-- sub/
        \\        |-- deep/
        \\        |   `-- leaf.zig
        \\        `-- mod.zig
        \\
    ;
    try std.testing.expectEqualStrings(expected_full, full);

    // Depth limit = 2 stops before descending into src/sub/.
    const shallow = try renderTree(io, std.testing.allocator, root_path, ".", 2, 200, false);
    defer std.testing.allocator.free(shallow);
    const expected_shallow =
        \\./
        \\|-- README.md
        \\`-- src/
        \\    |-- main.zig
        \\    `-- sub/
        \\
    ;
    try std.testing.expectEqualStrings(expected_shallow, shallow);

    // Entry cap = 3 truncates cleanly.
    const capped = try renderTree(io, std.testing.allocator, root_path, ".", 4, 3, false);
    defer std.testing.allocator.free(capped);
    const expected_capped =
        \\./
        \\|-- README.md
        \\`-- src/
        \\    |-- main.zig
        \\[truncated]
        \\
    ;
    try std.testing.expectEqualStrings(expected_capped, capped);

    // Subdirectory rel_path with sizes enabled.
    const sized = try renderTree(io, std.testing.allocator, root_path, "src", 2, 200, true);
    defer std.testing.allocator.free(sized);
    const expected_sized =
        \\src/
        \\|-- main.zig (22 B)
        \\`-- sub/
        \\    |-- deep/
        \\    `-- mod.zig (17 B)
        \\
    ;
    try std.testing.expectEqualStrings(expected_sized, sized);
}
