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
pub fn formatTreeEntry(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    prefix: []const u8,
    is_last: bool,
    name: []const u8,
    is_dir: bool,
    size: ?u64,
) !void {
    // Upper bound: prefix + 4 (connector) + name + 1 ('/') + 30 (" (<u64>.9 GB)") + 1 ('\n').
    try out.ensureUnusedCapacity(allocator, prefix.len + name.len + 36);

    out.appendSliceAssumeCapacity(prefix);
    out.appendSliceAssumeCapacity(if (is_last) "`-- " else "|-- ");
    out.appendSliceAssumeCapacity(name);
    if (is_dir) out.appendAssumeCapacity('/');

    if (size) |sz| {
        var size_buf: [32]u8 = undefined;
        const formatted = formatHumanSize(&size_buf, sz);
        out.appendSliceAssumeCapacity(" (");
        out.appendSliceAssumeCapacity(formatted);
        out.appendAssumeCapacity(')');
    }

    out.appendAssumeCapacity('\n');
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

    var base_dir = if (std.fs.path.isAbsolute(root_dir))
        try Io.Dir.openDirAbsolute(io, root_dir, .{ .iterate = true })
    else
        try Io.Dir.cwd().openDir(io, root_dir, .{ .iterate = true });
    defer base_dir.close(io);

    const is_root_rel = rel_path.len == 0 or std.mem.eql(u8, rel_path, ".");
    var target_dir = if (is_root_rel)
        base_dir
    else
        try base_dir.openDir(io, rel_path, .{ .iterate = true });
    defer if (!is_root_rel) target_dir.close(io);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const header = if (is_root_rel) "." else std.mem.trimEnd(u8, rel_path, "/\\");
    try out.ensureUnusedCapacity(allocator, header.len + 2);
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
    name: []u8,
    kind: Io.File.Kind,

    fn lessThan(_: void, a: DirEntryItem, b: DirEntryItem) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

fn walkDir(
    state: *WalkState,
    dir: Io.Dir,
    depth: usize,
) !void {
    if (state.truncated) return;

    var entries: std.ArrayList(DirEntryItem) = .empty;
    defer {
        for (entries.items) |item| state.allocator.free(item.name);
        entries.deinit(state.allocator);
    }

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

        try entries.append(state.allocator, .{
            .name = try state.allocator.dupe(u8, entry.name),
            .kind = entry.kind,
        });
    }

    std.mem.sort(DirEntryItem, entries.items, {}, DirEntryItem.lessThan);

    for (entries.items, 0..) |item, idx| {
        if (state.entries_emitted >= state.max_entries) {
            state.truncated = true;
            return;
        }

        const is_last = idx + 1 == entries.items.len;
        const is_dir = item.kind == .directory;
        const size: ?u64 = if (state.show_sizes and !is_dir) blk: {
            const st = dir.statFile(state.io, item.name, .{}) catch break :blk null;
            break :blk st.size;
        } else null;

        try formatTreeEntry(
            state.allocator,
            state.out,
            state.prefix.items,
            is_last,
            item.name,
            is_dir,
            size,
        );
        state.entries_emitted += 1;

        if (is_dir and depth < state.max_depth) {
            var sub = dir.openDir(state.io, item.name, .{ .iterate = true }) catch continue;
            defer sub.close(state.io);

            const prev_len = state.prefix.items.len;
            try state.prefix.appendSlice(state.allocator, if (is_last) "    " else "|   ");
            defer state.prefix.shrinkRetainingCapacity(prev_len);

            try walkDir(state, sub, depth + 1);
            if (state.truncated) return;
        }
    }
}

fn formatHumanSize(buf: *[32]u8, bytes: u64) []const u8 {
    const kb: u64 = 1024;
    const mb: u64 = 1024 * 1024;
    const gb: u64 = 1024 * 1024 * 1024;

    if (bytes < kb) {
        return writeDecimalUnit(buf, bytes, null, " B");
    }

    if (bytes < mb) {
        const tenths = (bytes * 10 + (kb / 2)) / kb;
        if (tenths >= 10240) {
            return writeDecimalUnit(buf, 1, 0, " MB");
        }
        return writeDecimalUnit(buf, tenths / 10, @intCast(tenths % 10), " KB");
    }

    if (bytes < gb) {
        const tenths = (bytes * 10 + (mb / 2)) / mb;
        if (tenths >= 10240) {
            return writeDecimalUnit(buf, 1, 0, " GB");
        }
        return writeDecimalUnit(buf, tenths / 10, @intCast(tenths % 10), " MB");
    }

    var whole = bytes / gb;
    const rem = bytes % gb;
    var frac = (rem * 10 + (gb / 2)) / gb;
    if (frac >= 10) {
        whole += 1;
        frac = 0;
    }
    return writeDecimalUnit(buf, whole, @intCast(frac), " GB");
}

fn writeDecimalUnit(buf: *[32]u8, whole: u64, frac: ?u8, unit: []const u8) []const u8 {
    var digits: [20]u8 = undefined;
    var v = whole;
    var d_start: usize = digits.len;
    while (true) {
        d_start -= 1;
        digits[d_start] = @intCast('0' + (v % 10));
        v /= 10;
        if (v == 0) break;
    }

    var pos: usize = 0;
    const whole_slice = digits[d_start..];
    @memcpy(buf[pos .. pos + whole_slice.len], whole_slice);
    pos += whole_slice.len;

    if (frac) |f| {
        buf[pos] = '.';
        buf[pos + 1] = '0' + f;
        pos += 2;
    }

    @memcpy(buf[pos .. pos + unit.len], unit);
    pos += unit.len;
    return buf[0..pos];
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
