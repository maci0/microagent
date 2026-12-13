//! Per-tool microbenchmark suite covering all 28 built-in tools:
//! `todo`, `read`, `write`, `edit`, `multi_edit`, `search`, `ast`, `git`, `bash`,
//! `outline`, `fetch`, `image`, `subagent`, `lsp`, `glob`, `tree`, `read_many`,
//! `diff`, `apply_patch`, `json_edit`, `memory`, `bg_process`, `file_ops`, `stat`,
//! `find_symbol`, `think`, `http`, `ask_user`.
//!
//! Usage:
//!   zig build bench-tools -Doptimize=ReleaseFast              # per-tool latency table
//!   zig build bench-tools -Doptimize=ReleaseFast -- --sweep   # 1 -> 100B (10x) sweep of every tool
//!   zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool lsp --max 100000000

const std = @import("std");
const tool = @import("tool");
const outline = tool.outline;
const fetch = tool.fetch;
const image = tool.image;
const subagent = tool.subagent;
const lsp = tool.lsp;
const glob_mod = tool.glob_mod;
const tree_mod = tool.tree_mod;
const read_many = tool.read_many;
const diff_mod = tool.diff_mod;
const patch_mod = tool.patch_mod;
const json_edit = tool.json_edit;
const memory_mod = tool.memory_mod;
const bg_process = tool.bg_process;
const file_ops = tool.file_ops;
const stat_mod = tool.stat_mod;
const find_symbol = tool.find_symbol;
const think_mod = tool.think_mod;
const http_tool = tool.http_tool;
const ask_user = tool.ask_user;

fn nowNs() i128 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
}

fn peakRssKb(io: std.Io) u64 {
    var buf: [4096]u8 = undefined;
    const f = std.Io.Dir.openFileAbsolute(io, "/proc/self/status", .{}) catch return 0;
    defer f.close(io);
    const n = f.readPositionalAll(io, &buf, 0) catch return 0;
    const text = buf[0..n];
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "VmHWM:")) {
            const rest = std.mem.trim(u8, line["VmHWM:".len..], " \t");
            const end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
            return std.fmt.parseInt(u64, rest[0..end], 10) catch 0;
        }
    }
    return 0;
}

const BenchRow = struct {
    name: []const u8,
    iters: usize,
    median_us: f64,
    mean_us: f64,
    ops_per_sec: f64,
    note: []const u8 = "",
};

fn runBench(
    io: std.Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    name: []const u8,
    tool_name: []const u8,
    args_a: []const u8,
    args_b: ?[]const u8,
    warmup: usize,
    iters: usize,
) !BenchRow {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    var note: []const u8 = "";
    for (0..warmup) |i| {
        const a = if (args_b != null and (i & 1) == 1) args_b.? else args_a;
        const out = try tool.benchDispatch(io, arena_state.allocator(), tool_name, a, env);
        if (i == 0 and std.mem.indexOf(u8, out, "is not on PATH") != null) {
            note = "binary not on PATH (dispatch only)";
        } else if (i == 0 and std.mem.startsWith(u8, out, "error:")) {
            note = "ERROR (check args)";
        }
        _ = arena_state.reset(.retain_capacity);
    }

    const samples = try gpa.alloc(u64, iters);
    defer gpa.free(samples);
    var total_ns: u128 = 0;

    for (0..iters) |i| {
        const a = if (args_b != null and (i & 1) == 1) args_b.? else args_a;
        const t0 = nowNs();
        const out = try tool.benchDispatch(io, arena_state.allocator(), tool_name, a, env);
        std.mem.doNotOptimizeAway(out.ptr);
        const dt: u64 = @intCast(@max(0, nowNs() - t0));
        samples[i] = dt;
        total_ns += dt;
        _ = arena_state.reset(.retain_capacity);
    }

    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const median_ns = samples[iters / 2];
    const median_us = @as(f64, @floatFromInt(median_ns)) / 1000.0;
    const mean_us = (@as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(iters))) / 1000.0;
    const ops = if (mean_us > 0) 1_000_000.0 / mean_us else 0;
    return .{
        .name = name,
        .iters = iters,
        .median_us = median_us,
        .mean_us = mean_us,
        .ops_per_sec = ops,
        .note = note,
    };
}

const KernelKind = enum {
    outline,
    fetch,
    image,
    subagent,
    lsp,
    glob,
    tree,
    read_many,
    diff,
    apply_patch,
    json_edit,
    memory,
    bg_process,
    file_ops,
    stat,
    find_symbol,
    think,
    http,
    ask_user,
};

const KernelInputs = struct {
    outline_sample: []const u8,
    html_sample: []const u8,
    png_sample: []const u8,
    subagent_sample: []const u8,
    lsp_frame: []const u8,
    glob_sample: []const u8,
    read_many_sample: []const u8,
    diff_a: []const u8,
    diff_b: []const u8,
    patch_diff: []const u8,
    json_sample: []const u8,
    memory_sample: []const u8,
    bg_sample: []const u8,
};

fn execKernel(kind: KernelKind, arena: std.mem.Allocator, in: KernelInputs) !usize {
    return switch (kind) {
        .outline => (try outline.extractOutline(arena, .zig, in.outline_sample, 60)).len,
        .fetch => blk: {
            const blocked: usize = @intFromBool(fetch.isBlockedHost("docs.example.com"));
            const text = try fetch.stripHtmlToText(arena, in.html_sample);
            break :blk text.len +% blocked;
        },
        .image => blk: {
            const mime = image.sniffMime(in.png_sample) orelse "image/png";
            const uri = try image.encodeDataUri(arena, mime, in.png_sample);
            break :blk uri.len;
        },
        .subagent => blk: {
            const depth = subagent.parseDepth("1") catch 0;
            const formatted = try subagent.formatSubagentResult(arena, 0, in.subagent_sample, "", 32768);
            break :blk formatted.len +% depth;
        },
        .lsp => blk: {
            const hdr = lsp.parseFrameHeader(in.lsp_frame) orelse break :blk 0;
            const body = in.lsp_frame[hdr.body_start..@min(in.lsp_frame.len, hdr.body_start + hdr.content_length)];
            const diag = try lsp.formatPublishDiagnostics(arena, body, 64);
            break :blk diag.len;
        },
        .glob => blk: {
            var matched: usize = 0;
            var it = std.mem.splitScalar(u8, in.glob_sample, '\n');
            while (it.next()) |path| {
                if (path.len == 0) continue;
                if (glob_mod.matchGlob("src/**/*.zig", path)) matched += 1;
            }
            break :blk matched;
        },
        .tree => blk: {
            var out: std.ArrayList(u8) = .empty;
            try out.ensureTotalCapacity(arena, 8192);
            for (0..200) |k| {
                const is_dir = (k & 7) == 0;
                try tree_mod.formatTreeEntry(
                    arena,
                    &out,
                    "|   |-- ",
                    (k & 3) == 3,
                    "line_buffer.zig",
                    is_dir,
                    if (is_dir) null else 4096,
                );
            }
            break :blk out.items.len;
        },
        .read_many => read_many.sliceLines(in.read_many_sample, 500, 200).len,
        .diff => (try diff_mod.unifiedDiff(arena, "a/sample.zig", "b/sample.zig", in.diff_a, in.diff_b, 3)).len,
        .apply_patch => blk: {
            const fps = try patch_mod.parseUnifiedDiff(arena, in.patch_diff);
            if (fps.len == 0) break :blk 0;
            const patched = try patch_mod.applyFilePatch(arena, in.diff_a, fps[0]);
            break :blk patched.len;
        },
        .json_edit => (try json_edit.editJson(arena, in.json_sample, .set, "/cells/0/source/0", "\"updated\"")).len,
        .memory => blk: {
            const ok: usize = @intFromBool(memory_mod.isValidKey("project_build_flags"));
            const sec: usize = @intFromBool(memory_mod.looksLikeSecret(in.memory_sample));
            break :blk ok +% sec;
        },
        .bg_process => blk: {
            var rb = bg_process.RingBuf.init();
            var pos: usize = 0;
            while (pos < in.bg_sample.len) : (pos += 4096) {
                const end = @min(pos + 4096, in.bg_sample.len);
                rb.append(in.bg_sample[pos..end]);
            }
            const tail = try rb.readTail(arena, 4096);
            break :blk tail.len;
        },
        .file_ops => blk: {
            var valid: usize = 0;
            var it = std.mem.splitScalar(u8, in.glob_sample, '\n');
            while (it.next()) |path| {
                if (path.len == 0) continue;
                if (file_ops.validatePath(path)) valid += 1;
            }
            break :blk valid;
        },
        .stat => blk: {
            const lines = stat_mod.countLines(in.read_many_sample);
            const formatted = try stat_mod.formatStat(
                arena,
                "src/components/editor/viewport/rendering/line_buffer.zig",
                "file",
                in.read_many_sample.len,
                1700000000,
                0o644,
                lines,
                null,
            );
            break :blk formatted.len +% lines;
        },
        .find_symbol => blk: {
            var out: std.ArrayList(u8) = .empty;
            const hits = try find_symbol.findInContent(arena, .zig, "src/compute.zig", in.outline_sample, "computeBlock", false, 60, &out);
            break :blk out.items.len +% hits;
        },
        .think => (try think_mod.validateThought(in.memory_sample)).len,
        .http => blk: {
            const allowed: usize = @intFromBool(http_tool.isAllowedUrl("https://api.example.com/v1/items", false));
            const hdr_ok: usize = @intFromBool(http_tool.validateHeader("Authorization", "Bearer tok_12345"));
            const resp = try http_tool.formatResponse(arena, 200, "application/json", in.subagent_sample, false);
            break :blk resp.len +% allowed +% hdr_ok;
        },
        .ask_user => blk: {
            const choices = [_][]const u8{ "ReleaseFast", "ReleaseSmall", "ReleaseSafe", "Debug" };
            const q = in.memory_sample[0..@min(in.memory_sample.len, ask_user.max_question_bytes)];
            const prompt = try ask_user.formatPrompt(arena, q, &choices);
            const ans = ask_user.resolveAnswer("  2\r\n", &choices);
            break :blk prompt.len +% ans.len;
        },
    };
}

fn runKernelBench(
    gpa: std.mem.Allocator,
    name: []const u8,
    kind: KernelKind,
    in: KernelInputs,
    warmup: usize,
    iters: usize,
) !BenchRow {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    for (0..warmup) |_| {
        const res = try execKernel(kind, arena_state.allocator(), in);
        std.mem.doNotOptimizeAway(res);
        _ = arena_state.reset(.retain_capacity);
    }

    const samples = try gpa.alloc(u64, iters);
    defer gpa.free(samples);
    var total_ns: u128 = 0;

    for (0..iters) |i| {
        const t0 = nowNs();
        const res = try execKernel(kind, arena_state.allocator(), in);
        std.mem.doNotOptimizeAway(res);
        const dt: u64 = @intCast(@max(0, nowNs() - t0));
        samples[i] = dt;
        total_ns += dt;
        _ = arena_state.reset(.retain_capacity);
    }

    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const median_ns = samples[iters / 2];
    const median_us = @as(f64, @floatFromInt(median_ns)) / 1000.0;
    const mean_us = (@as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(iters))) / 1000.0;
    const ops = if (mean_us > 0) 1_000_000.0 / mean_us else 0;
    return .{
        .name = name,
        .iters = iters,
        .median_us = median_us,
        .mean_us = mean_us,
        .ops_per_sec = ops,
    };
}

fn fillOutlineBuf(buf: []u8) void {
    const block =
        \\/// Computes a rolling checksum for the current block.
        \\pub fn computeBlock(data: []const u8, seed: u64) u64 {
        \\    var acc: u64 = seed;
        \\    for (data, 0..) |b, i| {
        \\        acc = (acc *% 31) +% b +% i;
        \\    }
        \\    return acc;
        \\}
        \\
        \\
    ;
    var pos: usize = 0;
    while (pos + block.len <= buf.len) : (pos += block.len) {
        @memcpy(buf[pos .. pos + block.len], block);
    }
    @memset(buf[pos..], ' ');
}

fn fillHtmlBuf(buf: []u8) void {
    const block = "<article><h2>Section</h2><p>Hello &amp; welcome to <b>microagent</b> &mdash; zero-libc tool.</p><script>var x=1;</script><style>.a{color:red}</style></article>\n";
    var pos: usize = 0;
    while (pos + block.len <= buf.len) : (pos += block.len) {
        @memcpy(buf[pos .. pos + block.len], block);
    }
    @memset(buf[pos..], ' ');
}

fn fillPngBuf(buf: []u8) void {
    const sig = "\x89PNG\r\n\x1a\n";
    if (buf.len >= sig.len) {
        @memcpy(buf[0..sig.len], sig);
        for (buf[sig.len..], 0..) |*b, i| {
            b.* = @truncate((i *% 131) +% 17);
        }
    } else {
        @memset(buf, 0x89);
    }
}

fn fillGlobBuf(buf: []u8) void {
    const line = "src/components/editor/viewport/rendering/line_buffer.zig\n";
    var pos: usize = 0;
    while (pos + line.len <= buf.len) : (pos += line.len) {
        @memcpy(buf[pos .. pos + line.len], line);
    }
    @memset(buf[pos..], ' ');
}

fn fillMemoryBuf(buf: []u8) void {
    const line = "Architecture note: microagent uses zero-libc Zig 0.17.1 with bounded arenas and SIMD hotpaths.\n";
    var pos: usize = 0;
    while (pos + line.len <= buf.len) : (pos += line.len) {
        @memcpy(buf[pos .. pos + line.len], line);
    }
    @memset(buf[pos..], ' ');
}

const DiffPair = struct {
    a: []u8,
    b: []u8,
    diff: []u8,
};

fn buildDiffPair(gpa: std.mem.Allocator, num_lines: usize) !DiffPair {
    var a_list: std.ArrayList(u8) = .empty;
    errdefer a_list.deinit(gpa);
    var b_list: std.ArrayList(u8) = .empty;
    errdefer b_list.deinit(gpa);

    const mid = num_lines / 2;
    for (0..num_lines) |k| {
        var line_buf: [96]u8 = undefined;
        const line_a = try std.fmt.bufPrint(&line_buf, "pub fn benchFunc_{d:0>4}(x: u64) u64 {{ return x +% {d:0>4}; }}\n", .{ k, k });
        try a_list.appendSlice(gpa, line_a);
        if (k == mid or k == mid + 1) {
            const line_b = try std.fmt.bufPrint(&line_buf, "pub fn benchFunc_{d:0>4}(y: u64) u64 {{ return y +% {d:0>4}; }}\n", .{ k, k + 1 });
            try b_list.appendSlice(gpa, line_b);
        } else {
            try b_list.appendSlice(gpa, line_a);
        }
    }
    const a_slice = try a_list.toOwnedSlice(gpa);
    errdefer gpa.free(a_slice);
    const b_slice = try b_list.toOwnedSlice(gpa);
    errdefer gpa.free(b_slice);
    const diff_slice = try diff_mod.unifiedDiff(gpa, "a/sample.zig", "b/sample.zig", a_slice, b_slice, 3);
    return .{ .a = a_slice, .b = b_slice, .diff = diff_slice };
}

fn buildNotebookJson(gpa: std.mem.Allocator, num_cells: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"nbformat\":4,\"nbformat_minor\":5,\"metadata\":{\"kernelspec\":{\"name\":\"python3\"}},\"cells\":[");
    for (0..num_cells) |k| {
        if (k != 0) try out.append(gpa, ',');
        var item_buf: [256]u8 = undefined;
        const item = try std.fmt.bufPrint(
            &item_buf,
            "{{\"cell_type\":\"code\",\"execution_count\":{d},\"metadata\":{{}},\"outputs\":[],\"source\":[\"x_{d} = {d} * 2\\n\",\"print(x_{d})\\n\"]}}",
            .{ k + 1, k, k, k },
        );
        try out.appendSlice(gpa, item);
    }
    try out.appendSlice(gpa, "]}");
    return out.toOwnedSlice(gpa);
}

fn buildLspFrame(gpa: std.mem.Allocator, num_diags: usize) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///workspace/src/main.zig\",\"diagnostics\":[");
    for (0..num_diags) |k| {
        if (k != 0) try body.append(gpa, ',');
        var item_buf: [256]u8 = undefined;
        const sev: usize = (k % 4) + 1;
        const item = try std.fmt.bufPrint(
            &item_buf,
            "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"severity\":{d},\"message\":\"unused local constant value_{d}\"}}",
            .{ k * 3 + 10, 4, k * 3 + 10, 12, sev, k },
        );
        try body.appendSlice(gpa, item);
    }
    try body.appendSlice(gpa, "]}}");

    var frame: std.ArrayList(u8) = .empty;
    errdefer frame.deinit(gpa);
    try lsp.writeFrame(gpa, &frame, body.items);
    return frame.toOwnedSlice(gpa);
}

fn formatScale(buf: []u8, scale: u64) []const u8 {
    return switch (scale) {
        1 => "1",
        10 => "10",
        100 => "100",
        1_000 => "1K",
        10_000 => "10K",
        100_000 => "100K",
        1_000_000 => "1M",
        10_000_000 => "10M",
        100_000_000 => "100M",
        1_000_000_000 => "1B",
        10_000_000_000 => "10B",
        100_000_000_000 => "100B",
        else => std.fmt.bufPrint(buf, "{d}", .{scale}) catch "?",
    };
}

fn runSweep(io: std.Io, gpa: std.mem.Allocator, env: *const std.process.Environ.Map, w: *std.Io.Writer, filter_tool: ?[]const u8, max_scale: u64) !void {
    _ = env;
    const scales = [_]u64{
        1,
        10,
        100,
        1_000,
        10_000,
        100_000,
        1_000_000,
        10_000_000,
        100_000_000,
        1_000_000_000,
        10_000_000_000,
        100_000_000_000,
    };

    // Reusable 1 MiB buffers for chunked streaming up to 100,000,000,000 bytes (100 GB)
    const chunk_cap: usize = 1024 * 1024;
    const line_buf = try gpa.alloc(u8, chunk_cap);
    defer gpa.free(line_buf);
    {
        const line = "pub fn benchFunc_1024(x: u64) u64 { return x +% 1024; }\n";
        var pos: usize = 0;
        while (pos + line.len <= line_buf.len) : (pos += line.len) {
            @memcpy(line_buf[pos .. pos + line.len], line);
        }
        @memset(line_buf[pos..], ' ');
    }

    const edit_buf = try gpa.alloc(u8, chunk_cap);
    defer gpa.free(edit_buf);

    const blame_buf = try gpa.alloc(u8, chunk_cap);
    defer gpa.free(blame_buf);
    {
        const line = "a1b2c3d4 (Alice Example 2026-12-12 01:02:03 +0000 1024) const x = y + 1;\n";
        var pos: usize = 0;
        while (pos + line.len <= blame_buf.len) : (pos += line.len) {
            @memcpy(blame_buf[pos .. pos + line.len], line);
        }
        @memset(blame_buf[pos..], ' ');
    }

    const cmd_buf = try gpa.alloc(u8, 4096);
    defer gpa.free(cmd_buf);
    {
        const seg = "echo hello_world && zig build test --summary all && git status; ";
        var pos: usize = 0;
        while (pos + seg.len <= cmd_buf.len) : (pos += seg.len) {
            @memcpy(cmd_buf[pos .. pos + seg.len], seg);
        }
        @memset(cmd_buf[pos..], ' ');
    }
    const deny_cmds = [_][]const u8{ "sudo", "rm -rf /", "reboot", "shutdown", "mkfs" };

    // Build a ~4 KiB todo JSON payload (40 items) for scaling todo throughput cleanly to 100B bytes
    var todo_json_list: std.ArrayList(u8) = .empty;
    defer todo_json_list.deinit(gpa);
    try todo_json_list.appendSlice(gpa, "{\"items\":[");
    for (0..40) |k| {
        if (k != 0) try todo_json_list.append(gpa, ',');
        var item_buf: [128]u8 = undefined;
        const status = if (k == 0) "doing" else if (k < 20) "done" else "pending";
        const item = try std.fmt.bufPrint(&item_buf, "{{\"text\":\"profile hotpath step {d:0>3} and check rss\",\"status\":\"{s}\"}}", .{ k, status });
        try todo_json_list.appendSlice(gpa, item);
    }
    try todo_json_list.appendSlice(gpa, "]}");
    const todo_big = todo_json_list.items;
    const todo_small = "{\"items\":[{\"text\":\"a\",\"status\":\"doing\"}]}";

    const path_sample = "src/components/editor/viewport/rendering/line_buffer.zig";

    const outline_chunk_cap: usize = 16 * 1024;
    const outline_buf = try gpa.alloc(u8, outline_chunk_cap);
    defer gpa.free(outline_buf);
    fillOutlineBuf(outline_buf);

    const html_chunk_cap: usize = 64 * 1024;
    const html_buf = try gpa.alloc(u8, html_chunk_cap);
    defer gpa.free(html_buf);
    fillHtmlBuf(html_buf);

    const png_chunk_cap: usize = 64 * 1024;
    const png_buf = try gpa.alloc(u8, png_chunk_cap);
    defer gpa.free(png_buf);
    fillPngBuf(png_buf);

    const subagent_chunk_cap: usize = 32 * 1024;

    const lsp_big = try buildLspFrame(gpa, 25);
    defer gpa.free(lsp_big);
    const lsp_small = try buildLspFrame(gpa, 1);
    defer gpa.free(lsp_small);

    const glob_chunk_cap: usize = 64 * 1024;
    const glob_buf = try gpa.alloc(u8, glob_chunk_cap);
    defer gpa.free(glob_buf);
    fillGlobBuf(glob_buf);

    const tree_chunk_cap: usize = 64 * 1024;

    const diff_big = try buildDiffPair(gpa, 256);
    defer gpa.free(diff_big.a);
    defer gpa.free(diff_big.b);
    defer gpa.free(diff_big.diff);
    const diff_small = try buildDiffPair(gpa, 4);
    defer gpa.free(diff_small.a);
    defer gpa.free(diff_small.b);
    defer gpa.free(diff_small.diff);

    const json_big = try buildNotebookJson(gpa, 16);
    defer gpa.free(json_big);
    const json_small = try buildNotebookJson(gpa, 1);
    defer gpa.free(json_small);

    const mem_chunk_cap: usize = 16 * 1024;
    const mem_buf = try gpa.alloc(u8, mem_chunk_cap);
    defer gpa.free(mem_buf);
    fillMemoryBuf(mem_buf);

    const bg_chunk_cap: usize = 4096;
    var bg_ring = bg_process.RingBuf.init();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const ToolKind = enum {
        read,
        edit,
        multi_edit,
        write,
        todo,
        search,
        ast,
        git,
        bash,
        outline,
        fetch,
        image,
        subagent,
        lsp,
        glob,
        tree,
        read_many,
        diff,
        apply_patch,
        json_edit,
        memory,
        bg_process,
        file_ops,
        stat,
        find_symbol,
        think,
        http,
        ask_user,
    };
    const all_tools = [_]ToolKind{
        .read,
        .edit,
        .multi_edit,
        .write,
        .todo,
        .search,
        .ast,
        .git,
        .bash,
        .outline,
        .fetch,
        .image,
        .subagent,
        .lsp,
        .glob,
        .tree,
        .read_many,
        .diff,
        .apply_patch,
        .json_edit,
        .memory,
        .bg_process,
        .file_ops,
        .stat,
        .find_symbol,
        .think,
        .http,
        .ask_user,
    };

    try w.print("\n1 -> 100B (10x sweep) across all 28 tools (Zig 0.17.1, ReleaseFast, x86_64 Linux)\n", .{});
    try w.print("{s:<12} | {s:>6} | {s:>12} | {s:>11} | {s:>9}\n", .{ "tool", "scale", "elapsed ms", "GB/s", "VmHWM kB" });
    try w.print("{s:-<12}-+-{s:-<6}-+-{s:-<12}-+-{s:-<11}-+-{s:-<9}\n", .{ "", "", "", "", "" });
    try w.flush();

    for (all_tools) |tk| {
        const tname = @tagName(tk);
        if (filter_tool) |flt| {
            var matched = false;
            var it = std.mem.splitScalar(u8, flt, ',');
            while (it.next()) |part| {
                if (std.mem.eql(u8, part, tname)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) continue;
        }
        for (scales) |scale| {
            if (scale > max_scale) break;
            var sink: usize = 0;
            const t0 = nowNs();

            switch (tk) {
                .read => {
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, chunk_cap));
                        sink +%= tool.benchReadScan(line_buf[0..n]);
                        rem -= n;
                    }
                },
                .edit => {
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, chunk_cap));
                        const slice = edit_buf[0..n];
                        @memset(slice, 'a');
                        const needle = "NEEDLE";
                        if (n >= needle.len) {
                            const mid = (n - needle.len) / 2;
                            @memcpy(slice[mid .. mid + needle.len], needle);
                            sink +%= try tool.benchEdit(arena_state.allocator(), slice, needle, "REPLCD");
                        } else {
                            sink +%= try tool.benchEdit(arena_state.allocator(), slice, "a", "b");
                        }
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .multi_edit => {
                    // 4 sequential edits across each chunk (matching multi_edit's 4-hunk batch)
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, chunk_cap));
                        const slice = edit_buf[0..n];
                        @memset(slice, 'x');
                        if (n >= 64) {
                            const tags = [_][]const u8{ "HUNK_0", "HUNK_1", "HUNK_2", "HUNK_3" };
                            const repls = [_][]const u8{ "DONE_0", "DONE_1", "DONE_2", "DONE_3" };
                            for (tags, 0..) |tg, idx| {
                                const off = (n / 5) * (idx + 1);
                                @memcpy(slice[off .. off + tg.len], tg);
                            }
                            for (tags, repls) |tg, rp| {
                                sink +%= try tool.benchEdit(arena_state.allocator(), slice, tg, rp);
                            }
                        } else {
                            sink +%= try tool.benchEdit(arena_state.allocator(), slice, "x", "y");
                        }
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .write => {
                    // Validate path safety + stream bytes to /dev/null
                    var devnull = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .write_only });
                    defer devnull.close(io);
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, chunk_cap));
                        if (tool.benchWriteCheck(path_sample)) sink +%= 1;
                        try devnull.writeStreamingAll(io, line_buf[0..n]);
                        sink +%= n;
                        rem -= n;
                    }
                },
                .todo => {
                    // Scale total JSON bytes through the todo parser + formatter up to 100B
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const payload = if (rem < todo_big.len) todo_small else todo_big;
                        sink +%= try tool.benchTodo(arena_state.allocator(), payload);
                        _ = arena_state.reset(.retain_capacity);
                        rem -|= payload.len;
                    }
                },
                .search => {
                    // Output line-capping + credential path guard across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, chunk_cap));
                        if (tool.benchWriteCheck(path_sample)) sink +%= 1;
                        sink +%= try tool.benchFirstLines(arena_state.allocator(), line_buf[0..n], 200);
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .ast => {
                    // Capture result capping + credential path guard across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, chunk_cap));
                        if (tool.benchWriteCheck(path_sample)) sink +%= 1;
                        sink +%= try tool.benchCaptureResult(arena_state.allocator(), line_buf[0..n]);
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .git => {
                    // Git blame redaction + line cap across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, chunk_cap));
                        sink +%= try tool.benchGitBlame(arena_state.allocator(), blame_buf[0..n], 200);
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .bash => {
                    // Bash command-safety scanner (credential + deny list) + output capture across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const cmd_n: usize = @intCast(@min(rem, cmd_buf.len));
                        if (tool.benchBashScan(arena_state.allocator(), cmd_buf[0..cmd_n], &deny_cmds)) sink +%= 1;
                        _ = arena_state.reset(.retain_capacity);
                        rem -= cmd_n;
                    }
                },
                .outline => {
                    // Single-pass Zig symbol outline extraction (cap 60 symbols/chunk) across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, outline_chunk_cap));
                        const out = try outline.extractOutline(arena_state.allocator(), .zig, outline_buf[0..n], 60);
                        sink +%= out.len;
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .fetch => {
                    // SSRF host check + single-pass HTML-to-text extraction across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, html_chunk_cap));
                        if (fetch.isBlockedHost("docs.example.com")) sink +%= 1;
                        const text = try fetch.stripHtmlToText(arena_state.allocator(), html_buf[0..n]);
                        sink +%= text.len;
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .image => {
                    // Magic-byte MIME sniffing + base64 data-URI encoding across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, png_chunk_cap));
                        const slice = png_buf[0..n];
                        const mime = image.sniffMime(slice) orelse "image/png";
                        const uri = try image.encodeDataUri(arena_state.allocator(), mime, slice);
                        sink +%= uri.len;
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .subagent => {
                    // Depth guard + UTF-8-safe subagent result formatting across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, subagent_chunk_cap));
                        const depth = subagent.parseDepth("1") catch 0;
                        const formatted = try subagent.formatSubagentResult(arena_state.allocator(), 0, line_buf[0..n], "", 32768);
                        sink +%= formatted.len +% depth;
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .lsp => {
                    // Content-Length frame parsing + publishDiagnostics JSON formatting across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const frame = if (rem < lsp_big.len) lsp_small else lsp_big;
                        if (lsp.parseFrameHeader(frame)) |hdr| {
                            const body = frame[hdr.body_start..@min(frame.len, hdr.body_start + hdr.content_length)];
                            const diag = try lsp.formatPublishDiagnostics(arena_state.allocator(), body, 64);
                            sink +%= diag.len;
                        }
                        _ = arena_state.reset(.retain_capacity);
                        rem -|= frame.len;
                    }
                },
                .glob => {
                    // Recursive ** glob pattern matching across 1 -> 100B bytes of workspace paths
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, glob_chunk_cap));
                        var it = std.mem.splitScalar(u8, glob_buf[0..n], '\n');
                        while (it.next()) |path| {
                            if (path.len == 0) continue;
                            if (glob_mod.matchGlob("src/**/*.zig", path)) sink +%= 1;
                        }
                        rem -= n;
                    }
                },
                .tree => {
                    // Bounded ASCII tree entry formatting across 1 -> 100B output bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const target: usize = @intCast(@min(rem, tree_chunk_cap));
                        var out: std.ArrayList(u8) = .empty;
                        try out.ensureTotalCapacity(arena_state.allocator(), target + 64);
                        var k: usize = 0;
                        while (out.items.len < target) : (k += 1) {
                            const is_dir = (k & 7) == 0;
                            try tree_mod.formatTreeEntry(
                                arena_state.allocator(),
                                &out,
                                "|   |-- ",
                                (k & 3) == 3,
                                "line_buffer.zig",
                                is_dir,
                                if (is_dir) null else 4096,
                            );
                        }
                        sink +%= out.items.len;
                        _ = arena_state.reset(.retain_capacity);
                        rem -|= out.items.len;
                    }
                },
                .read_many => {
                    // Single-pass 1-based line-range slicing across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, chunk_cap));
                        sink +%= read_many.sliceLines(line_buf[0..n], 1, 20_000).len;
                        rem -= n;
                    }
                },
                .diff => {
                    // O(N) prefix/suffix trimming + Myers unified diff across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const pair = if (rem < diff_big.a.len) diff_small else diff_big;
                        const d = try diff_mod.unifiedDiff(arena_state.allocator(), "a/sample.zig", "b/sample.zig", pair.a, pair.b, 3);
                        sink +%= d.len;
                        _ = arena_state.reset(.retain_capacity);
                        rem -|= pair.a.len;
                    }
                },
                .apply_patch => {
                    // Unified diff parser + hunk patch application across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const pair = if (rem < diff_big.a.len) diff_small else diff_big;
                        const fps = try patch_mod.parseUnifiedDiff(arena_state.allocator(), pair.diff);
                        if (fps.len > 0) {
                            const patched = try patch_mod.applyFilePatch(arena_state.allocator(), pair.a, fps[0]);
                            sink +%= patched.len;
                        }
                        _ = arena_state.reset(.retain_capacity);
                        rem -|= pair.a.len;
                    }
                },
                .json_edit => {
                    // RFC 6901 JSON Pointer parse + mutate + serialize across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const payload = if (rem < json_big.len) json_small else json_big;
                        const edited = try json_edit.editJson(arena_state.allocator(), payload, .set, "/cells/0/source/0", "\"updated\"");
                        sink +%= edited.len;
                        _ = arena_state.reset(.retain_capacity);
                        rem -|= payload.len;
                    }
                },
                .memory => {
                    // Key validator + SIMD secret-pattern scanner across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, mem_chunk_cap));
                        if (memory_mod.isValidKey("project_build_flags")) sink +%= 1;
                        if (memory_mod.looksLikeSecret(mem_buf[0..n])) sink +%= 1;
                        rem -= n;
                    }
                },
                .bg_process => {
                    // Bounded 32 KiB circular RingBuf append + tail read across 1 -> 100B bytes
                    bg_ring.reset();
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, bg_chunk_cap));
                        bg_ring.append(line_buf[0..n]);
                        const tail = try bg_ring.readTail(arena_state.allocator(), 4096);
                        sink +%= tail.len;
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .file_ops => {
                    // Path safety validator across 1 -> 100B bytes of workspace paths
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, glob_chunk_cap));
                        var it = std.mem.splitScalar(u8, glob_buf[0..n], '\n');
                        while (it.next()) |path| {
                            if (path.len == 0) continue;
                            if (file_ops.validatePath(path)) sink +%= 1;
                        }
                        rem -= n;
                    }
                },
                .stat => {
                    // 16-byte SIMD line counter + stat formatter across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, chunk_cap));
                        const lines = stat_mod.countLines(line_buf[0..n]);
                        const formatted = try stat_mod.formatStat(
                            arena_state.allocator(),
                            path_sample,
                            "file",
                            n,
                            1700000000,
                            0o644,
                            lines,
                            null,
                        );
                        sink +%= formatted.len +% lines;
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .find_symbol => {
                    // Single-pass outline + symbol query matcher across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, outline_chunk_cap));
                        var out: std.ArrayList(u8) = .empty;
                        const hits = try find_symbol.findInContent(
                            arena_state.allocator(),
                            .zig,
                            "src/compute.zig",
                            outline_buf[0..n],
                            "computeBlock",
                            false,
                            60,
                            &out,
                        );
                        sink +%= out.items.len +% hits;
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .think => {
                    // Zero-alloc UTF-8 + length thought validator across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, mem_chunk_cap));
                        const ok = try think_mod.validateThought(mem_buf[0..n]);
                        sink +%= ok.len;
                        rem -= n;
                    }
                },
                .http => {
                    // URL SSRF check + header validator + HTTP response formatter across 1 -> 100B bytes
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, subagent_chunk_cap));
                        if (http_tool.isAllowedUrl("https://api.example.com/v1/items", false)) sink +%= 1;
                        if (http_tool.validateHeader("Authorization", "Bearer tok_12345")) sink +%= 1;
                        const resp = try http_tool.formatResponse(arena_state.allocator(), 200, "application/json", line_buf[0..n], false);
                        sink +%= resp.len;
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
                .ask_user => {
                    // Interactive prompt formatter + choice resolver across 1 -> 100B bytes
                    const choices = [_][]const u8{ "ReleaseFast", "ReleaseSmall", "ReleaseSafe", "Debug" };
                    var rem: u64 = scale;
                    while (rem > 0) {
                        const n: usize = @intCast(@min(rem, ask_user.max_question_bytes));
                        const prompt = try ask_user.formatPrompt(arena_state.allocator(), mem_buf[0..n], &choices);
                        const ans = ask_user.resolveAnswer("  2\r\n", &choices);
                        sink +%= prompt.len +% ans.len;
                        _ = arena_state.reset(.retain_capacity);
                        rem -= n;
                    }
                },
            }

            std.mem.doNotOptimizeAway(sink);
            const dt_ns: u64 = @intCast(@max(1, nowNs() - t0));
            const dt_ms = @as(f64, @floatFromInt(dt_ns)) / 1_000_000.0;
            const gbps = (@as(f64, @floatFromInt(scale)) / @as(f64, @floatFromInt(dt_ns))); // B/ns == GB/s
            var sbuf: [32]u8 = undefined;
            try w.print("{s:<12} | {s:>6} | {d:>12.3} | {d:>11.2} | {d:>9}\n", .{
                tname, formatScale(&sbuf, scale), dt_ms, gbps, peakRssKb(io),
            });
            try w.flush();
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const env = init.environ_map;

    var out_buf: [8192]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout_w.interface;

    // Parse optional CLI flags: --sweep, --tool <name>, --max <n>
    var do_sweep = false;
    var filter_tool: ?[]const u8 = null;
    var max_scale: u64 = 100_000_000_000;
    var arg_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer arg_it.deinit();
    _ = arg_it.next(); // argv[0]
    while (arg_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--sweep")) {
            do_sweep = true;
        } else if (std.mem.eql(u8, arg, "--tool")) {
            filter_tool = arg_it.next();
        } else if (std.mem.eql(u8, arg, "--max")) {
            if (arg_it.next()) |v| {
                max_scale = std.fmt.parseInt(u64, v, 10) catch max_scale;
            }
        }
    }

    if (do_sweep) {
        try runSweep(io, gpa, env, w, filter_tool, max_scale);
        return;
    }

    // Isolated temp workspace inside /tmp
    var path_buf: [128]u8 = undefined;
    const tmp_dir = try std.fmt.bufPrint(&path_buf, "/tmp/microagent-tool-bench-{d}", .{@as(u64, @intCast(nowNs() & 0xFFFF_FFFF))});
    try std.Io.Dir.cwd().createDirPath(io, tmp_dir);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sample_path = try std.fmt.allocPrint(arena, "{s}/sample.zig", .{tmp_dir});
    const py_path = try std.fmt.allocPrint(arena, "{s}/sample.py", .{tmp_dir});
    const write_path = try std.fmt.allocPrint(arena, "{s}/written.txt", .{tmp_dir});
    var sample_content_list: std.ArrayList(u8) = .empty;
    defer sample_content_list.deinit(gpa);
    {
        try sample_content_list.ensureTotalCapacity(gpa, 140 * 1024);
        for (0..2048) |line_no| {
            var line_buf: [96]u8 = undefined;
            const line = try std.fmt.bufPrint(&line_buf, "pub fn benchFunc_{d:0>4}(x: u64) u64 {{ return x +% {d:0>4}; }}\n", .{ line_no, line_no });
            try sample_content_list.appendSlice(gpa, line);
        }
        var f = try std.Io.Dir.cwd().createFile(io, sample_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, sample_content_list.items);
    }
    {
        var f = try std.Io.Dir.cwd().createFile(io, py_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "def f(x):\n    return x + 1\n");
    }

    const todo_args =
        \\{"items":[{"text":"profile hotpaths","status":"doing"},{"text":"run benchmarks","status":"pending"}]}
    ;
    const read_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"offset\":500,\"limit\":200}}", .{sample_path});
    const write_payload = try arena.alloc(u8, 16 * 1024);
    @memset(write_payload, 'a');
    const write_args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"content\":\"{s}\"}}", .{ write_path, write_payload });
    const edit_a = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"old_string\":\"benchFunc_1024(x: u64)\",\"new_string\":\"benchFunc_1024(y: u64)\"}}", .{sample_path});
    const edit_b = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"old_string\":\"benchFunc_1024(y: u64)\",\"new_string\":\"benchFunc_1024(x: u64)\"}}", .{sample_path});
    const multi_a = try std.fmt.allocPrint(arena, "{{\"edits\":[{{\"path\":\"{s}\",\"old_string\":\"benchFunc_0100(x: u64)\",\"new_string\":\"benchFunc_0100(y: u64)\"}},{{\"path\":\"{s}\",\"old_string\":\"benchFunc_0500(x: u64)\",\"new_string\":\"benchFunc_0500(y: u64)\"}},{{\"path\":\"{s}\",\"old_string\":\"benchFunc_1500(x: u64)\",\"new_string\":\"benchFunc_1500(y: u64)\"}},{{\"path\":\"{s}\",\"old_string\":\"benchFunc_2000(x: u64)\",\"new_string\":\"benchFunc_2000(y: u64)\"}}]}}", .{ sample_path, sample_path, sample_path, sample_path });
    const multi_b = try std.fmt.allocPrint(arena, "{{\"edits\":[{{\"path\":\"{s}\",\"old_string\":\"benchFunc_0100(y: u64)\",\"new_string\":\"benchFunc_0100(x: u64)\"}},{{\"path\":\"{s}\",\"old_string\":\"benchFunc_0500(y: u64)\",\"new_string\":\"benchFunc_0500(x: u64)\"}},{{\"path\":\"{s}\",\"old_string\":\"benchFunc_1500(y: u64)\",\"new_string\":\"benchFunc_1500(x: u64)\"}},{{\"path\":\"{s}\",\"old_string\":\"benchFunc_2000(y: u64)\",\"new_string\":\"benchFunc_2000(x: u64)\"}}]}}", .{ sample_path, sample_path, sample_path, sample_path });
    const search_args = try std.fmt.allocPrint(arena, "{{\"pattern\":\"benchFunc_1024\",\"path\":\"{s}\"}}", .{tmp_dir});
    const ast_args = try std.fmt.allocPrint(arena, "{{\"pattern\":\"return $X\",\"lang\":\"python\",\"path\":\"{s}\"}}", .{py_path});
    const git_args = "{\"cmd\":\"status\"}";
    const bash_args = "{\"command\":\"echo ok\"}";

    const outline_sample = try arena.alloc(u8, 16 * 1024);
    fillOutlineBuf(outline_sample);
    const html_sample = try arena.alloc(u8, 16 * 1024);
    fillHtmlBuf(html_sample);
    const png_sample = try arena.alloc(u8, 16 * 1024);
    fillPngBuf(png_sample);
    const subagent_sample = try arena.alloc(u8, 16 * 1024);
    fillOutlineBuf(subagent_sample);
    const lsp_sample = try buildLspFrame(gpa, 25);
    defer gpa.free(lsp_sample);
    const glob_sample = try arena.alloc(u8, 16 * 1024);
    fillGlobBuf(glob_sample);
    const diff_pair = try buildDiffPair(gpa, 256);
    defer gpa.free(diff_pair.a);
    defer gpa.free(diff_pair.b);
    defer gpa.free(diff_pair.diff);
    const json_sample = try buildNotebookJson(gpa, 16);
    defer gpa.free(json_sample);
    const memory_sample = try arena.alloc(u8, 16 * 1024);
    fillMemoryBuf(memory_sample);
    const bg_sample = try arena.alloc(u8, 16 * 1024);
    fillOutlineBuf(bg_sample);
    const kernel_inputs = KernelInputs{
        .outline_sample = outline_sample,
        .html_sample = html_sample,
        .png_sample = png_sample,
        .subagent_sample = subagent_sample,
        .lsp_frame = lsp_sample,
        .glob_sample = glob_sample,
        .read_many_sample = sample_content_list.items,
        .diff_a = diff_pair.a,
        .diff_b = diff_pair.b,
        .patch_diff = diff_pair.diff,
        .json_sample = json_sample,
        .memory_sample = memory_sample,
        .bg_sample = bg_sample,
    };

    try w.print("\nPer-tool microbenchmarks (28 tools, Zig 0.17.1, ReleaseFast, x86_64 Linux)\n", .{});
    try w.print("{s:<26} | {s:>6} | {s:>10} | {s:>10} | {s:>11} | {s}\n", .{ "tool", "iters", "median us", "mean us", "ops/s", "note" });
    try w.print("{s:-<26}-+-{s:-<6}-+-{s:-<10}-+-{s:-<10}-+-{s:-<11}-+-{s:-<24}\n", .{ "", "", "", "", "", "" });

    const rows = [_]BenchRow{
        try runBench(io, gpa, env, "todo (2 items)", "todo", todo_args, null, 20, 2000),
        try runBench(io, gpa, env, "read (128 KiB, 200 lines)", "read", read_args, null, 10, 500),
        try runBench(io, gpa, env, "write (16 KiB atomic)", "write", write_args, null, 5, 100),
        try runBench(io, gpa, env, "edit (128 KiB, 1 match)", "edit", edit_a, edit_b, 6, 100),
        try runBench(io, gpa, env, "multi_edit (128 KiB, 4x)", "multi_edit", multi_a, multi_b, 6, 100),
        try runBench(io, gpa, env, "search (rg literal)", "search", search_args, null, 3, 30),
        try runBench(io, gpa, env, "ast (ast-grep pattern)", "ast", ast_args, null, 2, 20),
        try runBench(io, gpa, env, "git (status)", "git", git_args, null, 3, 30),
        try runBench(io, gpa, env, "bash (echo ok)", "bash", bash_args, null, 3, 30),
        try runKernelBench(gpa, "outline (16 KiB .zig, 60)", .outline, kernel_inputs, 20, 1000),
        try runKernelBench(gpa, "fetch (16 KiB HTML+SSRF)", .fetch, kernel_inputs, 20, 1000),
        try runKernelBench(gpa, "image (16 KiB PNG b64)", .image, kernel_inputs, 20, 1000),
        try runKernelBench(gpa, "subagent (16 KiB fmt)", .subagent, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "lsp (4 KiB diag frame)", .lsp, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "glob (16 KiB path list)", .glob, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "tree (200 entries fmt)", .tree, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "read_many (128K, 200 ln)", .read_many, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "diff (16 KiB, 2-ln edit)", .diff, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "apply_patch (16 KiB)", .apply_patch, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "json_edit (2.5 KiB ipynb)", .json_edit, kernel_inputs, 20, 1000),
        try runKernelBench(gpa, "memory (16 KiB secret)", .memory, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "bg_process (16K ring+tl)", .bg_process, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "file_ops (16K path chk)", .file_ops, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "stat (128K SIMD lines)", .stat, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "find_symbol (16K .zig)", .find_symbol, kernel_inputs, 20, 1000),
        try runKernelBench(gpa, "think (16K UTF-8 check)", .think, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "http (16K SSRF+hdr+fmt)", .http, kernel_inputs, 20, 2000),
        try runKernelBench(gpa, "ask_user (4K prompt+ans)", .ask_user, kernel_inputs, 20, 2000),
    };

    for (rows) |r| {
        try w.print("{s:<26} | {d:>6} | {d:>10.2} | {d:>10.2} | {d:>11.0} | {s}\n", .{
            r.name, r.iters, r.median_us, r.mean_us, r.ops_per_sec, r.note,
        });
    }
    try w.flush();
}
