//! Fast, zero-dependency symbol outline and repository map generator.
//!
//! Single-pass line scanner designed for high throughput with minimal
//! allocations, plus a bounded recursive directory walker for repo maps.

const std = @import("std");
const Io = std.Io;

/// Supported source languages for symbol outline extraction.
pub const Lang = enum {
    zig,
    rust,
    go,
    c_cpp,
    python,
    js_ts,
    shell,
    markdown,
    unknown,
};

/// Maximum signature length emitted per outline line (in bytes).
const max_signature_bytes: usize = 120;
/// Maximum file size read when outlining from disk (512 KiB).
const max_file_bytes: usize = 512 * 1024;
/// Maximum recursion depth for directory walks.
const max_walk_depth: usize = 6;
/// Prefix window inspected for NUL bytes to detect binary files.
const binary_sniff_bytes: usize = 4096;

/// Detects the language of a file path from its file extension.
pub fn detectLang(path: []const u8) Lang {
    const ext = std.fs.path.extension(path);
    if (ext.len < 2 or ext[0] != '.') return .unknown;

    if (std.ascii.eqlIgnoreCase(ext, ".zig")) return .zig;
    if (std.ascii.eqlIgnoreCase(ext, ".rs")) return .rust;
    if (std.ascii.eqlIgnoreCase(ext, ".go")) return .go;
    if (std.ascii.eqlIgnoreCase(ext, ".c") or
        std.ascii.eqlIgnoreCase(ext, ".h") or
        std.ascii.eqlIgnoreCase(ext, ".cc") or
        std.ascii.eqlIgnoreCase(ext, ".cpp") or
        std.ascii.eqlIgnoreCase(ext, ".hpp")) return .c_cpp;
    if (std.ascii.eqlIgnoreCase(ext, ".py")) return .python;
    if (std.ascii.eqlIgnoreCase(ext, ".js") or
        std.ascii.eqlIgnoreCase(ext, ".ts") or
        std.ascii.eqlIgnoreCase(ext, ".jsx") or
        std.ascii.eqlIgnoreCase(ext, ".tsx") or
        std.ascii.eqlIgnoreCase(ext, ".mjs") or
        std.ascii.eqlIgnoreCase(ext, ".cjs")) return .js_ts;
    if (std.ascii.eqlIgnoreCase(ext, ".sh") or
        std.ascii.eqlIgnoreCase(ext, ".bash")) return .shell;
    if (std.ascii.eqlIgnoreCase(ext, ".md")) return .markdown;

    return .unknown;
}

/// Extracts a compact symbol outline from `content` in a single pass.
///
/// Emits `L<line>: <signature>\n` lines with 1-based line numbers, trimming
/// trailing `{` / `:` and whitespace, and clamping signatures to 120 bytes.
/// Stops after `max_symbols` symbols (`0` means unlimited).
pub fn extractOutline(
    allocator: std.mem.Allocator,
    lang: Lang,
    content: []const u8,
    max_symbols: usize,
) ![]u8 {
    if (content.len == 0) return &.{};
    return switch (lang) {
        inline else => |comptime_lang| extractOutlineLang(comptime_lang, allocator, content, max_symbols),
    };
}

noinline fn extractOutlineLang(
    comptime lang: Lang,
    allocator: std.mem.Allocator,
    content: []const u8,
    max_symbols: usize,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const init_cap: usize = if (max_symbols != 0)
        @min(max_symbols * 64, @max(content.len, 160))
    else
        @min(content.len / 4 + 256, 8192);
    try out.ensureTotalCapacity(allocator, init_cap);

    const Vec = @Vector(16, u8);
    const nl_vec: Vec = @splat('\n');
    var chunk_pos: usize = 0;
    var nl_mask: u16 = 0;

    var pos: usize = 0;
    var line_no: usize = 0;
    var symbols: usize = 0;

    while (pos < content.len) {
        line_no += 1;

        const line_end: usize = blk: {
            if (nl_mask != 0) {
                const bit: usize = @ctz(nl_mask);
                nl_mask &= nl_mask - 1;
                break :blk (chunk_pos - 16) + bit;
            }
            while (chunk_pos + 16 <= content.len) {
                const chunk: Vec = content[chunk_pos..][0..16].*;
                const mask: u16 = @bitCast(chunk == nl_vec);
                chunk_pos += 16;
                if (mask != 0) {
                    const bit: usize = @ctz(mask);
                    nl_mask = mask & (mask - 1);
                    break :blk (chunk_pos - 16) + bit;
                }
            }
            if (std.mem.indexOfScalarPos(u8, content, @max(pos, chunk_pos), '\n')) |idx| {
                break :blk idx;
            }
            break :blk content.len;
        };

        const raw_line = content[pos..line_end];
        pos = if (line_end < content.len) line_end + 1 else content.len;

        if (raw_line.len == 0) continue;

        var indent_end: usize = 0;
        const b0 = raw_line[0];
        if (b0 == ' ' or b0 == '\t') {
            indent_end = skipIndent(raw_line);
            if (indent_end == raw_line.len) continue;
        }

        const first = raw_line[indent_end];
        if (!canStartSymbol(lang, first, indent_end)) continue;

        var end = raw_line.len;
        if (raw_line[end - 1] <= ' ') {
            while (end > indent_end and (raw_line[end - 1] == ' ' or raw_line[end - 1] == '\t' or raw_line[end - 1] == '\r')) : (end -= 1) {}
            if (end == indent_end) continue;
        }
        const trimmed = raw_line[indent_end..end];

        if (!matchesSymbolComptime(lang, raw_line, indent_end, trimmed)) continue;

        const cleaned = trimTrailingSyntax(trimmed);
        if (cleaned.len == 0) continue;

        // Worst-case emitted line: "L" + 20 digits + ": " + 4 indent + 120 sig + "\n" = 148 bytes.
        if (out.capacity - out.items.len < 152) {
            try out.ensureUnusedCapacity(allocator, 152);
        }
        const base = out.items.ptr;
        var out_pos = out.items.len;
        out_pos += writeLinePrefix(base + out_pos, line_no);

        if (lang == .python) {
            const indent_spaces = @min(visualIndent(raw_line[0..indent_end]), 4);
            const sig_cap = max_signature_bytes - indent_spaces;
            const sig = clampUtf8(cleaned, sig_cap);
            for (0..indent_spaces) |_| {
                base[out_pos] = ' ';
                out_pos += 1;
            }
            @memcpy(base[out_pos .. out_pos + sig.len], sig);
            out_pos += sig.len;
        } else {
            const sig = clampUtf8(cleaned, max_signature_bytes);
            @memcpy(base[out_pos .. out_pos + sig.len], sig);
            out_pos += sig.len;
        }
        base[out_pos] = '\n';
        out.items.len = out_pos + 1;

        symbols += 1;
        if (max_symbols != 0 and symbols >= max_symbols) break;
    }

    if (out.items.len == 0) {
        out.deinit(allocator);
        return &.{};
    }
    return out.toOwnedSlice(allocator);
}

/// Outlines a single file or recursively maps a directory relative to `root_dir`.
pub noinline fn outlinePath(
    io: Io,
    allocator: std.mem.Allocator,
    root_dir: []const u8,
    rel_path: []const u8,
    max_files: usize,
    max_symbols_per_file: usize,
    max_output_bytes: usize,
) ![]u8 {
    @branchHint(.cold);

    var base_dir = if (std.fs.path.isAbsolute(root_dir))
        try Io.Dir.openDirAbsolute(io, root_dir, .{ .iterate = true })
    else
        try Io.Dir.cwd().openDir(io, root_dir, .{ .iterate = true });
    defer base_dir.close(io);

    const is_root_rel = rel_path.len == 0 or std.mem.eql(u8, rel_path, ".");
    const is_dir = if (is_root_rel) true else blk: {
        const stat = try base_dir.statFile(io, rel_path, .{});
        break :blk stat.kind == .directory;
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (!is_dir) {
        const content = try base_dir.readFileAlloc(io, rel_path, allocator, .limited(max_file_bytes));
        defer allocator.free(content);

        if (!isBinary(content)) {
            const lang = detectLang(rel_path);
            const outline = try extractOutline(allocator, lang, content, max_symbols_per_file);
            defer allocator.free(outline);

            _ = try appendFileSection(allocator, &out, rel_path, outline, max_output_bytes);
        }
        return out.toOwnedSlice(allocator);
    }

    var target_dir = if (is_root_rel)
        base_dir
    else
        try base_dir.openDir(io, rel_path, .{ .iterate = true });
    defer if (!is_root_rel) target_dir.close(io);

    const prefix = if (is_root_rel) "" else std.mem.trimEnd(u8, rel_path, "/\\");
    var state: WalkState = .{
        .io = io,
        .allocator = allocator,
        .file_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
        .out = &out,
        .max_files = max_files,
        .max_symbols_per_file = max_symbols_per_file,
        .max_output_bytes = max_output_bytes,
    };
    defer state.file_arena.deinit();

    try walkDir(&state, target_dir, prefix, 0);
    return out.toOwnedSlice(allocator);
}

const WalkState = struct {
    io: Io,
    allocator: std.mem.Allocator,
    file_arena: std.heap.ArenaAllocator,
    out: *std.ArrayList(u8),
    max_files: usize,
    max_symbols_per_file: usize,
    max_output_bytes: usize,
    files_emitted: usize = 0,
    stopped: bool = false,
};

const DirEntryItem = struct {
    start: u32,
    len: u32,
    kind: Io.File.Kind,
    lang: Lang,
};

fn walkDir(
    state: *WalkState,
    dir: Io.Dir,
    rel_prefix: []const u8,
    depth: usize,
) !void {
    if (state.stopped) return;

    var entries: std.ArrayList(DirEntryItem) = .empty;
    defer entries.deinit(state.allocator);
    var name_buf: std.ArrayList(u8) = .empty;
    defer name_buf.deinit(state.allocator);

    var it = dir.iterate();
    while (it.next(state.io) catch null) |entry| {
        if (entry.name.len == 0) continue;
        var lang: Lang = .unknown;
        if (entry.kind == .directory) {
            if (shouldSkipDir(entry.name)) continue;
        } else if (entry.kind == .file) {
            lang = detectLang(entry.name);
            if (lang == .unknown) continue;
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
            .lang = lang,
        });
    }

    const SortCtx = struct {
        buf: []const u8,
        fn lessThan(ctx: @This(), a: DirEntryItem, b: DirEntryItem) bool {
            return std.mem.order(u8, ctx.buf[a.start..][0..a.len], ctx.buf[b.start..][0..b.len]) == .lt;
        }
    };
    std.mem.sort(DirEntryItem, entries.items, SortCtx{ .buf = name_buf.items }, SortCtx.lessThan);

    // Emit files in this directory first, then recurse into subdirectories.
    for (entries.items) |item| {
        if (state.stopped) return;
        if (item.kind != .file) continue;

        if (state.max_files != 0 and state.files_emitted >= state.max_files) {
            state.stopped = true;
            return;
        }

        const name = name_buf.items[item.start..][0..item.len];
        defer _ = state.file_arena.reset(.retain_capacity);
        const f_alloc = state.file_arena.allocator();

        const content = dir.readFileAlloc(state.io, name, f_alloc, .limited(max_file_bytes)) catch continue;
        if (isBinary(content)) continue;

        const outline = try extractOutline(f_alloc, item.lang, content, state.max_symbols_per_file);
        if (outline.len == 0) continue;

        const display_path = if (rel_prefix.len == 0)
            name
        else
            try std.fmt.allocPrint(f_alloc, "{s}/{s}", .{ rel_prefix, name });

        const wrote = try appendFileSection(
            state.allocator,
            state.out,
            display_path,
            outline,
            state.max_output_bytes,
        );
        if (!wrote) {
            state.stopped = true;
            return;
        }

        state.files_emitted += 1;
        if (state.max_files != 0 and state.files_emitted >= state.max_files) {
            state.stopped = true;
            return;
        }
        if (state.max_output_bytes != 0 and state.out.items.len >= state.max_output_bytes) {
            state.stopped = true;
            return;
        }
    }

    if (depth >= max_walk_depth) return;

    for (entries.items) |item| {
        if (state.stopped) return;
        if (item.kind != .directory) continue;

        const name = name_buf.items[item.start..][0..item.len];
        var sub = dir.openDir(state.io, name, .{ .iterate = true }) catch continue;
        defer sub.close(state.io);

        const next_prefix = if (rel_prefix.len == 0)
            name
        else
            try std.fmt.allocPrint(state.allocator, "{s}/{s}", .{ rel_prefix, name });
        defer if (rel_prefix.len != 0) state.allocator.free(next_prefix);

        try walkDir(state, sub, next_prefix, depth + 1);
    }
}

fn appendFileSection(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    display_path: []const u8,
    outline: []const u8,
    max_output_bytes: usize,
) !bool {
    const header_len = 3 + display_path.len + 4; // "== " + path + " ==\n"
    if (max_output_bytes != 0) {
        if (out.items.len >= max_output_bytes) return false;
        const remaining = max_output_bytes - out.items.len;
        if (remaining <= header_len) {
            // If nothing has been written yet (single-file mode), clamp the header.
            if (out.items.len == 0) {
                var header_buf: std.ArrayList(u8) = .empty;
                defer header_buf.deinit(allocator);
                try header_buf.ensureTotalCapacity(allocator, header_len);
                header_buf.appendSliceAssumeCapacity("== ");
                header_buf.appendSliceAssumeCapacity(display_path);
                header_buf.appendSliceAssumeCapacity(" ==\n");
                try out.appendSlice(allocator, clampUtf8(header_buf.items, remaining));
                return true;
            }
            return false;
        }
        const body_budget = remaining - header_len;
        const body = if (outline.len <= body_budget) outline else clampAtLineBoundary(outline, body_budget);

        try out.ensureUnusedCapacity(allocator, header_len + body.len);
        out.appendSliceAssumeCapacity("== ");
        out.appendSliceAssumeCapacity(display_path);
        out.appendSliceAssumeCapacity(" ==\n");
        out.appendSliceAssumeCapacity(body);
        return true;
    }

    try out.ensureUnusedCapacity(allocator, header_len + outline.len);
    out.appendSliceAssumeCapacity("== ");
    out.appendSliceAssumeCapacity(display_path);
    out.appendSliceAssumeCapacity(" ==\n");
    out.appendSliceAssumeCapacity(outline);
    return true;
}

fn clampAtLineBoundary(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    if (std.mem.lastIndexOfScalar(u8, text[0..limit], '\n')) |nl| {
        return text[0 .. nl + 1];
    }
    return clampUtf8(text, limit);
}

fn shouldSkipDir(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return true;
    const skipped = [_][]const u8{
        "zig-out",
        "node_modules",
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

inline fn skipIndent(line: []const u8) usize {
    var i: usize = 0;
    const four_spaces: u32 = @bitCast([4]u8{ ' ', ' ', ' ', ' ' });
    while (i + 4 <= line.len and @as(u32, @bitCast(line[i..][0..4].*)) == four_spaces) {
        i += 4;
    }
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    return i;
}

fn visualIndent(indent: []const u8) usize {
    var spaces: usize = 0;
    for (indent) |c| {
        spaces += if (c == '\t') 4 else 1;
    }
    return spaces;
}

fn trimTrailingSyntax(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0) {
        const c = s[end - 1];
        if (c == ' ' or c == '\t' or c == '\r' or c == '{' or c == ':') {
            end -= 1;
        } else {
            break;
        }
    }
    return s[0..end];
}

fn clampUtf8(s: []const u8, limit: usize) []const u8 {
    if (s.len <= limit) return s;
    var end = limit;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

const digit_pairs: [200]u8 = ("00010203040506070809" ++
    "10111213141516171819" ++
    "20212223242526272829" ++
    "30313233343536373839" ++
    "40414243444546474849" ++
    "50515253545556575859" ++
    "60616263646566676869" ++
    "70717273747576777879" ++
    "80818283848586878889" ++
    "90919293949596979899").*;

inline fn writeLinePrefix(dst: [*]u8, line_no: usize) usize {
    dst[0] = 'L';
    var n = line_no;
    var len: usize = 1;
    if (n < 10) {
        dst[1] = @intCast('0' + n);
        len = 2;
    } else if (n < 100) {
        const idx = n * 2;
        dst[1] = digit_pairs[idx];
        dst[2] = digit_pairs[idx + 1];
        len = 3;
    } else if (n < 1000) {
        const q = n / 100;
        const r = (n % 100) * 2;
        dst[1] = @intCast('0' + q);
        dst[2] = digit_pairs[r];
        dst[3] = digit_pairs[r + 1];
        len = 4;
    } else if (n < 10000) {
        const q = (n / 100) * 2;
        const r = (n % 100) * 2;
        dst[1] = digit_pairs[q];
        dst[2] = digit_pairs[q + 1];
        dst[3] = digit_pairs[r];
        dst[4] = digit_pairs[r + 1];
        len = 5;
    } else {
        var tmp: [24]u8 = undefined;
        var t: usize = tmp.len;
        while (n >= 100) {
            const r = (n % 100) * 2;
            n /= 100;
            t -= 2;
            tmp[t] = digit_pairs[r];
            tmp[t + 1] = digit_pairs[r + 1];
        }
        if (n >= 10) {
            const r = n * 2;
            t -= 2;
            tmp[t] = digit_pairs[r];
            tmp[t + 1] = digit_pairs[r + 1];
        } else {
            t -= 1;
            tmp[t] = @intCast('0' + n);
        }
        const dlen = tmp.len - t;
        @memcpy(dst[1 .. 1 + dlen], tmp[t..]);
        len = 1 + dlen;
    }
    dst[len] = ':';
    dst[len + 1] = ' ';
    return len + 2;
}

inline fn canStartSymbol(comptime lang: Lang, first: u8, indent_end: usize) bool {
    return switch (lang) {
        .zig => switch (first) {
            'p', 'f', 'c', 'e', 'i', 'n', 't' => true,
            else => false,
        },
        .rust => switch (first) {
            'p', 'f', 'a', 's', 'e', 't', 'i' => true,
            else => false,
        },
        .go => first == 'f' or first == 't',
        .python => first == 'd' or first == 'a' or first == 'c',
        .js_ts => switch (first) {
            'e', 'f', 'a', 'c', 'i', 't' => true,
            else => false,
        },
        .c_cpp => if (indent_end != 0) switch (first) {
            's', 'e', 'c', 't', '#' => true,
            else => false,
        } else switch (first) {
            '\r', '/', '*', '{', '}' => false,
            else => true,
        },
        .shell => isShellIdentStart(first),
        .markdown => first == '#',
        .unknown => switch (first) {
            'f', 'd', 'c', 's', 'i' => true,
            else => false,
        },
    };
}

inline fn matchesSymbolComptime(comptime lang: Lang, raw_line: []const u8, indent_end: usize, trimmed: []const u8) bool {
    return switch (lang) {
        .zig => matchZig(trimmed),
        .rust => matchRust(trimmed),
        .go => matchGo(trimmed),
        .c_cpp => matchCCpp(raw_line, indent_end, trimmed),
        .python => matchPython(trimmed),
        .js_ts => matchJsTs(trimmed),
        .shell => matchShell(trimmed),
        .markdown => matchMarkdown(trimmed),
        .unknown => matchUnknown(trimmed),
    };
}

inline fn matchZigConstRhs(after_const: []const u8) bool {
    const eq_idx = std.mem.indexOf(u8, after_const, " = ") orelse return false;
    if (eq_idx == 0) return false;
    // Ensure the name before ` = ` is a single identifier (no spaces).
    if (std.mem.indexOfScalar(u8, after_const[0..eq_idx], ' ') != null) return false;

    const rhs = after_const[eq_idx + 3 ..];
    if (rhs.len < 4) return false;
    return switch (rhs[0]) {
        's' => startsWithKeyword(rhs, "struct"),
        'e' => startsWithKeyword(rhs, "enum") or
            std.mem.startsWith(u8, rhs, "extern struct") or
            std.mem.startsWith(u8, rhs, "extern union"),
        'u' => startsWithKeyword(rhs, "union"),
        'p' => std.mem.startsWith(u8, rhs, "packed struct") or
            std.mem.startsWith(u8, rhs, "packed union"),
        else => false,
    };
}

inline fn eql4(s: []const u8, comptime lit: *const [4]u8) bool {
    return std.mem.readInt(u32, s[0..4], .little) == comptime std.mem.readInt(u32, lit, .little);
}

inline fn eql6(s: []const u8, comptime lit: *const [6]u8) bool {
    return std.mem.readInt(u32, s[0..4], .little) == (comptime std.mem.readInt(u32, lit[0..4], .little)) and
        std.mem.readInt(u16, s[4..6], .little) == (comptime std.mem.readInt(u16, lit[4..6], .little));
}

inline fn matchZig(t: []const u8) bool {
    return switch (t[0]) {
        'p' => blk: {
            if (t.len < 7 or !eql4(t, "pub ")) break :blk false;
            const rest = t[4..];
            break :blk switch (rest[0]) {
                'f' => rest.len >= 3 and rest[1] == 'n' and rest[2] == ' ',
                'c' => rest.len >= 6 and eql6(rest, "const ") and matchZigConstRhs(rest[6..]),
                'e' => std.mem.startsWith(u8, rest, "export fn ") or std.mem.startsWith(u8, rest, "extern fn "),
                'i' => std.mem.startsWith(u8, rest, "inline fn "),
                'n' => std.mem.startsWith(u8, rest, "noinline fn "),
                else => false,
            };
        },
        'f' => t.len >= 3 and t[1] == 'n' and t[2] == ' ',
        'c' => t.len >= 6 and eql6(t, "const ") and matchZigConstRhs(t[6..]),
        'e' => std.mem.startsWith(u8, t, "export fn ") or std.mem.startsWith(u8, t, "extern fn "),
        'i' => std.mem.startsWith(u8, t, "inline fn "),
        'n' => std.mem.startsWith(u8, t, "noinline fn "),
        't' => t.len >= 6 and eql6(t, "test \""),
        else => false,
    };
}

inline fn matchRust(t: []const u8) bool {
    return switch (t[0]) {
        'p' => blk: {
            if (t.len < 6 or t[1] != 'u' or t[2] != 'b') break :blk false;
            if (t[3] == ' ') {
                const rest = t[4..];
                break :blk switch (rest[0]) {
                    'f' => rest.len >= 3 and rest[1] == 'n' and rest[2] == ' ',
                    'a' => std.mem.startsWith(u8, rest, "async fn "),
                    's' => std.mem.startsWith(u8, rest, "struct "),
                    'e' => std.mem.startsWith(u8, rest, "enum "),
                    't' => std.mem.startsWith(u8, rest, "trait "),
                    else => false,
                };
            }
            if (t[3] == '(') {
                if (std.mem.indexOfScalar(u8, t, ')')) |close_idx| {
                    if (close_idx + 2 < t.len and t[close_idx + 1] == ' ') {
                        const rest = t[close_idx + 2 ..];
                        break :blk switch (rest[0]) {
                            'f' => rest.len >= 3 and rest[1] == 'n' and rest[2] == ' ',
                            'a' => std.mem.startsWith(u8, rest, "async fn "),
                            's' => std.mem.startsWith(u8, rest, "struct "),
                            'e' => std.mem.startsWith(u8, rest, "enum "),
                            't' => std.mem.startsWith(u8, rest, "trait "),
                            else => false,
                        };
                    }
                }
            }
            break :blk false;
        },
        'f' => t.len >= 3 and t[1] == 'n' and t[2] == ' ',
        'a' => std.mem.startsWith(u8, t, "async fn "),
        's' => std.mem.startsWith(u8, t, "struct "),
        'e' => std.mem.startsWith(u8, t, "enum "),
        't' => std.mem.startsWith(u8, t, "trait "),
        'i' => std.mem.startsWith(u8, t, "impl ") or std.mem.startsWith(u8, t, "impl<"),
        else => false,
    };
}

inline fn matchGo(t: []const u8) bool {
    if (t[0] == 'f') return std.mem.startsWith(u8, t, "func ");
    if (!std.mem.startsWith(u8, t, "type ")) return false;

    const rest = t["type ".len..];
    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return false;
    if (sp == 0) return false;
    var rhs = rest[sp + 1 ..];
    while (rhs.len > 0 and rhs[0] == ' ') : (rhs = rhs[1..]) {}
    return startsWithKeyword(rhs, "struct") or startsWithKeyword(rhs, "interface");
}

inline fn matchPython(t: []const u8) bool {
    return switch (t[0]) {
        'd' => t.len >= 4 and std.mem.eql(u8, t[0..4], "def "),
        'a' => std.mem.startsWith(u8, t, "async def "),
        'c' => std.mem.startsWith(u8, t, "class "),
        else => false,
    };
}

inline fn matchJsTs(t: []const u8) bool {
    return switch (t[0]) {
        'e' => std.mem.startsWith(u8, t, "export "),
        'f' => std.mem.startsWith(u8, t, "function "),
        'a' => std.mem.startsWith(u8, t, "async function "),
        'i' => std.mem.startsWith(u8, t, "interface "),
        't' => std.mem.startsWith(u8, t, "type "),
        'c' => blk: {
            if (std.mem.startsWith(u8, t, "class ")) break :blk true;
            if (!std.mem.startsWith(u8, t, "const ")) break :blk false;
            const rest = t["const ".len..];
            const eq = std.mem.indexOf(u8, rest, " = ") orelse break :blk false;
            if (eq == 0) break :blk false;
            const rhs = rest[eq + 3 ..];
            break :blk std.mem.startsWith(u8, rhs, "(") or
                std.mem.startsWith(u8, rhs, "async (") or
                std.mem.indexOf(u8, rhs, "=>") != null;
        },
        else => false,
    };
}

inline fn matchCCpp(raw_line: []const u8, indent_end: usize, t: []const u8) bool {
    const matched_decl: ?bool = switch (t[0]) {
        's' => if (std.mem.startsWith(u8, t, "struct ")) true else null,
        'e' => if (std.mem.startsWith(u8, t, "enum ")) true else null,
        'c' => if (std.mem.startsWith(u8, t, "class ")) true else null,
        't' => if (std.mem.startsWith(u8, t, "typedef ")) true else null,
        '#' => std.mem.startsWith(u8, t, "#define "),
        else => null,
    };
    if (matched_decl) |m| return m;

    // Non-indented function definition containing '(' and ending with '{' or ')'.
    if (indent_end != 0 or raw_line.len == 0) return false;
    if (t[0] == '/' or t[0] == '*' or t[0] == '{' or t[0] == '}') return false;
    const last = t[t.len - 1];
    if (last != '{' and last != ')') return false;
    if (std.mem.indexOfScalar(u8, t, '(') == null) return false;

    const excluded = [_][]const u8{
        "if ",     "if(",
        "for ",    "for(",
        "while ",  "while(",
        "switch ", "switch(",
        "return ", "else",
    };
    for (excluded) |kw| {
        if (std.mem.startsWith(u8, t, kw)) return false;
    }
    return true;
}

inline fn matchShell(t: []const u8) bool {
    if (t[0] == 'f' and std.mem.startsWith(u8, t, "function ")) return true;
    if (t.len < 3 or !isShellIdentStart(t[0])) return false;

    var i: usize = 1;
    while (i < t.len and isShellIdentCont(t[i])) : (i += 1) {}
    while (i < t.len and (t[i] == ' ' or t[i] == '\t')) : (i += 1) {}
    if (i + 1 >= t.len or t[i] != '(' or t[i + 1] != ')') return false;
    const after = t[i + 2 ..];
    return after.len == 0 or after[0] == ' ' or after[0] == '\t' or after[0] == '{';
}

inline fn matchMarkdown(t: []const u8) bool {
    return std.mem.startsWith(u8, t, "# ") or
        std.mem.startsWith(u8, t, "## ") or
        std.mem.startsWith(u8, t, "### ");
}

inline fn matchUnknown(t: []const u8) bool {
    return switch (t[0]) {
        'f' => std.mem.startsWith(u8, t, "fn ") or std.mem.startsWith(u8, t, "func "),
        'd' => std.mem.startsWith(u8, t, "def "),
        'c' => std.mem.startsWith(u8, t, "class "),
        's' => std.mem.startsWith(u8, t, "struct "),
        'i' => std.mem.startsWith(u8, t, "interface "),
        else => false,
    };
}

fn startsWithKeyword(s: []const u8, kw: []const u8) bool {
    if (!std.mem.startsWith(u8, s, kw)) return false;
    if (s.len == kw.len) return true;
    const next = s[kw.len];
    return next == ' ' or next == '\t' or next == '{' or next == '(' or next == '[';
}

fn isShellIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isShellIdentCont(c: u8) bool {
    return isShellIdentStart(c) or (c >= '0' and c <= '9') or c == '-';
}

// ============================================================================
// Tests
// ============================================================================

test "detectLang maps extensions accurately" {
    try std.testing.expectEqual(Lang.zig, detectLang("src/outline.zig"));
    try std.testing.expectEqual(Lang.rust, detectLang("lib.rs"));
    try std.testing.expectEqual(Lang.go, detectLang("cmd/server.go"));
    try std.testing.expectEqual(Lang.c_cpp, detectLang("main.c"));
    try std.testing.expectEqual(Lang.c_cpp, detectLang("hdr.h"));
    try std.testing.expectEqual(Lang.c_cpp, detectLang("impl.cc"));
    try std.testing.expectEqual(Lang.c_cpp, detectLang("impl.cpp"));
    try std.testing.expectEqual(Lang.c_cpp, detectLang("hdr.hpp"));
    try std.testing.expectEqual(Lang.python, detectLang("script.py"));
    try std.testing.expectEqual(Lang.js_ts, detectLang("app.js"));
    try std.testing.expectEqual(Lang.js_ts, detectLang("app.ts"));
    try std.testing.expectEqual(Lang.js_ts, detectLang("view.jsx"));
    try std.testing.expectEqual(Lang.js_ts, detectLang("view.tsx"));
    try std.testing.expectEqual(Lang.js_ts, detectLang("mod.mjs"));
    try std.testing.expectEqual(Lang.js_ts, detectLang("mod.cjs"));
    try std.testing.expectEqual(Lang.shell, detectLang("run.sh"));
    try std.testing.expectEqual(Lang.shell, detectLang("run.bash"));
    try std.testing.expectEqual(Lang.markdown, detectLang("README.md"));
    try std.testing.expectEqual(Lang.unknown, detectLang("data.json"));
    try std.testing.expectEqual(Lang.unknown, detectLang("Makefile"));
}

test "extractOutline zig" {
    const src =
        \\const std = @import("std");
        \\
        \\pub const Config = struct {
        \\    value: usize,
        \\
        \\    pub fn init(v: usize) Config {
        \\        return .{ .value = v };
        \\    }
        \\};
        \\
        \\const Flags = packed struct(u8) {
        \\    a: u8,
        \\};
        \\
        \\pub const Mode = enum { fast, slow };
        \\const Data = union(enum) { int: i32 };
        \\const CHeader = extern struct { x: u32 };
        \\
        \\export fn c_entry() void {}
        \\fn helper() void {}
        \\
        \\test "basic zig test" {
        \\    try std.testing.expect(true);
        \\}
    ;
    const out = try extractOutline(std.testing.allocator, .zig, src, 0);
    defer std.testing.allocator.free(out);

    const expected =
        \\L3: pub const Config = struct
        \\L6: pub fn init(v: usize) Config
        \\L11: const Flags = packed struct(u8)
        \\L15: pub const Mode = enum { fast, slow };
        \\L16: const Data = union(enum) { int: i32 };
        \\L17: const CHeader = extern struct { x: u32 };
        \\L19: export fn c_entry() void {}
        \\L20: fn helper() void {}
        \\L22: test "basic zig test"
        \\
    ;
    try std.testing.expectEqualStrings(expected, out);
}

test "extractOutline rust" {
    const src =
        \\use std::io;
        \\
        \\pub struct Server {
        \\    port: u16,
        \\}
        \\
        \\enum State {
        \\    Ready,
        \\}
        \\
        \\pub trait Handler {
        \\    fn handle(&self);
        \\}
        \\
        \\impl Server {
        \\    pub async fn run(&self) -> io::Result<()> {
        \\        Ok(())
        \\    }
        \\    async fn internal() {}
        \\}
    ;
    const out = try extractOutline(std.testing.allocator, .rust, src, 0);
    defer std.testing.allocator.free(out);

    const expected =
        \\L3: pub struct Server
        \\L7: enum State
        \\L11: pub trait Handler
        \\L12: fn handle(&self);
        \\L15: impl Server
        \\L16: pub async fn run(&self) -> io::Result<()>
        \\L19: async fn internal() {}
        \\
    ;
    try std.testing.expectEqualStrings(expected, out);
}

test "extractOutline go" {
    const src =
        \\package main
        \\
        \\type Config struct {
        \\    Port int
        \\}
        \\
        \\type Runner interface {
        \\    Run() error
        \\}
        \\
        \\func (c *Config) Start() error {
        \\    return nil
        \\}
        \\
        \\func main() {
        \\}
    ;
    const out = try extractOutline(std.testing.allocator, .go, src, 0);
    defer std.testing.allocator.free(out);

    const expected =
        \\L3: type Config struct
        \\L7: type Runner interface
        \\L11: func (c *Config) Start() error
        \\L15: func main()
        \\
    ;
    try std.testing.expectEqualStrings(expected, out);
}

test "extractOutline python preserves indentation up to 4 spaces" {
    const src =
        \\import os
        \\
        \\class Worker:
        \\    def __init__(self, name: str):
        \\        self.name = name
        \\
        \\    async def run(self):
        \\        def inner():
        \\            pass
        \\        return inner()
        \\
        \\def top_level(x):
        \\    return x
    ;
    const out = try extractOutline(std.testing.allocator, .python, src, 0);
    defer std.testing.allocator.free(out);

    const expected =
        \\L3: class Worker
        \\L4:     def __init__(self, name: str)
        \\L7:     async def run(self)
        \\L8:     def inner()
        \\L12: def top_level(x)
        \\
    ;
    try std.testing.expectEqualStrings(expected, out);
}

test "extractOutline js_ts" {
    const src =
        \\import { x } from './x';
        \\
        \\export interface Options {
        \\    retries: number;
        \\}
        \\
        \\type ID = string;
        \\
        \\class Client {
        \\}
        \\
        \\async function fetchAll(url: string) {
        \\    return url;
        \\}
        \\
        \\function helper() {
        \\}
        \\
        \\const add = (a: number, b: number) => a + b;
        \\const inc = x => x + 1;
        \\const plain = 42;
    ;
    const out = try extractOutline(std.testing.allocator, .js_ts, src, 0);
    defer std.testing.allocator.free(out);

    const expected =
        \\L3: export interface Options
        \\L7: type ID = string;
        \\L9: class Client
        \\L12: async function fetchAll(url: string)
        \\L16: function helper()
        \\L19: const add = (a: number, b: number) => a + b;
        \\L20: const inc = x => x + 1;
        \\
    ;
    try std.testing.expectEqualStrings(expected, out);
}

test "extractOutline c_cpp" {
    const src =
        \\#include <stdio.h>
        \\#define MAX_ITEMS 64
        \\
        \\typedef unsigned long u64;
        \\
        \\struct Point {
        \\    int x;
        \\};
        \\
        \\enum Color { RED, BLUE };
        \\
        \\class Engine {
        \\};
        \\
        \\static int compute(int a, int b)
        \\{
        \\    if (a > b) {
        \\        return a;
        \\    }
        \\    return b;
        \\}
        \\
        \\int main(int argc, char **argv) {
        \\    return 0;
        \\}
    ;
    const out = try extractOutline(std.testing.allocator, .c_cpp, src, 0);
    defer std.testing.allocator.free(out);

    const expected =
        \\L2: #define MAX_ITEMS 64
        \\L4: typedef unsigned long u64;
        \\L6: struct Point
        \\L10: enum Color { RED, BLUE };
        \\L12: class Engine
        \\L15: static int compute(int a, int b)
        \\L23: int main(int argc, char **argv)
        \\
    ;
    try std.testing.expectEqualStrings(expected, out);
}

test "extractOutline shell" {
    const src =
        \\#!/usr/bin/env bash
        \\set -euo pipefail
        \\
        \\function deploy {
        \\    echo "deploying"
        \\}
        \\
        \\build_all() {
        \\    echo "building"
        \\}
        \\
        \\# comment() {
    ;
    const out = try extractOutline(std.testing.allocator, .shell, src, 0);
    defer std.testing.allocator.free(out);

    const expected =
        \\L4: function deploy
        \\L8: build_all()
        \\
    ;
    try std.testing.expectEqualStrings(expected, out);
}

test "extractOutline markdown" {
    const src =
        \\# Title
        \\Some body text.
        \\## Overview
        \\### Details
        \\#### Too deep
    ;
    const out = try extractOutline(std.testing.allocator, .markdown, src, 0);
    defer std.testing.allocator.free(out);

    const expected =
        \\L1: # Title
        \\L3: ## Overview
        \\L4: ### Details
        \\
    ;
    try std.testing.expectEqualStrings(expected, out);
}

test "extractOutline unknown fallback" {
    const src =
        \\// header
        \\fn alpha() {}
        \\func beta() {}
        \\def gamma():
        \\class Delta {}
        \\struct Epsilon {}
        \\interface Zeta {}
        \\let ignored = 1
    ;
    const out = try extractOutline(std.testing.allocator, .unknown, src, 0);
    defer std.testing.allocator.free(out);

    const expected =
        \\L2: fn alpha() {}
        \\L3: func beta() {}
        \\L4: def gamma()
        \\L5: class Delta {}
        \\L6: struct Epsilon {}
        \\L7: interface Zeta {}
        \\
    ;
    try std.testing.expectEqualStrings(expected, out);
}

test "extractOutline respects max_symbols cap and clamps long signatures" {
    const long_name: [150]u8 = @splat('a');
    const src = "pub fn " ++ &long_name ++ "() void {\n}\npub fn second() void {}\npub fn third() void {}\n";

    const capped = try extractOutline(std.testing.allocator, .zig, src, 2);
    defer std.testing.allocator.free(capped);

    const nl1 = std.mem.indexOfScalar(u8, capped, '\n').?;
    const first_line = capped[0..nl1];
    try std.testing.expect(std.mem.startsWith(u8, first_line, "L1: pub fn "));
    // "L1: " is 4 bytes + 120 bytes max signature = 124 bytes.
    try std.testing.expectEqual(@as(usize, 4 + max_signature_bytes), first_line.len);

    const rest = capped[nl1 + 1 ..];
    try std.testing.expectEqualStrings("L3: pub fn second() void {}\n", rest);
}

test "outlinePath handles single file and recursive directory walk with skips and caps" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    try tmp.dir.writeFile(io, .{
        .sub_path = "main.zig",
        .data = "pub fn main() void {}\nfn helper() void {}\n",
    });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{
        .sub_path = "sub/app.py",
        .data = "class App:\n    def run(self):\n        pass\n",
    });
    // Binary file with .zig extension should be skipped.
    try tmp.dir.writeFile(io, .{
        .sub_path = "binary.zig",
        .data = "pub fn nope() void {}\x00\x01\x02",
    });
    // Unknown extension should be skipped in directory walk.
    try tmp.dir.writeFile(io, .{
        .sub_path = "notes.txt",
        .data = "fn ignored() {}\n",
    });
    // Skipped directories: hidden and node_modules.
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".git/hook.sh",
        .data = "function should_skip {\n}\n",
    });
    try tmp.dir.createDirPath(io, "node_modules");
    try tmp.dir.writeFile(io, .{
        .sub_path = "node_modules/pkg.js",
        .data = "export function skipped() {}\n",
    });

    // Single file mode.
    const single = try outlinePath(io, std.testing.allocator, root_path, "main.zig", 10, 10, 4096);
    defer std.testing.allocator.free(single);
    try std.testing.expectEqualStrings(
        "== main.zig ==\nL1: pub fn main() void {}\nL2: fn helper() void {}\n",
        single,
    );

    // Directory walk mode.
    const walked = try outlinePath(io, std.testing.allocator, root_path, ".", 10, 10, 4096);
    defer std.testing.allocator.free(walked);
    try std.testing.expectEqualStrings(
        "== main.zig ==\nL1: pub fn main() void {}\nL2: fn helper() void {}\n== sub/app.py ==\nL1: class App\nL2:     def run(self)\n",
        walked,
    );

    // max_files = 1 stops after first file.
    const one_file = try outlinePath(io, std.testing.allocator, root_path, ".", 1, 10, 4096);
    defer std.testing.allocator.free(one_file);
    try std.testing.expectEqualStrings(
        "== main.zig ==\nL1: pub fn main() void {}\nL2: fn helper() void {}\n",
        one_file,
    );

    // max_symbols_per_file = 1 caps symbols per file.
    const one_sym = try outlinePath(io, std.testing.allocator, root_path, ".", 10, 1, 4096);
    defer std.testing.allocator.free(one_sym);
    try std.testing.expectEqualStrings(
        "== main.zig ==\nL1: pub fn main() void {}\n== sub/app.py ==\nL1: class App\n",
        one_sym,
    );

    // max_output_bytes caps total output.
    const small_cap = try outlinePath(io, std.testing.allocator, root_path, ".", 10, 10, 45);
    defer std.testing.allocator.free(small_cap);
    try std.testing.expect(small_cap.len <= 45);
    try std.testing.expect(std.mem.startsWith(u8, small_cap, "== main.zig ==\n"));
}
