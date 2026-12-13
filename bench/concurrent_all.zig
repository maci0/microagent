//! All-tools concurrent scaling benchmark (`1` -> `100B` bytes per tool, 12 x 10x steps).
//!
//! Spawns all 9 built-in tools simultaneously on 9 concurrent OS threads
//! (`read`, `write`, `edit`, `multi_edit`, `todo`, `search`, `ast`, `git`, `bash`),
//! synchronized at a per-scale start barrier so all 9 tools are active at once.
//! At the `100B` step, all 9 threads process `9 x 100B = 900,000,000,000` (900B)
//! aggregate bytes concurrently.
//!
//! Build & run:
//!   zig build-exe -OReleaseFast -target x86_64-native -mcpu baseline \
//!     --dep tool -Mroot=bench/concurrent_all.zig \
//!     -OReleaseFast -target x86_64-native -mcpu baseline -Mtool=src/tool.zig \
//!     -femit-bin=/tmp/bench-concurrent-all
//!   /tmp/bench-concurrent-all

const std = @import("std");
const tool = @import("tool");

const num_tools = 9;
const chunk_cap: usize = 1024 * 1024;

const ToolKind = enum(usize) {
    read = 0,
    write = 1,
    edit = 2,
    multi_edit = 3,
    todo = 4,
    search = 5,
    ast = 6,
    git = 7,
    bash = 8,
};

const all_tools = [num_tools]ToolKind{
    .read,
    .write,
    .edit,
    .multi_edit,
    .todo,
    .search,
    .ast,
    .git,
    .bash,
};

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

const deny_cmds = [_][]const u8{ "sudo", "rm -rf /", "reboot", "shutdown", "mkfs" };
const todo_small = "{\"items\":[{\"text\":\"a\",\"status\":\"doing\"}]}";
const path_sample = "src/components/editor/viewport/rendering/line_buffer.zig";

fn nowNs() i128 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
}

fn futexWait(addr: *const u32, expected: u32) void {
    _ = std.os.linux.futex_4arg(
        @ptrCast(addr),
        .{ .cmd = .WAIT, .private = true },
        expected,
        null,
    );
}

fn futexWake(addr: *const u32, count: u32) void {
    _ = std.os.linux.futex_4arg(
        @ptrCast(addr),
        .{ .cmd = .WAKE, .private = true },
        count,
        null,
    );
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

fn formatAggScale(buf: []u8, agg: u64) []const u8 {
    return switch (agg) {
        9 => "9",
        90 => "90",
        900 => "900",
        9_000 => "9K",
        90_000 => "90K",
        900_000 => "900K",
        9_000_000 => "9M",
        90_000_000 => "90M",
        900_000_000 => "900M",
        9_000_000_000 => "9B",
        90_000_000_000 => "90B",
        900_000_000_000 => "900B",
        else => std.fmt.bufPrint(buf, "{d}", .{agg}) catch "?",
    };
}

const SharedState = struct {
    io: std.Io,
    // Read-only shared input buffers
    line_buf: []const u8,
    blame_buf: []const u8,
    cmd_buf: []const u8,
    todo_big: []const u8,

    // Barrier & step coordination
    ready_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    go_phase: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    done_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    current_scale: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    stop: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    // Per-worker outputs for the active scale step
    worker_ns: [num_tools]u64 = @splat(0),
    worker_sink: [num_tools]usize = @splat(0),
};

const WorkerArgs = struct {
    shared: *SharedState,
    kind: ToolKind,
};

fn workerMain(args: WorkerArgs) void {
    const shared = args.shared;
    const kind = args.kind;
    const idx = @backingInt(kind);

    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();

    // Private mutable 1 MiB scratch buffer for edit / multi_edit so threads never contend
    var scratch_buf: ?[]u8 = null;
    if (kind == .edit or kind == .multi_edit) {
        scratch_buf = std.heap.page_allocator.alloc(u8, chunk_cap) catch @panic("oom scratch_buf");
    }
    defer if (scratch_buf) |b| std.heap.page_allocator.free(b);

    // Private /dev/null handle for write tool
    var devnull: ?std.Io.File = null;
    if (kind == .write) {
        devnull = std.Io.Dir.openFileAbsolute(shared.io, "/dev/null", .{ .mode = .write_only }) catch @panic("open /dev/null");
    }
    defer if (devnull) |*f| f.close(shared.io);

    var my_phase: u32 = 0;
    while (true) {
        // Signal ready at the start barrier
        const prev_ready = shared.ready_count.fetchAdd(1, .acq_rel);
        if (prev_ready + 1 == num_tools) {
            futexWake(&shared.ready_count.raw, 1);
        }

        // Wait for coordinator to release this phase
        while (true) {
            const p = shared.go_phase.load(.acquire);
            if (p != my_phase) {
                my_phase = p;
                break;
            }
            futexWait(&shared.go_phase.raw, my_phase);
        }

        if (shared.stop.load(.acquire) != 0) break;

        const scale = shared.current_scale.load(.acquire);
        const t0 = nowNs();
        var sink: usize = 0;

        switch (kind) {
            .read => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, chunk_cap));
                    sink +%= tool.benchReadScan(shared.line_buf[0..n]);
                    rem -= n;
                }
            },
            .write => {
                var f = devnull.?;
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, chunk_cap));
                    if (tool.benchWriteCheck(path_sample)) sink +%= 1;
                    f.writeStreamingAll(shared.io, shared.line_buf[0..n]) catch @panic("write /dev/null");
                    sink +%= n;
                    rem -= n;
                }
            },
            .edit => {
                const edit_buf = scratch_buf.?;
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, chunk_cap));
                    const slice = edit_buf[0..n];
                    @memset(slice, 'a');
                    const needle = "NEEDLE";
                    if (n >= needle.len) {
                        const mid = (n - needle.len) / 2;
                        @memcpy(slice[mid .. mid + needle.len], needle);
                        sink +%= tool.benchEdit(arena_state.allocator(), slice, needle, "REPLCD") catch 0;
                    } else {
                        sink +%= tool.benchEdit(arena_state.allocator(), slice, "a", "b") catch 0;
                    }
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .multi_edit => {
                const edit_buf = scratch_buf.?;
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, chunk_cap));
                    const slice = edit_buf[0..n];
                    @memset(slice, 'x');
                    if (n >= 64) {
                        const tags = [_][]const u8{ "HUNK_0", "HUNK_1", "HUNK_2", "HUNK_3" };
                        const repls = [_][]const u8{ "DONE_0", "DONE_1", "DONE_2", "DONE_3" };
                        for (tags, 0..) |tg, ti| {
                            const off = (n / 5) * (ti + 1);
                            @memcpy(slice[off .. off + tg.len], tg);
                        }
                        for (tags, repls) |tg, rp| {
                            sink +%= tool.benchEdit(arena_state.allocator(), slice, tg, rp) catch 0;
                        }
                    } else {
                        sink +%= tool.benchEdit(arena_state.allocator(), slice, "x", "y") catch 0;
                    }
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .todo => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const payload = if (rem < shared.todo_big.len) todo_small else shared.todo_big;
                    sink +%= tool.benchTodo(arena_state.allocator(), payload) catch 0;
                    _ = arena_state.reset(.retain_capacity);
                    rem -|= payload.len;
                }
            },
            .search => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, chunk_cap));
                    if (tool.benchWriteCheck(path_sample)) sink +%= 1;
                    sink +%= tool.benchFirstLines(arena_state.allocator(), shared.line_buf[0..n], 200) catch 0;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .ast => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, chunk_cap));
                    if (tool.benchWriteCheck(path_sample)) sink +%= 1;
                    sink +%= tool.benchCaptureResult(arena_state.allocator(), shared.line_buf[0..n]) catch 0;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .git => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, chunk_cap));
                    sink +%= tool.benchGitBlame(arena_state.allocator(), shared.blame_buf[0..n], 200) catch 0;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .bash => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const cmd_n: usize = @intCast(@min(rem, shared.cmd_buf.len));
                    if (tool.benchBashScan(arena_state.allocator(), shared.cmd_buf[0..cmd_n], &deny_cmds)) sink +%= 1;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= cmd_n;
                }
            },
        }

        std.mem.doNotOptimizeAway(sink);
        const dt_ns: u64 = @intCast(@max(1, nowNs() - t0));
        shared.worker_ns[idx] = dt_ns;
        shared.worker_sink[idx] = sink;

        const prev_done = shared.done_count.fetchAdd(1, .acq_rel);
        if (prev_done + 1 == num_tools) {
            futexWake(&shared.done_count.raw, 1);
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var out_buf: [8192]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout_w.interface;

    // Optional CLI flag: --max <n>
    var max_scale: u64 = 100_000_000_000;
    var arg_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer arg_it.deinit();
    _ = arg_it.next(); // argv[0]
    while (arg_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--max")) {
            if (arg_it.next()) |v| {
                max_scale = std.fmt.parseInt(u64, v, 10) catch max_scale;
            }
        }
    }

    // Build shared read-only input buffers once before spawning workers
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

    var shared = SharedState{
        .io = io,
        .line_buf = line_buf,
        .blame_buf = blame_buf,
        .cmd_buf = cmd_buf,
        .todo_big = todo_json_list.items,
    };

    var threads: [num_tools]std.Thread = undefined;
    for (all_tools, 0..) |tk, i| {
        threads[i] = try std.Thread.spawn(.{}, workerMain, .{WorkerArgs{
            .shared = &shared,
            .kind = tk,
        }});
    }

    try w.print("\nAll-9-tools concurrent sweep: 1 -> 100B per tool (9 -> 900B aggregate) on 9 threads (Zig 0.17.1, ReleaseFast, x86_64 Linux)\n", .{});
    try w.print("{s:>6} | {s:>6} | {s:>12} | {s:>11} | {s:>19} | {s:>19} | {s:>9}\n", .{
        "scale", "agg", "wall ms", "agg GB/s", "fastest (ms)", "slowest (ms)", "VmHWM kB",
    });
    try w.print("{s:-<6}-+-{s:-<6}-+-{s:-<12}-+-{s:-<11}-+-{s:-<19}-+-{s:-<19}-+-{s:-<9}\n", .{
        "", "", "", "", "", "", "",
    });
    try w.flush();

    var last_scale: u64 = 0;
    var last_wall_ns: u64 = 1;
    var last_worker_ns: [num_tools]u64 = @splat(0);

    var phase: u32 = 0;
    for (scales) |scale| {
        if (scale > max_scale) break;

        // Wait until all 9 threads are parked at the start barrier
        while (true) {
            const r = shared.ready_count.load(.acquire);
            if (r == num_tools) break;
            futexWait(&shared.ready_count.raw, r);
        }

        // Reset counters for this step and release all 9 threads together
        shared.ready_count.store(0, .release);
        shared.done_count.store(0, .release);
        shared.current_scale.store(scale, .release);

        phase += 1;
        const t0 = nowNs();
        shared.go_phase.store(phase, .release);
        futexWake(&shared.go_phase.raw, num_tools);

        // Wait until all 9 threads complete this scale step
        while (true) {
            const d = shared.done_count.load(.acquire);
            if (d == num_tools) break;
            futexWait(&shared.done_count.raw, d);
        }
        const wall_ns: u64 = @intCast(@max(1, nowNs() - t0));

        var fast_idx: usize = 0;
        var slow_idx: usize = 0;
        for (0..num_tools) |i| {
            if (shared.worker_ns[i] < shared.worker_ns[fast_idx]) fast_idx = i;
            if (shared.worker_ns[i] > shared.worker_ns[slow_idx]) slow_idx = i;
        }

        const agg_bytes = scale * num_tools;
        const wall_ms = @as(f64, @floatFromInt(wall_ns)) / 1_000_000.0;
        const agg_gbps = @as(f64, @floatFromInt(agg_bytes)) / @as(f64, @floatFromInt(wall_ns));
        const fast_ms = @as(f64, @floatFromInt(shared.worker_ns[fast_idx])) / 1_000_000.0;
        const slow_ms = @as(f64, @floatFromInt(shared.worker_ns[slow_idx])) / 1_000_000.0;

        var sbuf: [32]u8 = undefined;
        var abuf: [32]u8 = undefined;
        var fbuf: [32]u8 = undefined;
        var lbuf: [32]u8 = undefined;
        const fast_str = try std.fmt.bufPrint(&fbuf, "{s} {d:.3}", .{ @tagName(all_tools[fast_idx]), fast_ms });
        const slow_str = try std.fmt.bufPrint(&lbuf, "{s} {d:.3}", .{ @tagName(all_tools[slow_idx]), slow_ms });

        try w.print("{s:>6} | {s:>6} | {d:>12.3} | {d:>11.2} | {s:>19} | {s:>19} | {d:>9}\n", .{
            formatScale(&sbuf, scale),
            formatAggScale(&abuf, agg_bytes),
            wall_ms,
            agg_gbps,
            fast_str,
            slow_str,
            peakRssKb(io),
        });
        try w.flush();

        last_scale = scale;
        last_wall_ns = wall_ns;
        last_worker_ns = shared.worker_ns;
    }

    // Signal workers to exit cleanly
    while (true) {
        const r = shared.ready_count.load(.acquire);
        if (r == num_tools) break;
        futexWait(&shared.ready_count.raw, r);
    }
    shared.stop.store(1, .release);
    phase += 1;
    shared.go_phase.store(phase, .release);
    futexWake(&shared.go_phase.raw, num_tools);
    for (&threads) |*t| t.join();

    // Print per-tool concurrent breakdown at the final scale step
    var sbuf: [32]u8 = undefined;
    try w.print("\nPer-tool concurrent breakdown at scale {s} ({d} bytes/tool, {d} aggregate bytes):\n", .{
        formatScale(&sbuf, last_scale), last_scale, last_scale * num_tools,
    });
    try w.print("{s:<12} | {s:>12} | {s:>11} | {s:>10}\n", .{ "tool", "elapsed ms", "GB/s", "% of wall" });
    try w.print("{s:-<12}-+-{s:-<12}-+-{s:-<11}-+-{s:-<10}\n", .{ "", "", "", "" });
    for (all_tools, 0..) |tk, i| {
        const ns = last_worker_ns[i];
        const ms = @as(f64, @floatFromInt(ns)) / 1_000_000.0;
        const gbps = @as(f64, @floatFromInt(last_scale)) / @as(f64, @floatFromInt(ns));
        const pct = (@as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(last_wall_ns))) * 100.0;
        try w.print("{s:<12} | {d:>12.3} | {d:>11.2} | {d:>9.2}%\n", .{
            @tagName(tk), ms, gbps, pct,
        });
    }
    try w.flush();
}
