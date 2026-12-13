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

/// Maximum signature length emitted per outline line (in bytes), matching `outline.zig`.
const max_signature_bytes: usize = 120;
/// SIMD vector width for query scanning and newline counting.
const simd_lanes: usize = std.simd.suggestVectorLength(u8) orelse 16;

/// Scans `content` for symbol definitions matching `query` and appends
/// formatted `<path>:<line>: <signature>\n` lines to `out`.
///
/// Matches `outline.extractOutline`'s per-line symbol classification rules
/// without allocating intermediate outline buffers.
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
    if (std.mem.indexOfScalar(u8, query, '\n') != null) return 0;

    const needle = Needle.init(query, exact);
    return findInContentWithNeedle(allocator, lang, path, content, needle, max_hits, out);
}

inline fn findInContentWithNeedle(
    allocator: std.mem.Allocator,
    lang: outline.Lang,
    path: []const u8,
    content: []const u8,
    needle: Needle,
    max_hits: usize,
    out: *std.ArrayList(u8),
) !usize {
    const query = needle.needle;
    const exact = needle.exact;
    if (query.len == 0 or content.len == 0) return 0;

    var hits: usize = 0;
    var search_pos: usize = 0;
    var search_line_no: usize = 1;

    while (search_pos < content.len) {
        const hit = needle.indexOfPosCountLines(content, search_pos) orelse break;
        const match_idx = hit.pos;
        const match_line_no = search_line_no + hit.newlines;

        // Locate the enclosing line [line_start..line_end].
        const line_start = if (std.mem.lastIndexOfScalar(u8, content[search_pos..match_idx], '\n')) |rel_nl|
            search_pos + rel_nl + 1
        else
            search_pos;
        const nl = std.mem.indexOfScalarPos(u8, content, match_idx + query.len, '\n');
        const line_end = nl orelse content.len;

        const raw_line = content[line_start..line_end];
        if (extractLineSignature(lang, raw_line)) |sig_info| {
            const sig = sig_info.sig;
            const sig_abs_start = line_start + sig_info.offset;
            const sig_abs_end = sig_abs_start + sig.len;

            const matched = if (exact) blk: {
                if (match_idx >= sig_abs_start and match_idx + query.len <= sig_abs_end) {
                    const rel = match_idx - sig_abs_start;
                    const left_ok = rel == 0 or !isIdentChar(sig[rel - 1]);
                    const end = rel + query.len;
                    const right_ok = end == sig.len or !isIdentChar(sig[end]);
                    if (left_ok and right_ok) break :blk true;
                }
                break :blk containsExactIdent(sig, query);
            } else blk: {
                if (match_idx >= sig_abs_start and match_idx + query.len <= sig_abs_end) {
                    break :blk true;
                }
                break :blk needle.containsInSlice(sig);
            };

            if (matched) {
                const max_needed = path.len + 1 + 20 + 2 + sig.len + 1;
                if (hits == 0 and out.items.len == 0) {
                    const reserve: usize = if (max_hits != 0) @as(usize, @min(max_hits, 64)) * 72 else 1024;
                    try out.ensureUnusedCapacity(allocator, @max(max_needed, reserve));
                } else if (out.capacity - out.items.len < max_needed) {
                    @branchHint(.cold);
                    try out.ensureUnusedCapacity(allocator, max_needed);
                }
                const base = out.items.len;
                const dst = out.items.ptr + base;
                var off: usize = 0;
                @memcpy(dst[off .. off + path.len], path);
                off += path.len;
                dst[off] = ':';
                off += 1;
                off += writeUsize(dst + off, match_line_no);
                dst[off] = ':';
                dst[off + 1] = ' ';
                off += 2;
                @memcpy(dst[off .. off + sig.len], sig);
                off += sig.len;
                dst[off] = '\n';
                out.items.len = base + off + 1;

                hits += 1;
                if (max_hits != 0 and hits >= max_hits) break;
            }
        }

        search_pos = if (nl) |idx| idx + 1 else content.len;
        search_line_no = match_line_no + 1;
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

    if (query.len == 0 or std.mem.indexOfScalar(u8, query, '\n') != null) {
        return std.fmt.allocPrint(allocator, "no symbols matching '{s}'\n", .{query});
    }

    var base_dir = if (std.fs.path.isAbsolute(root))
        try Io.Dir.openDirAbsolute(io, root, .{ .iterate = true })
    else
        try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer base_dir.close(io);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);

    var path_buf: std.ArrayList(u8) = .empty;
    defer path_buf.deinit(allocator);

    var state: WalkState = .{
        .io = io,
        .allocator = allocator,
        .needle = Needle.init(query, exact),
        .max_results = max_results,
        .is_cred = is_cred,
        .out = &out,
        .scratch = &scratch,
        .path_buf = &path_buf,
    };

    try walkDir(&state, base_dir, 0);

    if (state.hits == 0) {
        out.deinit(allocator);
        return std.fmt.allocPrint(allocator, "no symbols matching '{s}'\n", .{query});
    }

    return out.toOwnedSlice(allocator);
}

const WalkState = struct {
    io: Io,
    allocator: std.mem.Allocator,
    needle: Needle,
    max_results: usize,
    is_cred: *const fn ([]const u8) bool,
    out: *std.ArrayList(u8),
    scratch: *std.ArrayList(u8),
    path_buf: *std.ArrayList(u8),
    hits: usize = 0,
    stopped: bool = false,
};

const DirEntryItem = struct {
    name_start: u32,
    name_len: u32,
    kind: Io.File.Kind,
    lang: outline.Lang,

    fn lessThan(buf: []const u8, a: DirEntryItem, b: DirEntryItem) bool {
        const an = buf[a.name_start .. a.name_start + a.name_len];
        const bn = buf[b.name_start .. b.name_start + b.name_len];
        return std.mem.order(u8, an, bn) == .lt;
    }
};

/// Reads up to `max_file_bytes` from `name` into the reusable `scratch` buffer,
/// sniffing the first `binary_sniff_bytes` (4 KiB) for NUL bytes before reading
/// the rest of the file. Returns `null` for empty, binary, unreadable, or
/// oversized files.
fn readTextFileSniffed(
    io: Io,
    allocator: std.mem.Allocator,
    dir: Io.Dir,
    name: []const u8,
    scratch: *std.ArrayList(u8),
) !?[]const u8 {
    var file = dir.openFile(io, name, .{}) catch return null;
    defer file.close(io);

    scratch.clearRetainingCapacity();
    try scratch.ensureTotalCapacity(allocator, binary_sniff_bytes);

    // Phase 1: sniff up to the first 4 KiB directly into `scratch`.
    const dst0 = scratch.allocatedSlice()[0..binary_sniff_bytes];
    var sniff_len: usize = 0;
    var hit_eof = false;
    while (sniff_len < binary_sniff_bytes) {
        var bufs = [_][]u8{dst0[sniff_len..]};
        const n = file.readStreaming(io, &bufs) catch |err| switch (err) {
            error.EndOfStream => {
                hit_eof = true;
                break;
            },
            else => return null,
        };
        if (n == 0) {
            hit_eof = true;
            break;
        }
        sniff_len += n;
    }

    if (sniff_len == 0) return null;
    if (std.mem.indexOfScalar(u8, dst0[0..sniff_len], 0) != null) return null;
    scratch.items.len = sniff_len;

    if (hit_eof) return scratch.items;

    // Phase 2: file is > 4 KiB and non-binary in its prefix; check size to skip
    // oversized files without reading up to 512 KiB and pre-size `scratch`.
    if (file.stat(io)) |st| {
        if (st.size > max_file_bytes) return null;
        if (st.size > scratch.capacity) {
            try scratch.ensureTotalCapacity(allocator, @intCast(st.size));
        }
    } else |_| {}

    while (true) {
        const remaining_cap = max_file_bytes + 1 - scratch.items.len;
        if (remaining_cap == 0) return null;

        const want = @min(remaining_cap, 64 * 1024);
        if (scratch.capacity - scratch.items.len < want) {
            try scratch.ensureUnusedCapacity(allocator, want);
        }
        const avail = @min(scratch.capacity - scratch.items.len, remaining_cap);
        var bufs = [_][]u8{scratch.allocatedSlice()[scratch.items.len .. scratch.items.len + avail]};
        const n = file.readStreaming(io, &bufs) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return null,
        };
        if (n == 0) break;
        scratch.items.len += n;
        if (scratch.items.len > max_file_bytes) return null;
    }

    return scratch.items;
}

fn walkDir(
    state: *WalkState,
    dir: Io.Dir,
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
        var lang: outline.Lang = .unknown;
        if (entry.kind == .directory) {
            if (shouldSkipDir(entry.name)) continue;
        } else if (entry.kind == .file) {
            lang = outline.detectLang(entry.name);
            if (lang == .unknown) continue;
        } else {
            continue;
        }

        const name_start: u32 = @intCast(name_buf.items.len);
        try name_buf.appendSlice(state.allocator, entry.name);
        try entries.append(state.allocator, .{
            .name_start = name_start,
            .name_len = @intCast(entry.name.len),
            .kind = entry.kind,
            .lang = lang,
        });
    }

    std.mem.sort(DirEntryItem, entries.items, name_buf.items, DirEntryItem.lessThan);

    const base_path_len = state.path_buf.items.len;

    // Search files in this directory first, then recurse into subdirectories.
    for (entries.items) |item| {
        if (state.stopped) return;
        if (item.kind != .file) continue;

        const name = name_buf.items[item.name_start .. item.name_start + item.name_len];
        state.path_buf.shrinkRetainingCapacity(base_path_len);
        if (base_path_len != 0) try state.path_buf.append(state.allocator, '/');
        try state.path_buf.appendSlice(state.allocator, name);
        const rel_path = state.path_buf.items;

        if (state.is_cred(rel_path)) continue;

        const content = (try readTextFileSniffed(state.io, state.allocator, dir, name, state.scratch)) orelse continue;

        const remaining = if (state.max_results == 0)
            0
        else
            state.max_results - state.hits;

        const found = try findInContentWithNeedle(
            state.allocator,
            item.lang,
            rel_path,
            content,
            state.needle,
            remaining,
            state.out,
        );
        state.hits += found;

        if (state.max_results != 0 and state.hits >= state.max_results) {
            state.stopped = true;
            return;
        }
    }

    state.path_buf.shrinkRetainingCapacity(base_path_len);
    if (depth >= max_walk_depth) return;

    for (entries.items) |item| {
        if (state.stopped) return;
        if (item.kind != .directory) continue;

        const name = name_buf.items[item.name_start .. item.name_start + item.name_len];
        state.path_buf.shrinkRetainingCapacity(base_path_len);
        if (base_path_len != 0) try state.path_buf.append(state.allocator, '/');
        try state.path_buf.appendSlice(state.allocator, name);

        if (state.is_cred(state.path_buf.items)) continue;

        var sub = dir.openDir(state.io, name, .{ .iterate = true }) catch continue;
        defer sub.close(state.io);

        try walkDir(state, sub, depth + 1);
    }
    state.path_buf.shrinkRetainingCapacity(base_path_len);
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

const Needle = struct {
    const Vec = @Vector(simd_lanes, u8);
    const MaskInt = @Int(.unsigned, simd_lanes);

    const Hit = struct {
        pos: usize,
        newlines: usize,
    };

    needle: []const u8,
    exact: bool,
    last_off: usize,
    mask0: u8,
    val0: u8,
    mask1: u8,
    val1: u8,
    mask0_vec: Vec,
    val0_vec: Vec,
    mask1_vec: Vec,
    val1_vec: Vec,
    use_simd_verify: bool,
    full_mask: @Vector(16, u8),
    full_val: @Vector(16, u8),
    valid_bits: u16,

    fn init(needle: []const u8, exact: bool) Needle {
        const b0 = needle[0];
        const mask0: u8 = if (!exact and std.ascii.isAlphabetic(b0)) 0x20 else 0x00;
        const val0: u8 = b0 | mask0;
        const last_off = needle.len - 1;
        const b1 = needle[last_off];
        const mask1: u8 = if (!exact and std.ascii.isAlphabetic(b1)) 0x20 else 0x00;
        const val1: u8 = b1 | mask1;

        var full_mask_arr: [16]u8 = @splat(0);
        var full_val_arr: [16]u8 = @splat(0);
        const use_simd_verify = needle.len >= 3 and needle.len <= 16;
        const valid_bits: u16 = if (use_simd_verify)
            @intCast((@as(u32, 1) << @intCast(needle.len)) - 1)
        else
            0;
        if (use_simd_verify) {
            for (needle, 0..) |ch, k| {
                const m: u8 = if (!exact and std.ascii.isAlphabetic(ch)) 0x20 else 0x00;
                full_mask_arr[k] = m;
                full_val_arr[k] = ch | m;
            }
        }

        return .{
            .needle = needle,
            .exact = exact,
            .last_off = last_off,
            .mask0 = mask0,
            .val0 = val0,
            .mask1 = mask1,
            .val1 = val1,
            .mask0_vec = @splat(mask0),
            .val0_vec = @splat(val0),
            .mask1_vec = @splat(mask1),
            .val1_vec = @splat(val1),
            .use_simd_verify = use_simd_verify,
            .full_mask = full_mask_arr,
            .full_val = full_val_arr,
            .valid_bits = valid_bits,
        };
    }

    inline fn matchesInner(self: *const Needle, haystack: []const u8, cand: usize) bool {
        if (self.needle.len <= 2) return true;
        if (self.use_simd_verify and cand + 16 <= haystack.len) {
            const v: @Vector(16, u8) = haystack[cand..][0..16].*;
            const m: u16 = @bitCast((v | self.full_mask) == self.full_val);
            return (m & self.valid_bits) == self.valid_bits;
        }
        if (self.exact) {
            return std.mem.eql(u8, haystack[cand + 1 .. cand + self.last_off], self.needle[1..self.last_off]);
        }
        return std.ascii.eqlIgnoreCase(haystack[cand + 1 .. cand + self.last_off], self.needle[1..self.last_off]);
    }

    inline fn sumAcc(acc: Vec) usize {
        return @reduce(.Add, @as(@Vector(simd_lanes, u16), acc));
    }

    fn containsInSlice(self: *const Needle, haystack: []const u8) bool {
        return self.indexOfPosCountLines(haystack, 0) != null;
    }

    fn indexOfPosCountLines(self: *const Needle, haystack: []const u8, start: usize) ?Hit {
        const needle = self.needle;
        if (start >= haystack.len or needle.len > haystack.len - start) return null;

        const limit = haystack.len - needle.len + 1;
        const nl_vec: Vec = @splat('\n');
        const ones: Vec = @splat(1);
        const zeros: Vec = @splat(0);

        var i = start;
        var total_nl: usize = 0;
        var nl_acc: Vec = zeros;
        var batch: usize = 0;

        if (needle.len == 1) {
            while (i + simd_lanes <= limit) : (i += simd_lanes) {
                const v0: Vec = haystack[i..][0..simd_lanes].*;
                const bits: MaskInt = @bitCast((v0 | self.mask0_vec) == self.val0_vec);
                if (bits != 0) {
                    const bit = @ctz(bits);
                    const nl_bits: MaskInt = @bitCast(v0 == nl_vec);
                    const before_mask = (@as(MaskInt, 1) << @intCast(bit)) - 1;
                    total_nl += sumAcc(nl_acc) + @popCount(nl_bits & before_mask);
                    return .{ .pos = i + bit, .newlines = total_nl };
                }
                nl_acc +%= @select(u8, v0 == nl_vec, ones, zeros);
                batch += 1;
                if (batch == 255) {
                    total_nl += sumAcc(nl_acc);
                    nl_acc = zeros;
                    batch = 0;
                }
            }
            if (batch != 0) {
                total_nl += sumAcc(nl_acc);
            }
            while (i < limit) : (i += 1) {
                if ((haystack[i] | self.mask0) == self.val0) {
                    return .{ .pos = i, .newlines = total_nl };
                }
                total_nl += @intFromBool(haystack[i] == '\n');
            }
            return null;
        }

        const last_off = self.last_off;
        const mask0_v = self.mask0_vec;
        const val0_v = self.val0_vec;
        const mask1_v = self.mask1_vec;
        const val1_v = self.val1_vec;

        // 2x-unrolled SIMD loop (32 bytes per iteration on 16-lane SSE2).
        const step2 = simd_lanes * 2;
        while (i + step2 <= limit) : (i += step2) {
            const v0a: Vec = haystack[i..][0..simd_lanes].*;
            const v1a: Vec = haystack[i + last_off ..][0..simd_lanes].*;
            const v0b: Vec = haystack[i + simd_lanes ..][0..simd_lanes].*;
            const v1b: Vec = haystack[i + simd_lanes + last_off ..][0..simd_lanes].*;

            const eqa = ((v0a | mask0_v) == val0_v) & ((v1a | mask1_v) == val1_v);
            const eqb = ((v0b | mask0_v) == val0_v) & ((v1b | mask1_v) == val1_v);

            if (@as(MaskInt, @bitCast(eqa | eqb)) != 0) {
                var bits_a: MaskInt = @bitCast(eqa);
                while (bits_a != 0) {
                    const bit = @ctz(bits_a);
                    const cand = i + bit;
                    if (self.matchesInner(haystack, cand)) {
                        const nl_bits: MaskInt = @bitCast(v0a == nl_vec);
                        const before_mask = (@as(MaskInt, 1) << @intCast(bit)) - 1;
                        total_nl += sumAcc(nl_acc) + @popCount(nl_bits & before_mask);
                        return .{ .pos = cand, .newlines = total_nl };
                    }
                    bits_a &= bits_a - 1;
                }
                nl_acc +%= @select(u8, v0a == nl_vec, ones, zeros);

                var bits_b: MaskInt = @bitCast(eqb);
                while (bits_b != 0) {
                    const bit = @ctz(bits_b);
                    const cand = i + simd_lanes + bit;
                    if (self.matchesInner(haystack, cand)) {
                        const nl_bits: MaskInt = @bitCast(v0b == nl_vec);
                        const before_mask = (@as(MaskInt, 1) << @intCast(bit)) - 1;
                        total_nl += sumAcc(nl_acc) + @popCount(nl_bits & before_mask);
                        return .{ .pos = cand, .newlines = total_nl };
                    }
                    bits_b &= bits_b - 1;
                }
                nl_acc +%= @select(u8, v0b == nl_vec, ones, zeros);
            } else {
                nl_acc +%= @select(u8, v0a == nl_vec, ones, zeros);
                nl_acc +%= @select(u8, v0b == nl_vec, ones, zeros);
            }

            batch += 2;
            if (batch >= 254) {
                total_nl += sumAcc(nl_acc);
                nl_acc = zeros;
                batch = 0;
            }
        }

        while (i + simd_lanes <= limit) : (i += simd_lanes) {
            const v0: Vec = haystack[i..][0..simd_lanes].*;
            const v1: Vec = haystack[i + last_off ..][0..simd_lanes].*;
            const eq = ((v0 | mask0_v) == val0_v) & ((v1 | mask1_v) == val1_v);
            var bits: MaskInt = @bitCast(eq);
            if (bits != 0) {
                while (bits != 0) {
                    const bit = @ctz(bits);
                    const cand = i + bit;
                    if (self.matchesInner(haystack, cand)) {
                        const nl_bits: MaskInt = @bitCast(v0 == nl_vec);
                        const before_mask = (@as(MaskInt, 1) << @intCast(bit)) - 1;
                        total_nl += sumAcc(nl_acc) + @popCount(nl_bits & before_mask);
                        return .{ .pos = cand, .newlines = total_nl };
                    }
                    bits &= bits - 1;
                }
            }
            nl_acc +%= @select(u8, v0 == nl_vec, ones, zeros);
            batch += 1;
            if (batch == 255) {
                total_nl += sumAcc(nl_acc);
                nl_acc = zeros;
                batch = 0;
            }
        }

        if (batch != 0) {
            total_nl += sumAcc(nl_acc);
        }

        while (i < limit) : (i += 1) {
            if ((haystack[i] | self.mask0) == self.val0 and (haystack[i + last_off] | self.mask1) == self.val1) {
                if (self.matchesInner(haystack, i)) {
                    return .{ .pos = i, .newlines = total_nl };
                }
            }
            total_nl += @intFromBool(haystack[i] == '\n');
        }
        return null;
    }
};

const digit_pairs =
    "00010203040506070809" ++
    "10111213141516171819" ++
    "20212223242526272829" ++
    "30313233343536373839" ++
    "40414243444546474849" ++
    "50515253545556575859" ++
    "60616263646566676869" ++
    "70717273747576777879" ++
    "80818283848586878889" ++
    "90919293949596979899";

inline fn writeUsize(dst: [*]u8, value: usize) usize {
    if (value < 10) {
        dst[0] = @intCast('0' + value);
        return 1;
    }
    if (value < 100) {
        const idx = value * 2;
        dst[0] = digit_pairs[idx];
        dst[1] = digit_pairs[idx + 1];
        return 2;
    }
    if (value < 1000) {
        const hi = value / 100;
        const lo = (value % 100) * 2;
        dst[0] = @intCast('0' + hi);
        dst[1] = digit_pairs[lo];
        dst[2] = digit_pairs[lo + 1];
        return 3;
    }
    if (value < 10000) {
        const hi = (value / 100) * 2;
        const lo = (value % 100) * 2;
        dst[0] = digit_pairs[hi];
        dst[1] = digit_pairs[hi + 1];
        dst[2] = digit_pairs[lo];
        dst[3] = digit_pairs[lo + 1];
        return 4;
    }
    var buf: [20]u8 = undefined;
    var n = value;
    var idx: usize = buf.len;
    while (n >= 100) {
        const rem = (n % 100) * 2;
        n /= 100;
        idx -= 2;
        buf[idx] = digit_pairs[rem];
        buf[idx + 1] = digit_pairs[rem + 1];
    }
    if (n >= 10) {
        const rem = n * 2;
        idx -= 2;
        buf[idx] = digit_pairs[rem];
        buf[idx + 1] = digit_pairs[rem + 1];
    } else {
        idx -= 1;
        buf[idx] = @intCast('0' + n);
    }
    const len = buf.len - idx;
    @memcpy(dst[0..len], buf[idx..]);
    return len;
}

const SigInfo = struct {
    sig: []const u8,
    offset: usize,
};

fn extractLineSignature(lang: outline.Lang, raw_line: []const u8) ?SigInfo {
    const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
        raw_line[0 .. raw_line.len - 1]
    else
        raw_line;

    if (line.len == 0) return null;

    const indent_end = skipIndent(line);
    const trimmed_left = line[indent_end..];
    if (trimmed_left.len == 0) return null;

    const trimmed = trimRightSpaces(trimmed_left);
    if (trimmed.len == 0) return null;

    if (!matchesSymbol(lang, line, indent_end, trimmed)) return null;

    const cleaned = trimTrailingSyntax(trimmed);
    if (cleaned.len == 0) return null;

    const sig_cap = if (lang == .python)
        max_signature_bytes - @min(visualIndent(line[0..indent_end]), 4)
    else
        max_signature_bytes;

    const sig = clampUtf8(cleaned, sig_cap);
    if (sig.len == 0) return null;

    return .{
        .sig = sig,
        .offset = indent_end,
    };
}

fn skipIndent(line: []const u8) usize {
    var i: usize = 0;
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

fn trimRightSpaces(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and (s[end - 1] == ' ' or s[end - 1] == '\t' or s[end - 1] == '\r')) : (end -= 1) {}
    return s[0..end];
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

fn matchesSymbol(lang: outline.Lang, raw_line: []const u8, indent_end: usize, trimmed: []const u8) bool {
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

fn matchZig(t: []const u8) bool {
    if (std.mem.startsWith(u8, t, "pub fn ") or
        std.mem.startsWith(u8, t, "fn ") or
        std.mem.startsWith(u8, t, "export fn ") or
        std.mem.startsWith(u8, t, "pub export fn ") or
        std.mem.startsWith(u8, t, "pub inline fn ") or
        std.mem.startsWith(u8, t, "inline fn ") or
        std.mem.startsWith(u8, t, "pub noinline fn ") or
        std.mem.startsWith(u8, t, "noinline fn ") or
        std.mem.startsWith(u8, t, "extern fn ") or
        std.mem.startsWith(u8, t, "pub extern fn ") or
        std.mem.startsWith(u8, t, "test \""))
    {
        return true;
    }

    const after_const = if (std.mem.startsWith(u8, t, "pub const "))
        t["pub const ".len..]
    else if (std.mem.startsWith(u8, t, "const "))
        t["const ".len..]
    else
        return false;

    const eq_idx = std.mem.indexOf(u8, after_const, " = ") orelse return false;
    if (eq_idx == 0) return false;
    if (std.mem.indexOfScalar(u8, after_const[0..eq_idx], ' ') != null) return false;

    const rhs = after_const[eq_idx + 3 ..];
    return startsWithKeyword(rhs, "struct") or
        startsWithKeyword(rhs, "enum") or
        startsWithKeyword(rhs, "union") or
        std.mem.startsWith(u8, rhs, "packed struct") or
        std.mem.startsWith(u8, rhs, "extern struct") or
        std.mem.startsWith(u8, rhs, "packed union") or
        std.mem.startsWith(u8, rhs, "extern union");
}

fn matchRust(t: []const u8) bool {
    if (std.mem.startsWith(u8, t, "pub fn ") or
        std.mem.startsWith(u8, t, "fn ") or
        std.mem.startsWith(u8, t, "pub async fn ") or
        std.mem.startsWith(u8, t, "async fn ") or
        std.mem.startsWith(u8, t, "pub struct ") or
        std.mem.startsWith(u8, t, "struct ") or
        std.mem.startsWith(u8, t, "pub enum ") or
        std.mem.startsWith(u8, t, "enum ") or
        std.mem.startsWith(u8, t, "pub trait ") or
        std.mem.startsWith(u8, t, "trait ") or
        std.mem.startsWith(u8, t, "impl ") or
        std.mem.startsWith(u8, t, "impl<"))
    {
        return true;
    }
    if (std.mem.startsWith(u8, t, "pub(")) {
        if (std.mem.indexOfScalar(u8, t, ')')) |close_idx| {
            if (close_idx + 2 < t.len and t[close_idx + 1] == ' ') {
                const rest = t[close_idx + 2 ..];
                return std.mem.startsWith(u8, rest, "fn ") or
                    std.mem.startsWith(u8, rest, "async fn ") or
                    std.mem.startsWith(u8, rest, "struct ") or
                    std.mem.startsWith(u8, rest, "enum ") or
                    std.mem.startsWith(u8, rest, "trait ");
            }
        }
    }
    return false;
}

fn matchGo(t: []const u8) bool {
    if (std.mem.startsWith(u8, t, "func ")) return true;
    if (!std.mem.startsWith(u8, t, "type ")) return false;

    const rest = t["type ".len..];
    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return false;
    if (sp == 0) return false;
    var rhs = rest[sp + 1 ..];
    while (rhs.len > 0 and rhs[0] == ' ') : (rhs = rhs[1..]) {}
    return startsWithKeyword(rhs, "struct") or startsWithKeyword(rhs, "interface");
}

fn matchPython(t: []const u8) bool {
    return std.mem.startsWith(u8, t, "def ") or
        std.mem.startsWith(u8, t, "async def ") or
        std.mem.startsWith(u8, t, "class ");
}

fn matchJsTs(t: []const u8) bool {
    if (std.mem.startsWith(u8, t, "export ") or
        std.mem.startsWith(u8, t, "function ") or
        std.mem.startsWith(u8, t, "async function ") or
        std.mem.startsWith(u8, t, "class ") or
        std.mem.startsWith(u8, t, "interface ") or
        std.mem.startsWith(u8, t, "type "))
    {
        return true;
    }
    if (std.mem.startsWith(u8, t, "const ")) {
        const rest = t["const ".len..];
        const eq = std.mem.indexOf(u8, rest, " = ") orelse return false;
        if (eq == 0) return false;
        const rhs = rest[eq + 3 ..];
        if (std.mem.startsWith(u8, rhs, "(") or
            std.mem.startsWith(u8, rhs, "async (") or
            std.mem.indexOf(u8, rhs, "=>") != null)
        {
            return true;
        }
    }
    return false;
}

fn matchCCpp(raw_line: []const u8, indent_end: usize, t: []const u8) bool {
    if (std.mem.startsWith(u8, t, "struct ") or
        std.mem.startsWith(u8, t, "enum ") or
        std.mem.startsWith(u8, t, "class ") or
        std.mem.startsWith(u8, t, "typedef ") or
        std.mem.startsWith(u8, t, "#define "))
    {
        return true;
    }

    if (indent_end != 0 or raw_line.len == 0) return false;
    if (t[0] == '/' or t[0] == '*' or t[0] == '#' or t[0] == '{' or t[0] == '}') return false;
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

fn matchShell(t: []const u8) bool {
    if (std.mem.startsWith(u8, t, "function ")) return true;
    if (t.len < 3 or !isShellIdentStart(t[0])) return false;

    var i: usize = 1;
    while (i < t.len and isShellIdentCont(t[i])) : (i += 1) {}
    while (i < t.len and (t[i] == ' ' or t[i] == '\t')) : (i += 1) {}
    if (i + 1 >= t.len or t[i] != '(' or t[i + 1] != ')') return false;
    const after = t[i + 2 ..];
    return after.len == 0 or after[0] == ' ' or after[0] == '\t' or after[0] == '{';
}

fn matchMarkdown(t: []const u8) bool {
    return std.mem.startsWith(u8, t, "# ") or
        std.mem.startsWith(u8, t, "## ") or
        std.mem.startsWith(u8, t, "### ");
}

fn matchUnknown(t: []const u8) bool {
    return std.mem.startsWith(u8, t, "fn ") or
        std.mem.startsWith(u8, t, "func ") or
        std.mem.startsWith(u8, t, "def ") or
        std.mem.startsWith(u8, t, "class ") or
        std.mem.startsWith(u8, t, "struct ") or
        std.mem.startsWith(u8, t, "interface ");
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

fn refFindInContent(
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
        const sig = std.mem.trimStart(u8, entry[sep + 2 ..], " \t");
        if (sig.len == 0) continue;

        const matched = if (exact) containsExactIdent(sig, query) else blk: {
            if (query.len > sig.len) break :blk false;
            var i: usize = 0;
            while (i + query.len <= sig.len) : (i += 1) {
                if (std.ascii.eqlIgnoreCase(sig[i .. i + query.len], query)) break :blk true;
            }
            break :blk false;
        };
        if (!matched) continue;

        try out.appendSlice(allocator, path);
        try out.append(allocator, ':');
        try out.appendSlice(allocator, line_str);
        try out.appendSlice(allocator, ": ");
        try out.appendSlice(allocator, sig);
        try out.append(allocator, '\n');
        hits += 1;
        if (max_hits != 0 and hits >= max_hits) break;
    }
    return hits;
}

test "findInContent matches outline.extractOutline across languages and SIMD boundaries" {
    const Case = struct {
        lang: outline.Lang,
        path: []const u8,
        src: []const u8,
        query: []const u8,
    };
    const cases = [_]Case{
        .{
            .lang = .zig,
            .path = "a.zig",
            .src = "// computeBlock in comment\r\npub fn computeBlock(x: usize) usize {\r\n    return computeBlock(x);\r\n}\r\npub const VeryLongSymbolNameStruct = struct { a: usize, b: usize, c: usize, d: usize, e: usize, f: usize, g: usize, h: usize, tailOnlyToken: usize };\r\n",
            .query = "computeBlock",
        },
        .{
            .lang = .zig,
            .path = "a.zig",
            .src = "pub const VeryLongSymbolNameStruct = struct { a: usize, b: usize, c: usize, d: usize, e: usize, f: usize, g: usize, h: usize, tailOnlyToken: usize };\n",
            .query = "tailOnlyToken",
        },
        .{
            .lang = .python,
            .path = "w.py",
            .src = "class Worker:\n    def very_long_method_name_that_tests_python_indent_clamping_boundary_behavior(self, alpha, beta, gamma, delta, epsilon, zeta):\n        pass\n",
            .query = "zeta",
        },
        .{
            .lang = .go,
            .path = "s.go",
            .src = "package p\ntype Server struct {}\nfunc (s *Server) Handle(x int) int {\n    return x\n}\n",
            .query = "Handle",
        },
        .{
            .lang = .c_cpp,
            .path = "m.c",
            .src = "struct Node {\n    int v;\n};\nint process_node(struct Node *n) {\n    return n->v;\n}\n",
            .query = "n",
        },
        .{
            .lang = .shell,
            .path = "run.sh",
            .src = "function deploy_all() {\n    echo ok\n}\nbuild_pkg() {\n    echo build\n}\n",
            .query = "pkg",
        },
        .{
            .lang = .markdown,
            .path = "README.md",
            .src = "# Intro\ntext\n## Architecture Overview With A Very Long Heading Name\n### Details\n",
            .query = "architecture overview",
        },
    };

    for (cases) |tc| {
        for ([_]bool{ false, true }) |exact| {
            for ([_]usize{ 0, 1 }) |cap| {
                var got: std.ArrayList(u8) = .empty;
                defer got.deinit(std.testing.allocator);
                var expected: std.ArrayList(u8) = .empty;
                defer expected.deinit(std.testing.allocator);

                const got_hits = try findInContent(std.testing.allocator, tc.lang, tc.path, tc.src, tc.query, exact, cap, &got);
                const exp_hits = try refFindInContent(std.testing.allocator, tc.lang, tc.path, tc.src, tc.query, exact, cap, &expected);

                try std.testing.expectEqual(exp_hits, got_hits);
                try std.testing.expectEqualStrings(expected.items, got.items);
            }
        }
    }
}
