//! Core engine 1 -> 100B (10x step) scaling benchmark suite.
//!
//! Sweeps all 6 core hotpaths across 12 orders of magnitude
//! (1, 10, 100, 1K, 10K, 100K, 1M, 10M, 100M, 1B, 10B, 100B bytes)
//! with bounded, flat peak RSS (`VmHWM`).
//!
//! Kernels:
//!   - terminal_safe        (`chat.terminalSafe`)
//!   - terminal_safe_answer (`chat.terminalSafeAnswer`)
//!   - write_json_content   (`chat.writeJsonContent`)
//!   - compact              (`conversation.ToolIndex.compact`)
//!   - sse_content          (`stream.applyFrame`, 49 B content frame)
//!   - sse_tool_args        (`stream.applyFrame`, 120 B tool-arg frame)
//!
//! Usage:
//!   zig build-exe -OReleaseFast \
//!     --dep chat --dep stream --dep conversation \
//!     -Mroot=bench/scale.zig \
//!     -Mchat=src/chat.zig \
//!     --dep chat.zig=chat -Mnet=src/net.zig \
//!     --dep chat.zig=chat --dep net.zig=net -Mskill=src/skill.zig \
//!     --dep chat.zig=chat -Mstream=src/stream.zig \
//!     --dep chat.zig=chat --dep net.zig=net --dep skill.zig=skill -Mconversation=src/conversation.zig \
//!     -femit-bin=/tmp/bench-core-100b
//!   /tmp/bench-core-100b [--kernel <name>] [--max <bytes>]

const std = @import("std");
const chat = @import("chat");
const stream = @import("stream");
const conversation = @import("conversation");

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

const Kernel = enum {
    terminal_safe,
    terminal_safe_answer,
    write_json_content,
    compact,
    sse_content,
    sse_tool_args,
};

const all_kernels = [_]Kernel{
    .terminal_safe,
    .terminal_safe_answer,
    .write_json_content,
    .compact,
    .sse_content,
    .sse_tool_args,
};

fn nowNs() i128 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
}

fn readVmHwmKb() usize {
    const fd = std.os.linux.open("/proc/self/status", .{ .ACCMODE = .RDONLY }, 0);
    if (@as(isize, @bitCast(fd)) < 0) return 0;
    defer _ = std.os.linux.close(@intCast(fd));
    var buf: [4096]u8 = undefined;
    const n_raw = std.os.linux.read(@intCast(fd), &buf, buf.len);
    const n: usize = if (@as(isize, @bitCast(n_raw)) > 0) n_raw else return 0;
    const text = buf[0..n];
    const needle = "VmHWM:";
    const at = std.mem.indexOf(u8, text, needle) orelse return 0;
    var rest = std.mem.trimStart(u8, text[at + needle.len ..], " \t");
    const end = std.mem.indexOfAny(u8, rest, " \t\n") orelse rest.len;
    rest = rest[0..end];
    return std.fmt.parseInt(usize, rest, 10) catch 0;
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

fn formatFramesPerSec(buf: []u8, fps: f64) []const u8 {
    if (fps >= 1e6) {
        return std.fmt.bufPrint(buf, "{d:7.2} M/s", .{fps / 1e6}) catch "?";
    } else if (fps >= 1e3) {
        return std.fmt.bufPrint(buf, "{d:7.2} K/s", .{fps / 1e3}) catch "?";
    }
    return std.fmt.bufPrint(buf, "{d:7.1}  /s", .{fps}) catch "?";
}

fn printRow(
    w: *std.Io.Writer,
    kname: []const u8,
    scale: u64,
    elapsed_ns: i128,
    actual_bytes: u64,
    frames: ?u64,
) !void {
    var scale_buf: [32]u8 = undefined;
    var fps_buf: [32]u8 = undefined;
    const ns_f = @as(f64, @floatFromInt(@max(@as(i128, 1), elapsed_ns)));
    const ms = ns_f / 1e6;
    const sec = ns_f / 1e9;
    const gbps = (@as(f64, @floatFromInt(actual_bytes)) / sec) / 1e9;
    const fps_str: []const u8 = if (frames) |f|
        formatFramesPerSec(&fps_buf, @as(f64, @floatFromInt(f)) / sec)
    else
        "-";
    try w.print("{s:<20} | {s:>6} | {d:12.4} | {d:9.2} | {s:>12} | {d:>9}\n", .{
        kname,
        formatScale(&scale_buf, scale),
        ms,
        gbps,
        fps_str,
        readVmHwmKb(),
    });
    try w.flush();
}

fn runTerminalSafe(gpa: std.mem.Allocator, w: *std.Io.Writer, max_scale: u64) !void {
    const chunk_cap: usize = 1024 * 1024;
    const src = try gpa.alloc(u8, chunk_cap);
    defer gpa.free(src);
    @memset(src, 'a');
    var k: usize = 79;
    while (k < src.len) : (k += 80) src[k] = ' ';

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    // Warmup
    {
        const s = chat.terminalSafe(arena.allocator(), src[0..4096]);
        std.mem.doNotOptimizeAway(s.ptr);
        _ = arena.reset(.retain_capacity);
    }

    for (scales) |scale| {
        if (scale > max_scale) break;
        var sink: usize = 0;
        const t0 = nowNs();
        var rem: u64 = scale;
        while (rem > 0) {
            const n: usize = @intCast(@min(rem, chunk_cap));
            const s = chat.terminalSafe(arena.allocator(), src[0..n]);
            sink +%= s.len;
            _ = arena.reset(.retain_capacity);
            rem -= n;
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(sink);
        try printRow(w, "terminal_safe", scale, dt, scale, null);
    }
}

fn runTerminalSafeAnswer(gpa: std.mem.Allocator, w: *std.Io.Writer, max_scale: u64) !void {
    const chunk_cap: usize = 1024 * 1024;
    const src = try gpa.alloc(u8, chunk_cap);
    defer gpa.free(src);
    @memset(src, 'a');
    var k: usize = 79;
    while (k < src.len) : (k += 80) src[k] = ' ';

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    // Warmup
    {
        const s = try chat.terminalSafeAnswer(arena.allocator(), src[0..4096]);
        std.mem.doNotOptimizeAway(s.ptr);
        _ = arena.reset(.retain_capacity);
    }

    for (scales) |scale| {
        if (scale > max_scale) break;
        var sink: usize = 0;
        const t0 = nowNs();
        var rem: u64 = scale;
        while (rem > 0) {
            const n: usize = @intCast(@min(rem, chunk_cap));
            const s = try chat.terminalSafeAnswer(arena.allocator(), src[0..n]);
            sink +%= s.len;
            _ = arena.reset(.retain_capacity);
            rem -= n;
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(sink);
        try printRow(w, "terminal_safe_answer", scale, dt, scale, null);
    }
}

fn runWriteJsonContent(gpa: std.mem.Allocator, w: *std.Io.Writer, max_scale: u64) !void {
    const chunk_cap: usize = 1024 * 1024;
    const src = try gpa.alloc(u8, chunk_cap);
    defer gpa.free(src);
    @memset(src, 'a');
    var k: usize = 79;
    while (k < src.len) : (k += 80) src[k] = ' ';

    var disc_buf: [65536]u8 = undefined;
    var disc = std.Io.Writer.Discarding.init(&disc_buf);

    // Warmup
    {
        const n = try chat.writeJsonContent(&disc.writer, src[0..4096]);
        std.mem.doNotOptimizeAway(n);
    }

    for (scales) |scale| {
        if (scale > max_scale) break;
        var sink: usize = 0;
        const t0 = nowNs();
        var rem: u64 = scale;
        while (rem > 0) {
            const n: usize = @intCast(@min(rem, chunk_cap));
            sink +%= try chat.writeJsonContent(&disc.writer, src[0..n]);
            rem -= n;
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(sink);
        try printRow(w, "write_json_content", scale, dt, scale, null);
    }
}

fn runCompact(io: std.Io, gpa: std.mem.Allocator, w: *std.Io.Writer, max_scale: u64) !void {
    const blob_len: usize = 8192;
    const blob = try gpa.alloc(u8, blob_len);
    defer gpa.free(blob);
    @memset(blob, 'x');

    // Reusable 4 MiB template conversation (512 x 8 KiB tool results -> ~4.24 MB)
    // so 10M -> 100B sweeps stream in bounded memory with flat VmHWM.
    var tmpl_4m_msgs: std.ArrayList(u8) = .empty;
    defer tmpl_4m_msgs.deinit(gpa);
    var tmpl_4m_index: conversation.ToolIndex = .{};
    defer tmpl_4m_index.deinit(gpa);
    try conversation.openConversation(gpa, &tmpl_4m_msgs, conversation.system_prompt, "fix the bug");
    try conversation.appendToolResults(gpa, &tmpl_4m_msgs, &tmpl_4m_index, 512, blob);

    // Reusable 1 MiB template conversation (128 x 8 KiB tool results -> ~1.06 MB)
    var tmpl_1m_msgs: std.ArrayList(u8) = .empty;
    defer tmpl_1m_msgs.deinit(gpa);
    var tmpl_1m_index: conversation.ToolIndex = .{};
    defer tmpl_1m_index.deinit(gpa);
    try conversation.openConversation(gpa, &tmpl_1m_msgs, conversation.system_prompt, "fix the bug");
    try conversation.appendToolResults(gpa, &tmpl_1m_msgs, &tmpl_1m_index, 128, blob);

    var work_msgs: std.ArrayList(u8) = .empty;
    defer work_msgs.deinit(gpa);
    try work_msgs.ensureTotalCapacity(gpa, tmpl_4m_msgs.items.len);

    var work_index: conversation.ToolIndex = .{};
    defer work_index.deinit(gpa);
    try work_index.spans.ensureTotalCapacity(gpa, tmpl_4m_index.spans.items.len);

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();

    // Warmup
    {
        work_msgs.clearRetainingCapacity();
        work_msgs.appendSliceAssumeCapacity(tmpl_1m_msgs.items);
        work_index.spans.clearRetainingCapacity();
        work_index.spans.appendSliceAssumeCapacity(tmpl_1m_index.spans.items);
        var floor: usize = 0;
        work_index.compact(io, &work_msgs, scratch.allocator(), &floor, conversation.conversation_soft_limit, conversation.conversation_soft_limit);
        std.mem.doNotOptimizeAway(work_msgs.items.len);
        _ = scratch.reset(.retain_capacity);
    }

    for (scales) |scale| {
        if (scale > max_scale) break;
        var sink: usize = 0;

        if (scale < 1_000_000) {
            // Sub-1M scale: construct a conversation proportional to `scale`
            // (under conversation_soft_limit, exercises the O(1) guard fast path).
            work_msgs.clearRetainingCapacity();
            work_index.spans.clearRetainingCapacity();
            try conversation.openConversation(gpa, &work_msgs, "", "x");
            if (scale >= 100) {
                const target_results = @max(@as(usize, 1), @as(usize, @intCast(scale)) / blob_len);
                const piece_len: usize = @min(blob_len, @as(usize, @intCast(scale)));
                try conversation.appendToolResults(gpa, &work_msgs, &work_index, target_results, blob[0..piece_len]);
            }
            const before = work_msgs.items.len;
            var floor: usize = 0;
            const t0 = nowNs();
            work_index.compact(io, &work_msgs, scratch.allocator(), &floor, conversation.conversation_soft_limit, conversation.conversation_soft_limit);
            const dt = nowNs() - t0;
            sink +%= work_msgs.items.len;
            _ = scratch.reset(.retain_capacity);
            std.mem.doNotOptimizeAway(sink);
            try printRow(w, "compact", scale, dt, @max(scale, @as(u64, before)), null);
        } else {
            const tmpl_msgs = if (scale == 1_000_000) &tmpl_1m_msgs else &tmpl_4m_msgs;
            const tmpl_index = if (scale == 1_000_000) &tmpl_1m_index else &tmpl_4m_index;
            const batch_bytes: u64 = tmpl_msgs.items.len;
            const batches: u64 = @max(@as(u64, 1), (scale + batch_bytes - 1) / batch_bytes);
            var total_ns: i128 = 0;
            var processed: u64 = 0;

            var b: u64 = 0;
            while (b < batches) : (b += 1) {
                work_msgs.clearRetainingCapacity();
                work_msgs.appendSliceAssumeCapacity(tmpl_msgs.items);
                work_index.spans.clearRetainingCapacity();
                work_index.spans.appendSliceAssumeCapacity(tmpl_index.spans.items);
                var floor: usize = 0;

                const t0 = nowNs();
                work_index.compact(io, &work_msgs, scratch.allocator(), &floor, conversation.conversation_soft_limit, conversation.conversation_soft_limit);
                total_ns += nowNs() - t0;

                sink +%= work_msgs.items.len;
                processed += batch_bytes;
                _ = scratch.reset(.retain_capacity);
            }
            std.mem.doNotOptimizeAway(sink);
            try printRow(w, "compact", scale, total_ns, processed, null);
        }
    }
}

fn runSseContent(gpa: std.mem.Allocator, w: *std.Io.Writer, max_scale: u64) !void {
    const frame = "{\"choices\":[{\"delta\":{\"content\":\"hello world\"}}]}";
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var result: chat.ChatResult = .{};
    defer result.deinit(gpa);
    var calls: std.ArrayList(chat.ToolCall) = .empty;
    defer calls.deinit(gpa);
    var unparsable: usize = 0;

    // Warmup
    for (0..1024) |_| {
        try stream.applyFrame(scratch.allocator(), gpa, frame, &result, &calls, &unparsable);
        _ = scratch.reset(.retain_capacity);
    }
    result.content.clearRetainingCapacity();
    result.streamed = 0;
    unparsable = 0;

    for (scales) |scale| {
        if (scale > max_scale) break;
        const count: u64 = @max(@as(u64, 1), (scale + frame.len - 1) / frame.len);
        result.content.clearRetainingCapacity();
        result.streamed = 0;
        unparsable = 0;

        const t0 = nowNs();
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            try stream.applyFrame(scratch.allocator(), gpa, frame, &result, &calls, &unparsable);
            _ = scratch.reset(.retain_capacity);
            if ((i & 0xFFFF) == 0xFFFF) {
                result.content.clearRetainingCapacity();
                result.streamed = 0;
            }
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(result.content.items.len);
        std.mem.doNotOptimizeAway(unparsable);
        if (unparsable != 0) return error.UnexpectedUnparsableFrame;
        try printRow(w, "sse_content", scale, dt, count * frame.len, count);
    }
}

fn runSseToolArgs(gpa: std.mem.Allocator, w: *std.Io.Writer, max_scale: u64) !void {
    const frame = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}}]}}]}";
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var result: chat.ChatResult = .{};
    defer result.deinit(gpa);
    var calls: std.ArrayList(chat.ToolCall) = .empty;
    defer {
        for (calls.items) |*c| {
            gpa.free(c.id);
            gpa.free(c.name);
            c.args.deinit(gpa);
        }
        calls.deinit(gpa);
    }
    var unparsable: usize = 0;

    // Warmup
    for (0..1024) |_| {
        try stream.applyFrame(scratch.allocator(), gpa, frame, &result, &calls, &unparsable);
        _ = scratch.reset(.retain_capacity);
    }
    if (calls.items.len > 0) calls.items[0].args.clearRetainingCapacity();
    result.streamed = 0;
    unparsable = 0;

    for (scales) |scale| {
        if (scale > max_scale) break;
        const count: u64 = @max(@as(u64, 1), (scale + frame.len - 1) / frame.len);
        if (calls.items.len > 0) calls.items[0].args.clearRetainingCapacity();
        result.streamed = 0;
        unparsable = 0;

        const t0 = nowNs();
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            try stream.applyFrame(scratch.allocator(), gpa, frame, &result, &calls, &unparsable);
            _ = scratch.reset(.retain_capacity);
            if ((i & 0x7FFF) == 0x7FFF) {
                if (calls.items.len > 0) calls.items[0].args.clearRetainingCapacity();
                result.streamed = 0;
            }
        }
        const dt = nowNs() - t0;
        std.mem.doNotOptimizeAway(if (calls.items.len > 0) calls.items[0].args.items.len else 0);
        std.mem.doNotOptimizeAway(unparsable);
        if (unparsable != 0) return error.UnexpectedUnparsableFrame;
        try printRow(w, "sse_tool_args", scale, dt, count * frame.len, count);
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.page_allocator;

    var filter_kernel: ?[]const u8 = null;
    var max_scale: u64 = 100_000_000_000;

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args.deinit();
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--kernel")) {
            filter_kernel = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--max")) {
            const v = args.next() orelse return error.InvalidArguments;
            max_scale = try std.fmt.parseInt(u64, v, 10);
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            var out_buf: [2048]u8 = undefined;
            var stdout_w = std.Io.File.stdout().writer(io, &out_buf);
            try stdout_w.interface.writeAll(
                "Usage: bench-scale [--kernel <name>] [--max <bytes>]\n" ++
                    "Kernels: terminal_safe, terminal_safe_answer, write_json_content, compact, sse_content, sse_tool_args\n",
            );
            try stdout_w.interface.flush();
            return;
        } else {
            return error.InvalidArguments;
        }
    }

    var out_buf: [8192]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout_w.interface;

    try w.print("{s:<20} | {s:>6} | {s:>12} | {s:>9} | {s:>12} | {s:>9}\n", .{
        "kernel", "scale", "elapsed ms", "GB/s", "frames/s", "VmHWM kB",
    });
    try w.print("{s:-<20}-+-{s:-<6}-+-{s:-<12}-+-{s:-<9}-+-{s:-<12}-+-{s:-<9}\n", .{
        "", "", "", "", "", "",
    });
    try w.flush();

    var matched = false;
    for (all_kernels) |k| {
        const kname = @tagName(k);
        if (filter_kernel) |flt| {
            if (!std.mem.eql(u8, flt, kname)) continue;
        }
        matched = true;
        switch (k) {
            .terminal_safe => try runTerminalSafe(gpa, w, max_scale),
            .terminal_safe_answer => try runTerminalSafeAnswer(gpa, w, max_scale),
            .write_json_content => try runWriteJsonContent(gpa, w, max_scale),
            .compact => try runCompact(io, gpa, w, max_scale),
            .sse_content => try runSseContent(gpa, w, max_scale),
            .sse_tool_args => try runSseToolArgs(gpa, w, max_scale),
        }
    }
    if (!matched) return error.UnknownKernel;
}
