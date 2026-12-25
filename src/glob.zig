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

/// Precompiled glob pattern for high-throughput repeated matching and
/// directory-prefix pruning during recursive walks.
pub const CompiledGlob = union(enum) {
    /// Matches any path (e.g. `**`, `**/*`).
    any_all,
    /// Exact literal match with no wildcards (e.g. `src/main.zig`).
    exact: []const u8,
    /// Matches any path ending with `suffix` (e.g. `**/*.zig` -> `.zig`).
    ext_any: []const u8,
    /// Matches `<prefix>/**/*<suffix>` (e.g. `src/**/*.zig`).
    prefix_ext: struct {
        prefix: []const u8,
        suffix: []const u8,
    },
    /// Matches any path under `<prefix>/` (e.g. `src/**`, `src/**/*`).
    prefix_only: []const u8,
    /// Top-level single-segment suffix match `*<suffix>` (e.g. `*.zig`).
    suffix_only: []const u8,
    /// General non-backtracking wildcard pattern.
    general: []const u8,

    /// Returns true if `path` matches this compiled glob pattern.
    pub inline fn matches(self: CompiledGlob, path: []const u8) bool {
        return switch (self) {
            .any_all => true,
            .exact => |lit| eqlFast(path, lit),
            .ext_any => |suffix| endsWithFast(path, suffix),
            .prefix_ext => |pe| path.len >= pe.prefix.len + 1 + pe.suffix.len and
                path[pe.prefix.len] == '/' and
                endsWithFast(path, pe.suffix) and
                startsWithFast(path, pe.prefix),
            .prefix_only => |prefix| path.len > prefix.len and
                path[prefix.len] == '/' and
                startsWithFast(path, prefix),
            .suffix_only => |suffix| endsWithFast(path, suffix) and
                std.mem.indexOfScalar(u8, path[0 .. path.len - suffix.len], '/') == null,
            .general => |pattern| matchGlobGeneral(pattern, path),
        };
    }

    inline fn eqlFast(a: []const u8, b: []const u8) bool {
        if (a.len != b.len) return false;
        return eqlSameLen(a.ptr, b.ptr, a.len);
    }

    inline fn startsWithFast(haystack: []const u8, prefix: []const u8) bool {
        return haystack.len >= prefix.len and eqlSameLen(haystack.ptr, prefix.ptr, prefix.len);
    }

    inline fn endsWithFast(haystack: []const u8, suffix: []const u8) bool {
        return haystack.len >= suffix.len and eqlSameLen(haystack.ptr + (haystack.len - suffix.len), suffix.ptr, suffix.len);
    }

    inline fn eqlSameLen(a: [*]const u8, b: [*]const u8, len: usize) bool {
        if (len <= 8) {
            if (len >= 4) {
                return std.mem.readInt(u32, a[0..4], .little) == std.mem.readInt(u32, b[0..4], .little) and
                    std.mem.readInt(u32, (a + len - 4)[0..4], .little) == std.mem.readInt(u32, (b + len - 4)[0..4], .little);
            }
            if (len >= 2) {
                return std.mem.readInt(u16, a[0..2], .little) == std.mem.readInt(u16, b[0..2], .little) and
                    a[len - 1] == b[len - 1];
            }
            return len == 0 or a[0] == b[0];
        }
        return std.mem.eql(u8, a[0..len], b[0..len]);
    }

    /// Returns false if no file inside `dir_rel_path` (at `dir_rel_path/...`)
    /// can possibly match this pattern, allowing `walkDir` to prune entire
    /// subtrees without opening them.
    pub fn canMatchUnderDir(self: CompiledGlob, dir_rel_path: []const u8) bool {
        return switch (self) {
            .any_all, .ext_any => true,
            .suffix_only => false,
            .exact => |lit| lit.len > dir_rel_path.len and
                lit[dir_rel_path.len] == '/' and
                std.mem.startsWith(u8, lit, dir_rel_path),
            .prefix_only => |prefix| dirMatchesPrefix(dir_rel_path, prefix),
            .prefix_ext => |pe| dirMatchesPrefix(dir_rel_path, pe.prefix),
            .general => |pattern| blk: {
                var last_slash: ?usize = null;
                for (pattern, 0..) |c, idx| {
                    if (c == '*' or c == '?') break;
                    if (c == '/') last_slash = idx;
                }
                if (last_slash) |slash_idx| {
                    if (slash_idx > 0) {
                        break :blk dirMatchesPrefix(dir_rel_path, pattern[0..slash_idx]);
                    }
                }
                break :blk true;
            },
        };
    }
};

fn dirMatchesPrefix(dir_rel_path: []const u8, prefix: []const u8) bool {
    if (dir_rel_path.len == prefix.len) {
        return std.mem.eql(u8, dir_rel_path, prefix);
    }
    if (dir_rel_path.len < prefix.len) {
        return prefix[dir_rel_path.len] == '/' and std.mem.startsWith(u8, prefix, dir_rel_path);
    }
    return dir_rel_path[prefix.len] == '/' and std.mem.startsWith(u8, dir_rel_path, prefix);
}

inline fn hasNoWildcardOrSlash(slice: []const u8) bool {
    for (slice) |c| {
        if (c == '*' or c == '?' or c == '/') return false;
    }
    return true;
}

/// Compiles `pattern` into a `CompiledGlob` in a single pass over `pattern`.
pub inline fn compile(pattern: []const u8) CompiledGlob {
    const i = std.mem.indexOfAny(u8, pattern, "*?") orelse {
        return .{ .exact = pattern };
    };
    if (pattern[i] == '?') return .{ .general = pattern };

    // Pattern starts with `*`.
    if (i == 0) {
        if (pattern.len >= 2 and pattern[1] == '*') {
            var j: usize = 2;
            while (j < pattern.len and pattern[j] == '*') : (j += 1) {}
            if (j == pattern.len) return .any_all;
            if (pattern[j] == '/') {
                j += 1;
                if (j < pattern.len and pattern[j] == '*') {
                    const suffix = pattern[j + 1 ..];
                    if (suffix.len == 0) return .any_all;
                    if (hasNoWildcardOrSlash(suffix)) {
                        return .{ .ext_any = suffix };
                    }
                }
            }
            return .{ .general = pattern };
        }
        const suffix = pattern[1..];
        if (hasNoWildcardOrSlash(suffix)) {
            return .{ .suffix_only = suffix };
        }
        return .{ .general = pattern };
    }

    // Literal prefix followed by `/**` (e.g. `src/**`, `src/**/*`, `src/**/*.zig`).
    if (pattern[i - 1] == '/' and i + 1 < pattern.len and pattern[i + 1] == '*') {
        const prefix = pattern[0 .. i - 1];
        if (prefix.len > 0) {
            var j: usize = i + 2;
            while (j < pattern.len and pattern[j] == '*') : (j += 1) {}
            if (j == pattern.len) {
                return .{ .prefix_only = prefix };
            }
            if (pattern[j] == '/') {
                j += 1;
                if (j < pattern.len and pattern[j] == '*') {
                    const suffix = pattern[j + 1 ..];
                    if (suffix.len == 0) {
                        return .{ .prefix_only = prefix };
                    }
                    if (hasNoWildcardOrSlash(suffix)) {
                        return .{ .prefix_ext = .{ .prefix = prefix, .suffix = suffix } };
                    }
                }
            }
        }
    }

    return .{ .general = pattern };
}

/// Matches `path` against a glob `pattern` supporting:
/// - `*`: zero or more characters except `/`
/// - `?`: any single character except `/`
/// - `**`: zero or more path segments including `/`
///
/// Iterative, allocation-free, and immune to exponential backtracking.
pub fn matchGlob(pattern: []const u8, path: []const u8) bool {
    return compile(pattern).matches(path);
}

fn matchGlobGeneral(pattern: []const u8, path: []const u8) bool {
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

    var rel_buf: std.ArrayList(u8) = .empty;
    defer rel_buf.deinit(allocator);
    try rel_buf.ensureTotalCapacity(allocator, 256);

    var state: WalkState = .{
        .io = io,
        .allocator = allocator,
        .compiled = compile(norm_pattern),
        .max_results = effective_cap,
        .matches = &matches,
        .rel_buf = &rel_buf,
    };

    try walkDir(&state, base_dir, 0);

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
    compiled: CompiledGlob,
    max_results: usize,
    matches: *std.ArrayList([]u8),
    rel_buf: *std.ArrayList(u8),
    truncated: bool = false,
};

const DirEntryItem = struct {
    start: u32,
    len: u32,
    kind: Io.File.Kind,
};

fn lessThanSlice(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn appendRelSegment(
    allocator: std.mem.Allocator,
    rel_buf: *std.ArrayList(u8),
    prefix_len: usize,
    name: []const u8,
) ![]const u8 {
    rel_buf.items.len = prefix_len;
    if (prefix_len > 0) {
        try rel_buf.ensureUnusedCapacity(allocator, 1 + name.len);
        rel_buf.appendAssumeCapacity('/');
        rel_buf.appendSliceAssumeCapacity(name);
    } else {
        try rel_buf.appendSlice(allocator, name);
    }
    return rel_buf.items;
}

fn walkDir(
    state: *WalkState,
    dir: Io.Dir,
    depth: usize,
) !void {
    if (state.truncated) return;

    const prefix_len = state.rel_buf.items.len;
    defer state.rel_buf.items.len = prefix_len;

    var entries: std.ArrayList(DirEntryItem) = .empty;
    defer entries.deinit(state.allocator);
    var name_buf: std.ArrayList(u8) = .empty;
    defer name_buf.deinit(state.allocator);

    var it = dir.iterate();
    while (it.next(state.io) catch null) |entry| {
        if (entry.name.len == 0) continue;
        if (entry.kind == .directory) {
            if (depth >= max_walk_depth or shouldSkipDir(entry.name)) continue;
            const rel_path = try appendRelSegment(state.allocator, state.rel_buf, prefix_len, entry.name);
            const viable = state.compiled.canMatchUnderDir(rel_path);
            state.rel_buf.items.len = prefix_len;
            if (!viable) continue;
        } else if (entry.kind == .file) {
            if (isCredentialFile(entry.name)) continue;
            const rel_path = try appendRelSegment(state.allocator, state.rel_buf, prefix_len, entry.name);
            const matched = state.compiled.matches(rel_path);
            state.rel_buf.items.len = prefix_len;
            if (!matched) continue;
        } else {
            continue;
        }

        const start: u32 = std.math.cast(u32, name_buf.items.len) orelse return error.OutOfMemory;
        const len: u32 = std.math.cast(u32, entry.name.len) orelse return error.OutOfMemory;
        try name_buf.appendSlice(state.allocator, entry.name);
        try entries.append(state.allocator, .{
            .start = start,
            .len = len,
            .kind = entry.kind,
        });
    }

    const SortCtx = struct {
        buf: []const u8,
        fn lessThan(ctx: @This(), a: DirEntryItem, b: DirEntryItem) bool {
            return std.mem.order(u8, ctx.buf[a.start..][0..a.len], ctx.buf[b.start..][0..b.len]) == .lt;
        }
    };
    std.mem.sort(DirEntryItem, entries.items, SortCtx{ .buf = name_buf.items }, SortCtx.lessThan);

    for (entries.items) |item| {
        if (state.truncated) return;

        const name = name_buf.items[item.start..][0..item.len];
        const rel_path = try appendRelSegment(state.allocator, state.rel_buf, prefix_len, name);

        if (item.kind == .file) {
            if (state.matches.items.len >= state.max_results) {
                state.truncated = true;
                return;
            }
            try state.matches.append(state.allocator, try state.allocator.dupe(u8, rel_path));
        } else if (item.kind == .directory) {
            var sub = dir.openDir(state.io, name, .{ .iterate = true }) catch continue;
            defer sub.close(state.io);

            try walkDir(state, sub, depth + 1);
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

    // Prefix-pruned recursive glob.
    const src_zig = try findFiles(io, std.testing.allocator, root_path, "src/**/*.zig", 50);
    defer std.testing.allocator.free(src_zig);
    try std.testing.expectEqualStrings("src/a.zig\nsrc/b.zig\nsrc/nested/c.zig", src_zig);
}

test "CompiledGlob classifies variants, matches matchGlobGeneral, and prunes directories" {
    try std.testing.expectEqual(CompiledGlob.any_all, compile("**"));
    try std.testing.expectEqual(CompiledGlob.any_all, compile("**/*"));
    try std.testing.expect(std.meta.activeTag(compile("src/main.zig")) == .exact);
    try std.testing.expect(std.meta.activeTag(compile("**/*.zig")) == .ext_any);
    try std.testing.expect(std.meta.activeTag(compile("src/**/*.zig")) == .prefix_ext);
    try std.testing.expect(std.meta.activeTag(compile("src/**")) == .prefix_only);
    try std.testing.expect(std.meta.activeTag(compile("src/**/*")) == .prefix_only);
    try std.testing.expect(std.meta.activeTag(compile("*.zig")) == .suffix_only);
    try std.testing.expect(std.meta.activeTag(compile("foo/**/bar")) == .general);
    try std.testing.expect(std.meta.activeTag(compile("a?c.txt")) == .general);

    // Directory pruning checks.
    const src_zig = compile("src/**/*.zig");
    try std.testing.expect(src_zig.canMatchUnderDir("src"));
    try std.testing.expect(src_zig.canMatchUnderDir("src/nested"));
    try std.testing.expect(!src_zig.canMatchUnderDir("docs"));
    try std.testing.expect(!src_zig.canMatchUnderDir("srcx"));

    const deep = compile("src/nested/**/*.zig");
    try std.testing.expect(deep.canMatchUnderDir("src"));
    try std.testing.expect(deep.canMatchUnderDir("src/nested"));
    try std.testing.expect(deep.canMatchUnderDir("src/nested/deeper"));
    try std.testing.expect(!deep.canMatchUnderDir("src/other"));
    try std.testing.expect(!deep.canMatchUnderDir("docs"));

    const top_only = compile("*.zig");
    try std.testing.expect(!top_only.canMatchUnderDir("src"));

    const exact = compile("src/nested/c.zig");
    try std.testing.expect(exact.canMatchUnderDir("src"));
    try std.testing.expect(exact.canMatchUnderDir("src/nested"));
    try std.testing.expect(!exact.canMatchUnderDir("src/other"));
    try std.testing.expect(!exact.canMatchUnderDir("src/nested/c.zig"));

    // Equivalence between CompiledGlob.matches and matchGlobGeneral across all patterns.
    const patterns = [_][]const u8{
        "",
        "src/main.zig",
        "**",
        "**/*",
        "**/*.zig",
        "src/**",
        "src/**/*",
        "src/**/*.zig",
        "src/a/**/*.zig",
        "*.zig",
        "*",
        "a/**/*_test.zig",
        "foo/**/bar",
        "a?c.txt",
    };
    const paths = [_][]const u8{
        "",
        "main.zig",
        ".zig",
        "src",
        "src/",
        "src/.zig",
        "src/main.zig",
        "src/a/main.zig",
        "src/a/b/c.zig",
        "src/a/foo_test.zig",
        "srcx/main.zig",
        "other/main.zig",
        "a/foo_test/bar_test.zig",
        "foo/bar",
        "foo/x/bar",
        "abc.txt",
        "a/c.txt",
    };
    for (patterns) |pat| {
        const compiled = compile(pat);
        for (paths) |p| {
            try std.testing.expectEqual(matchGlobGeneral(pat, p), compiled.matches(p));
        }
    }
}
