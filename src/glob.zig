//! Fast recursive file finder with `*`, `?`, and `**` glob matching.
//!
//! Provides a zero-allocation, non-backtracking iterative glob matcher
//! designed for high throughput, plus a bounded recursive directory walker
//! that automatically skips build artifacts, VCS directories, hidden
//! directories, and credential files.

const std = @import("std");
const Io = std.Io;

/// Default maximum number of file paths returned by `findFiles`.
pub const default_max_results: usize = 200;
/// Hard upper bound on results returned by `findFiles`.
pub const max_allowed_results: usize = 2000;

/// Maximum recursion depth for `findFiles`.
const max_walk_depth: usize = 12;

/// Matches `path` against a glob `pattern` supporting:
/// - `*`: zero or more characters except `/`
/// - `?`: any single character except `/`
/// - `**`: zero or more path segments including `/`
///
/// Iterative, allocation-free, and immune to exponential backtracking.
pub fn matchGlob(pattern: []const u8, path: []const u8) bool {
    // Fast paths for the most common coding-agent globs (`**/*.ext`, `dir/**`,
    // `dir/**/*.ext`) to avoid per-byte scalar wildcard dispatch.
    if (std.mem.startsWith(u8, pattern, "**/*")) {
        const suffix = pattern[4..];
        if (std.mem.indexOfAny(u8, suffix, "*?/") == null) {
            return std.mem.endsWith(u8, path, suffix);
        }
    } else if (std.mem.indexOf(u8, pattern, "/**")) |dstar_idx| {
        const prefix = pattern[0..dstar_idx];
        if (std.mem.indexOfAny(u8, prefix, "*?") == null) {
            const rest = pattern[dstar_idx + 3 ..];
            if (rest.len == 0) {
                return path.len > prefix.len and path[prefix.len] == '/' and std.mem.startsWith(u8, path, prefix);
            }
            if (std.mem.startsWith(u8, rest, "/*")) {
                const suffix = rest[2..];
                if (std.mem.indexOfAny(u8, suffix, "*?/") == null) {
                    return path.len > prefix.len and
                        path[prefix.len] == '/' and
                        std.mem.startsWith(u8, path, prefix) and
                        std.mem.endsWith(u8, path[prefix.len + 1 ..], suffix);
                }
            }
        }
    }

    const none = std.math.maxInt(usize);

    var p: usize = 0;
    var s: usize = 0;

    // Backtrack checkpoint for single `*` (cannot cross `/`).
    var star_p: usize = none;
    var star_s: usize = 0;

    // Backtrack checkpoint for `**` (can cross `/`).
    var dstar_p: usize = none;
    var dstar_s: usize = 0;
    // True when `**` was followed by `/` (`**/`), meaning each backtrack step
    // must advance past the next `/` segment boundary rather than by 1 byte.
    var dstar_segment: bool = false;

    while (s < path.len) {
        if (p < pattern.len) {
            const pc = pattern[p];
            if (pc == '*') {
                if (p + 1 < pattern.len and pattern[p + 1] == '*') {
                    // Collapse consecutive `*` (e.g. `***` -> `**`).
                    p += 2;
                    while (p < pattern.len and pattern[p] == '*') : (p += 1) {}

                    if (p < pattern.len and pattern[p] == '/') {
                        // `**/` matches zero or more whole path segments.
                        p += 1;
                        dstar_p = p;
                        dstar_s = s;
                        dstar_segment = true;
                        star_p = none;
                        continue;
                    }

                    // Trailing `**` matches everything remaining immediately.
                    if (p == pattern.len) return true;

                    // Mid-segment `**` matches any characters including `/`.
                    dstar_p = p;
                    dstar_s = s;
                    dstar_segment = false;
                    star_p = none;
                    continue;
                }

                // Single `*`: matches zero or more non-`/` characters.
                p += 1;
                star_p = p;
                star_s = s;
                continue;
            }

            if (pc == '?') {
                if (path[s] != '/') {
                    p += 1;
                    s += 1;
                    continue;
                }
            } else if (pc == path[s]) {
                p += 1;
                s += 1;
                continue;
            }
        }

        // Mismatch: first try advancing the active single `*` (without crossing `/`).
        if (star_p != none and path[star_s] != '/') {
            star_s += 1;
            s = star_s;
            p = star_p;
            continue;
        }
        star_p = none;

        // Otherwise try advancing the active `**`.
        if (dstar_p != none) {
            if (dstar_segment) {
                const slash = std.mem.indexOfScalarPos(u8, path, dstar_s, '/') orelse return false;
                dstar_s = slash + 1;
            } else {
                dstar_s += 1;
            }
            s = dstar_s;
            p = dstar_p;
            continue;
        }

        return false;
    }

    // Consume any remaining wildcards at the end of `pattern` that can match empty.
    while (p < pattern.len and pattern[p] == '*') {
        if (p + 1 < pattern.len and pattern[p + 1] == '*') {
            p += 2;
            while (p < pattern.len and pattern[p] == '*') : (p += 1) {}
            if (p < pattern.len and pattern[p] == '/') {
                p += 1;
            }
        } else {
            p += 1;
        }
    }

    return p == pattern.len;
}

/// Recursively finds files under `root_dir` whose relative paths match `pattern`.
///
/// Automatically skips `.git`, `.zig-cache`, `zig-out`, `node_modules`, `target`,
/// `dist`, `build`, `__pycache__`, hidden directories, and credential filenames.
/// Sorts matched relative paths lexicographically and joins them with `\n`,
/// appending `\n[truncated]` when results exceed `max_results`.
pub noinline fn findFiles(
    io: Io,
    allocator: std.mem.Allocator,
    root_dir: []const u8,
    pattern: []const u8,
    max_results: usize,
) ![]u8 {
    @branchHint(.cold);

    const effective_cap: usize = if (max_results == 0)
        default_max_results
    else
        @min(max_results, max_allowed_results);

    const norm_pattern = if (std.mem.startsWith(u8, pattern, "./"))
        pattern[2..]
    else
        pattern;

    var base_dir = if (std.fs.path.isAbsolute(root_dir))
        try Io.Dir.openDirAbsolute(io, root_dir, .{ .iterate = true })
    else
        try Io.Dir.cwd().openDir(io, root_dir, .{ .iterate = true });
    defer base_dir.close(io);

    var matches: std.ArrayList([]u8) = .empty;
    defer {
        for (matches.items) |m| allocator.free(m);
        matches.deinit(allocator);
    }

    var state: WalkState = .{
        .io = io,
        .allocator = allocator,
        .pattern = norm_pattern,
        .max_results = effective_cap,
        .matches = &matches,
    };

    try walkDir(&state, base_dir, "", 0);

    std.mem.sort([]u8, matches.items, {}, lessThanSlice);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var total_len: usize = 0;
    for (matches.items, 0..) |m, idx| {
        if (idx > 0) total_len += 1;
        total_len += m.len;
    }
    if (state.truncated) total_len += "\n[truncated]".len;

    try out.ensureTotalCapacity(allocator, total_len);
    for (matches.items, 0..) |m, idx| {
        if (idx > 0) out.appendAssumeCapacity('\n');
        out.appendSliceAssumeCapacity(m);
    }
    if (state.truncated) {
        out.appendSliceAssumeCapacity("\n[truncated]");
    }

    return out.toOwnedSlice(allocator);
}

const WalkState = struct {
    io: Io,
    allocator: std.mem.Allocator,
    pattern: []const u8,
    max_results: usize,
    matches: *std.ArrayList([]u8),
    truncated: bool = false,
};

const DirEntryItem = struct {
    name: []u8,
    kind: Io.File.Kind,

    fn lessThan(_: void, a: DirEntryItem, b: DirEntryItem) bool {
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

fn lessThanSlice(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn walkDir(
    state: *WalkState,
    dir: Io.Dir,
    rel_prefix: []const u8,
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

    for (entries.items) |item| {
        if (state.truncated) return;

        const rel_path = if (rel_prefix.len == 0)
            try state.allocator.dupe(u8, item.name)
        else
            try std.fmt.allocPrint(state.allocator, "{s}/{s}", .{ rel_prefix, item.name });

        if (item.kind == .file) {
            if (matchGlob(state.pattern, rel_path)) {
                if (state.matches.items.len >= state.max_results) {
                    state.allocator.free(rel_path);
                    state.truncated = true;
                    return;
                }
                try state.matches.append(state.allocator, rel_path);
            } else {
                state.allocator.free(rel_path);
            }
        } else if (item.kind == .directory) {
            defer state.allocator.free(rel_path);
            if (depth >= max_walk_depth) continue;

            var sub = dir.openDir(state.io, item.name, .{ .iterate = true }) catch continue;
            defer sub.close(state.io);

            try walkDir(state, sub, rel_path, depth + 1);
        } else {
            state.allocator.free(rel_path);
        }
    }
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

test "matchGlob basic wildcards" {
    try std.testing.expect(matchGlob("*.zig", "main.zig"));
    try std.testing.expect(matchGlob("*.zig", ".zig"));
    try std.testing.expect(!matchGlob("*.zig", "src/main.zig"));
    try std.testing.expect(!matchGlob("*.zig", "main.zig.bak"));

    try std.testing.expect(matchGlob("a?c.txt", "abc.txt"));
    try std.testing.expect(matchGlob("a?c.txt", "a1c.txt"));
    try std.testing.expect(!matchGlob("a?c.txt", "a/c.txt"));
    try std.testing.expect(!matchGlob("a?c.txt", "ac.txt"));
    try std.testing.expect(!matchGlob("a?c.txt", "abbc.txt"));
}

test "matchGlob globstar patterns" {
    try std.testing.expect(matchGlob("src/**/*.zig", "src/main.zig"));
    try std.testing.expect(matchGlob("src/**/*.zig", "src/a/main.zig"));
    try std.testing.expect(matchGlob("src/**/*.zig", "src/a/b/c/main.zig"));
    try std.testing.expect(!matchGlob("src/**/*.zig", "src/a/main.rs"));
    try std.testing.expect(!matchGlob("src/**/*.zig", "other/main.zig"));
    try std.testing.expect(!matchGlob("src/**/*.zig", "srcx/main.zig"));

    try std.testing.expect(matchGlob("**/*.zig", "main.zig"));
    try std.testing.expect(matchGlob("**/*.zig", "src/main.zig"));
    try std.testing.expect(matchGlob("**/*.zig", "a/b/c/main.zig"));
    try std.testing.expect(!matchGlob("**/*.zig", "src/main.rs"));

    try std.testing.expect(matchGlob("**", ""));
    try std.testing.expect(matchGlob("**", "main.zig"));
    try std.testing.expect(matchGlob("**", "a/b/c/d.txt"));

    try std.testing.expect(matchGlob("src/**", "src/a"));
    try std.testing.expect(matchGlob("src/**", "src/a/b/c"));
    try std.testing.expect(!matchGlob("src/**", "src"));
}

test "matchGlob edge cases and non-backtracking" {
    try std.testing.expect(matchGlob("", ""));
    try std.testing.expect(!matchGlob("", "a"));
    try std.testing.expect(matchGlob("*", ""));
    try std.testing.expect(!matchGlob("*", "a/b"));
    try std.testing.expect(matchGlob("foo/**/bar", "foo/bar"));
    try std.testing.expect(matchGlob("foo/**/bar", "foo/x/bar"));
    try std.testing.expect(!matchGlob("foo/**/bar", "foo/xbar"));
    try std.testing.expect(matchGlob("a/**/*_test.zig", "a/foo_test/bar_test.zig"));
    try std.testing.expect(!matchGlob("a/**/*_test.zig", "a/foo_test/bar.zig"));
    try std.testing.expect(matchGlob("**/a/**/b", "x/a/y/a/b"));
    try std.testing.expect(matchGlob("a*b*c*d", "axxbxxcxxd"));
    try std.testing.expect(!matchGlob("a*a*a*a*a*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaac"));
}

test "findFiles walks temp dir with skips, sorting, and truncation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    try tmp.dir.writeFile(io, .{ .sub_path = "root.zig", .data = "" });
    try tmp.dir.createDirPath(io, "src/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/b.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/nested/c.zig", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/readme.md", .data = "" });

    // Skipped directories.
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/config.zig", .data = "" });
    try tmp.dir.createDirPath(io, "node_modules/pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules/pkg/index.zig", .data = "" });
    try tmp.dir.createDirPath(io, "zig-out/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "zig-out/bin/app.zig", .data = "" });
    try tmp.dir.createDirPath(io, ".hidden");
    try tmp.dir.writeFile(io, .{ .sub_path = ".hidden/secret.zig", .data = "" });

    // Skipped credential files.
    try tmp.dir.writeFile(io, .{ .sub_path = ".env", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".env.local", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "server.pem", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "private.key", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "id_rsa", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "id_ed25519", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".secrets", .data = "" });

    // Recursive glob match.
    const all_zig = try findFiles(io, std.testing.allocator, root_path, "**/*.zig", 50);
    defer std.testing.allocator.free(all_zig);
    try std.testing.expectEqualStrings(
        "root.zig\nsrc/a.zig\nsrc/b.zig\nsrc/nested/c.zig",
        all_zig,
    );

    // Top-level only glob.
    const top_zig = try findFiles(io, std.testing.allocator, root_path, "*.zig", 50);
    defer std.testing.allocator.free(top_zig);
    try std.testing.expectEqualStrings("root.zig", top_zig);

    // Wildcard `**` still excludes credential files and skipped dirs.
    const all_files = try findFiles(io, std.testing.allocator, root_path, "**", 50);
    defer std.testing.allocator.free(all_files);
    try std.testing.expectEqualStrings(
        "root.zig\nsrc/a.zig\nsrc/b.zig\nsrc/nested/c.zig\nsrc/readme.md",
        all_files,
    );

    // Truncation when capped.
    const capped = try findFiles(io, std.testing.allocator, root_path, "**/*.zig", 2);
    defer std.testing.allocator.free(capped);
    try std.testing.expectEqualStrings("root.zig\nsrc/a.zig\n[truncated]", capped);
}
