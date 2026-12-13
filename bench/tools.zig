//! Per-tool microbenchmark suite covering every built-in tool:
//! `todo`, `read`, `write`, `edit`, `multi_edit`, `search`, `ast`, `git`, `bash`.
//!
//! Usage:
//!   zig build bench-tools -Doptimize=ReleaseFast              # per-tool latency table
//!   zig build bench-tools -Doptimize=ReleaseFast -- --sweep   # 1 -> 100B (10x) sweep of every tool
//!   zig build bench-tools -Doptimize=ReleaseFast -- --sweep --tool bash --max 10000000

const std = @import("std");
const tool = @import("tool");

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

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    const ToolKind = enum { read, edit, multi_edit, write, todo, search, ast, git, bash };
    const all_tools = [_]ToolKind{ .read, .edit, .multi_edit, .write, .todo, .search, .ast, .git, .bash };

    try w.print("\n1 -> 100B (10x sweep) across all 9 tools (Zig 0.17.1, ReleaseFast, x86_64 Linux)\n", .{});
    try w.print("{s:<12} | {s:>6} | {s:>12} | {s:>11} | {s:>9}\n", .{ "tool", "scale", "elapsed ms", "GB/s", "VmHWM kB" });
    try w.print("{s:-<12}-+-{s:-<6}-+-{s:-<12}-+-{s:-<11}-+-{s:-<9}\n", .{ "", "", "", "", "" });
    try w.flush();

    for (all_tools) |tk| {
        const tname = @tagName(tk);
        if (filter_tool) |flt| {
            if (!std.mem.eql(u8, flt, tname)) continue;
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
    {
        var content: std.ArrayList(u8) = .empty;
        defer content.deinit(gpa);
        try content.ensureTotalCapacity(gpa, 140 * 1024);
        for (0..2048) |line_no| {
            var line_buf: [96]u8 = undefined;
            const line = try std.fmt.bufPrint(&line_buf, "pub fn benchFunc_{d:0>4}(x: u64) u64 {{ return x +% {d:0>4}; }}\n", .{ line_no, line_no });
            try content.appendSlice(gpa, line);
        }
        var f = try std.Io.Dir.cwd().createFile(io, sample_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, content.items);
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

    try w.print("\nPer-tool microbenchmarks (Zig 0.17.1, ReleaseFast, x86_64 Linux)\n", .{});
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
    };

    for (rows) |r| {
        try w.print("{s:<26} | {d:>6} | {d:>10.2} | {d:>10.2} | {d:>11.0} | {s}\n", .{
            r.name, r.iters, r.median_us, r.mean_us, r.ops_per_sec, r.note,
        });
    }
    try w.flush();
}
