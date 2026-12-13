//! Fast repo-wide symbol definition search built on top of `outline.zig`.
//!
//! Filters extracted symbol outlines by case-insensitive substring or exact
//! identifier token matching, with a bounded recursive directory walker that
//! skips build/VCS/hidden directories, binary or oversized files, and
//! credential paths.

const std = @import("std");
const Io = std.Io;
const outline = @import("outline.zig");

/// A single symbol definition match.
pub const Match = struct {
    path: []const u8,
    line: usize,
    signature: []const u8,
};

/// Maximum file size read from disk when searching symbols (512 KiB).
const max_file_bytes: usize = 512 * 1024;
/// Maximum recursion depth for directory walks.
const max_walk_depth: usize = 8;
/// Prefix window inspected for NUL bytes to detect binary files.
const binary_sniff_bytes: usize = 4096;

/// Scans `content` for symbol definitions matching `query` and appends
/// formatted `<path>:<line>: <signature>\n` lines to `out`.
///
/// Reuses `outline.extractOutline` and filters its `L<line>: <signature>` lines.
/// When `exact` is true, matches `query` as a case-sensitive whole identifier
/// token; otherwise performs a case-insensitive substring match.
/// Stops after `max_hits` matches (`0` means unlimited) and returns the number
/// of matches appended.
pub fn findInContent(
    allocator: std.mem.Allocator,
    lang: outline.Lang,
    path: []const u8,
    content: []const u8,
    query: []const u8,
    exact: bool,
    max_hits: usize,
    out: *std.ArrayList(u8),
) !usize {
    if (query.len == 0 or content.len == 0) return 0;

    const outlined = try outline.extractOutline(allocator, lang, content, 0);
    defer allocator.free(outlined);

    var hits: usize = 0;
    var pos: usize = 0;

    while (pos < outlined.len) {
        const nl = std.mem.indexOfScalarPos(u8, outlined, pos, '\n');
        const line_end = nl orelse outlined.len;
        const entry = outlined[pos..line_end];
        pos = if (nl) |idx| idx + 1 else outlined.len;

        if (entry.len < 4 or entry[0] != 'L') continue;
        const sep = std.mem.indexOf(u8, entry, ": ") orelse continue;
        if (sep <= 1) continue;

        const line_str = entry[1..sep];
        const raw_sig = entry[sep + 2 ..];
        const sig = std.mem.trimStart(u8, raw_sig, " \t");
        if (sig.len == 0) continue;

        const matched = if (exact)
            containsExactIdent(sig, query)
        else
            containsIgnoreCase(sig, query);

        if (!matched) continue;

        try out.ensureUnusedCapacity(allocator, path.len + 1 + line_str.len + 2 + sig.len + 1);
        out.appendSliceAssumeCapacity(path);
        out.appendAssumeCapacity(':');
        out.appendSliceAssumeCapacity(line_str);
        out.appendSliceAssumeCapacity(": ");
        out.appendSliceAssumeCapacity(sig);
        out.appendAssumeCapacity('\n');

        hits += 1;
        if (max_hits != 0 and hits >= max_hits) break;
    }

    return hits;
}

/// Recursively searches `root` for symbol definitions matching `query`.
///
/// Walks directories up to depth 8, skipping `.git`, `node_modules`,
/// `.zig-cache`, `zig-out`, `target`, `dist`, `build`, `__pycache__`, hidden
/// directories, binary or oversized (>512 KiB) files, and any path where
/// `is_cred(path)` returns true. Runs `findInContent` on every recognized
/// source language file (`outline.detectLang(path) != .unknown`).
///
/// Returns formatted `<path>:<line>: <signature>\n` lines or
/// `"no symbols matching '<query>'\n"` if no matches are found.
pub noinline fn findInDir(
    io: Io,
    allocator: std.mem.Allocator,
    root: []const u8,
    query: []const u8,
    exact: bool,
    max_results: usize,
    is_cred: *const fn ([]const u8) bool,
) ![]u8 {
    @branchHint(.cold);

    if (query.len == 0) {
        return std.fmt.allocPrint(allocator, "no symbols matching '{s}'\n", .{query});
    }

    var base_dir = if (std.fs.path.isAbsolute(root))
        try Io.Dir.openDirAbsolute(io, root, .{ .iterate = true })
    else
        try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer base_dir.close(io);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var state: WalkState = .{
        .io = io,
        .allocator = allocator,
        .query = query,
        .exact = exact,
        .max_results = max_results,
        .is_cred = is_cred,
        .out = &out,
    };

    try walkDir(&state, base_dir, "", 0);

    if (state.hits == 0) {
        out.deinit(allocator);
        return std.fmt.allocPrint(allocator, "no symbols matching '{s}'\n", .{query});
    }

    return out.toOwnedSlice(allocator);
}

const WalkState = struct {
    io: Io,
    allocator: std.mem.Allocator,
    query: []const u8,
    exact: bool,
    max_results: usize,
    is_cred: *const fn ([]const u8) bool,
    out: *std.ArrayList(u8),
    hits: usize = 0,
    stopped: bool = false,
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
    rel_prefix: []const u8,
    depth: usize,
) !void {
    if (state.stopped) return;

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
            if (outline.detectLang(entry.name) == .unknown) continue;
        } else {
            continue;
        }

        try entries.append(state.allocator, .{
            .name = try state.allocator.dupe(u8, entry.name),
            .kind = entry.kind,
        });
    }

    std.mem.sort(DirEntryItem, entries.items, {}, DirEntryItem.lessThan);

    // Search files in this directory first, then recurse into subdirectories.
    for (entries.items) |item| {
        if (state.stopped) return;
        if (item.kind != .file) continue;

        const rel_path = if (rel_prefix.len == 0)
            item.name
        else
            try std.fmt.allocPrint(state.allocator, "{s}/{s}", .{ rel_prefix, item.name });
        defer if (rel_prefix.len != 0) state.allocator.free(rel_path);

        if (state.is_cred(rel_path)) continue;

        const content = dir.readFileAlloc(state.io, item.name, state.allocator, .limited(max_file_bytes)) catch continue;
        defer state.allocator.free(content);

        if (isBinary(content)) continue;

        const remaining = if (state.max_results == 0)
            0
        else
            state.max_results - state.hits;

        const lang = outline.detectLang(item.name);
        const found = try findInContent(
            state.allocator,
            lang,
            rel_path,
            content,
            state.query,
            state.exact,
            remaining,
            state.out,
        );
        state.hits += found;

        if (state.max_results != 0 and state.hits >= state.max_results) {
            state.stopped = true;
            return;
        }
    }

    if (depth >= max_walk_depth) return;

    for (entries.items) |item| {
        if (state.stopped) return;
        if (item.kind != .directory) continue;

        const next_prefix = if (rel_prefix.len == 0)
            item.name
        else
            try std.fmt.allocPrint(state.allocator, "{s}/{s}", .{ rel_prefix, item.name });
        defer if (rel_prefix.len != 0) state.allocator.free(next_prefix);

        if (state.is_cred(next_prefix)) continue;

        var sub = dir.openDir(state.io, item.name, .{ .iterate = true }) catch continue;
        defer sub.close(state.io);

        try walkDir(state, sub, next_prefix, depth + 1);
    }
}

fn shouldSkipDir(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return true;
    const skipped = [_][]const u8{
        "node_modules",
        "zig-out",
        "target",
        "dist",
        "build",
        "__pycache__",
    };
    for (skipped) |s| {
        if (std.mem.eql(u8, name, s)) return true;
    }
    return false;
}

fn isBinary(content: []const u8) bool {
    const window = content[0..@min(content.len, binary_sniff_bytes)];
    return std.mem.indexOfScalar(u8, window, 0) != null;
}

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or
        (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or
        c == '_';
}

fn containsExactIdent(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, start, needle)) |idx| {
        const left_ok = idx == 0 or !isIdentChar(haystack[idx - 1]);
        const end = idx + needle.len;
        const right_ok = end == haystack.len or !isIdentChar(haystack[end]);
        if (left_ok and right_ok) return true;
        start = idx + 1;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    const limit = haystack.len - needle.len + 1;
    const first_lower = std.ascii.toLower(needle[0]);
    var i: usize = 0;
    while (i < limit) : (i += 1) {
        if (std.ascii.toLower(haystack[i]) != first_lower) continue;
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) {
            return true;
        }
    }
    return false;
}

// ============================================================================
// Tests
// ============================================================================

fn noCreds(_: []const u8) bool {
    return false;
}

fn testCredFilter(path: []const u8) bool {
    return std.mem.indexOf(u8, path, "secret") != null;
}

test "findInContent matches zig symbols exact vs substring" {
    const src =
        \\pub const Config = struct {
        \\    value: usize,
        \\    pub fn initConfig(v: usize) Config {
        \\        return .{ .value = v };
        \\    }
        \\};
        \\fn helper() void {}
    ;

    var sub_out: std.ArrayList(u8) = .empty;
    defer sub_out.deinit(std.testing.allocator);
    const sub_hits = try findInContent(
        std.testing.allocator,
        .zig,
        "src/config.zig",
        src,
        "config",
        false,
        0,
        &sub_out,
    );
    try std.testing.expectEqual(@as(usize, 2), sub_hits);
    try std.testing.expectEqualStrings(
        "src/config.zig:1: pub const Config = struct\n" ++
            "src/config.zig:3: pub fn initConfig(v: usize) Config\n",
        sub_out.items,
    );

    var exact_out: std.ArrayList(u8) = .empty;
    defer exact_out.deinit(std.testing.allocator);
    const exact_hits = try findInContent(
        std.testing.allocator,
        .zig,
        "src/config.zig",
        src,
        "initConfig",
        true,
        0,
        &exact_out,
    );
    try std.testing.expectEqual(@as(usize, 1), exact_hits);
    try std.testing.expectEqualStrings(
        "src/config.zig:3: pub fn initConfig(v: usize) Config\n",
        exact_out.items,
    );

    // Exact match rejects partial identifier or wrong case.
    var miss_out: std.ArrayList(u8) = .empty;
    defer miss_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(
        @as(usize, 0),
        try findInContent(std.testing.allocator, .zig, "src/config.zig", src, "init", true, 0, &miss_out),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        try findInContent(std.testing.allocator, .zig, "src/config.zig", src, "config", true, 0, &miss_out),
    );
}

test "findInContent matches python, rust, and js/ts symbols" {
    const py_src =
        \\class Worker:
        \\    def run_task(self):
        \\        pass
        \\    async def fetch_data(self):
        \\        pass
    ;
    var py_out: std.ArrayList(u8) = .empty;
    defer py_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(
        @as(usize, 1),
        try findInContent(std.testing.allocator, .python, "app/worker.py", py_src, "run_task", true, 0, &py_out),
    );
    try std.testing.expectEqualStrings("app/worker.py:2: def run_task(self)\n", py_out.items);

    const rs_src =
        \\pub struct Router {}
        \\impl Router {
        \\    pub async fn dispatch(&self) {}
        \\}
    ;
    var rs_out: std.ArrayList(u8) = .empty;
    defer rs_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(
        @as(usize, 2),
        try findInContent(std.testing.allocator, .rust, "src/router.rs", rs_src, "router", false, 0, &rs_out),
    );
    try std.testing.expectEqualStrings(
        "src/router.rs:1: pub struct Router {}\n" ++
            "src/router.rs:2: impl Router\n",
        rs_out.items,
    );

    const ts_src =
        \\export interface ApiClient {
        \\    baseUrl: string;
        \\}
        \\export async function createClient(url: string) {
        \\    return { baseUrl: url };
        \\}
    ;
    var ts_out: std.ArrayList(u8) = .empty;
    defer ts_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(
        @as(usize, 1),
        try findInContent(std.testing.allocator, .js_ts, "web/client.ts", ts_src, "createClient", true, 0, &ts_out),
    );
    try std.testing.expectEqualStrings(
        "web/client.ts:4: export async function createClient(url: string)\n",
        ts_out.items,
    );
}

test "findInDir walks repo, respects max_results, skips creds, binary, and ignored dirs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/a.zig",
        .data = "pub fn handleRequest() void {}\npub fn handleResponse() void {}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/b.py",
        .data = "def handle_event():\n    pass\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/secret_auth.zig",
        .data = "pub fn handleSecretToken() void {}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/binary.zig",
        .data = "pub fn handleBinary() void {}\x00\x01\x02",
    });
    try tmp.dir.createDirPath(io, "node_modules/pkg");
    try tmp.dir.writeFile(io, .{
        .sub_path = "node_modules/pkg/index.js",
        .data = "export function handlePkg() {}\n",
    });
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".git/hook.sh",
        .data = "function handleHook() {}\n",
    });

    // Substring search skips credentials, binary, node_modules, and .git.
    const all_res = try findInDir(io, std.testing.allocator, root_path, "handle", false, 50, testCredFilter);
    defer std.testing.allocator.free(all_res);
    try std.testing.expectEqualStrings(
        "src/a.zig:1: pub fn handleRequest() void {}\n" ++
            "src/a.zig:2: pub fn handleResponse() void {}\n" ++
            "src/b.py:1: def handle_event()\n",
        all_res,
    );

    // max_results cap stops early.
    const capped = try findInDir(io, std.testing.allocator, root_path, "handle", false, 2, testCredFilter);
    defer std.testing.allocator.free(capped);
    try std.testing.expectEqualStrings(
        "src/a.zig:1: pub fn handleRequest() void {}\n" ++
            "src/a.zig:2: pub fn handleResponse() void {}\n",
        capped,
    );

    // Exact match finds only exact identifier token.
    const exact_res = try findInDir(io, std.testing.allocator, root_path, "handle_event", true, 50, noCreds);
    defer std.testing.allocator.free(exact_res);
    try std.testing.expectEqualStrings("src/b.py:1: def handle_event()\n", exact_res);

    // No match returns formatted message.
    const none_res = try findInDir(io, std.testing.allocator, root_path, "nonexistentSym", false, 50, noCreds);
    defer std.testing.allocator.free(none_res);
    try std.testing.expectEqualStrings("no symbols matching 'nonexistentSym'\n", none_res);
}
