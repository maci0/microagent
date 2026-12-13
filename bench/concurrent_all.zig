//! All-tools concurrent scaling benchmark (`1` -> `100B` bytes per tool, 12 x 10x steps).
//!
//! Spawns all 28 built-in tools simultaneously on 28 concurrent OS threads
//! (`read`, `write`, `edit`, `multi_edit`, `todo`, `search`, `ast`, `git`, `bash`,
//! `outline`, `fetch`, `image`, `subagent`, `lsp`, `glob`, `tree`, `read_many`,
//! `diff`, `apply_patch`, `json_edit`, `memory`, `bg_process`, `file_ops`, `stat`,
//! `find_symbol`, `think`, `http`, `ask_user`),
//! synchronized at a per-scale start barrier so all 28 tools are active at once.
//! At the `100B` step, all 28 threads process `28 x 100B = 2,800,000,000,000` (2.8T)
//! aggregate bytes concurrently.
//!
//! Build & run:
//!   zig build bench-concurrent-all -Doptimize=ReleaseFast -- --max 100000000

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

const num_tools = 28;
const chunk_cap: usize = 1024 * 1024;
const outline_chunk_cap: usize = 16 * 1024;
const html_chunk_cap: usize = 64 * 1024;
const png_chunk_cap: usize = 64 * 1024;
const subagent_chunk_cap: usize = 32 * 1024;
const glob_chunk_cap: usize = 64 * 1024;
const tree_chunk_cap: usize = 64 * 1024;
const mem_chunk_cap: usize = 16 * 1024;
const bg_chunk_cap: usize = 4096;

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
    outline = 9,
    fetch = 10,
    image = 11,
    subagent = 12,
    lsp = 13,
    glob = 14,
    tree = 15,
    read_many = 16,
    diff = 17,
    apply_patch = 18,
    json_edit = 19,
    memory = 20,
    bg_process = 21,
    file_ops = 22,
    stat = 23,
    find_symbol = 24,
    think = 25,
    http = 26,
    ask_user = 27,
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
        28 => "28",
        280 => "280",
        2_800 => "2.8K",
        28_000 => "28K",
        280_000 => "280K",
        2_800_000 => "2.8M",
        28_000_000 => "28M",
        280_000_000 => "280M",
        2_800_000_000 => "2.8B",
        28_000_000_000 => "28B",
        280_000_000_000 => "280B",
        2_800_000_000_000 => "2.8T",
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
    outline_buf: []const u8,
    html_buf: []const u8,
    png_buf: []const u8,
    lsp_big: []const u8,
    lsp_small: []const u8,
    glob_buf: []const u8,
    diff_big_a: []const u8,
    diff_big_b: []const u8,
    diff_big_patch: []const u8,
    diff_small_a: []const u8,
    diff_small_b: []const u8,
    diff_small_patch: []const u8,
    json_big: []const u8,
    json_small: []const u8,
    mem_buf: []const u8,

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

    // Private RingBuf for bg_process tool
    var bg_ring = bg_process.RingBuf.init();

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
            .outline => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, outline_chunk_cap));
                    const out = outline.extractOutline(arena_state.allocator(), .zig, shared.outline_buf[0..n], 60) catch "";
                    sink +%= out.len;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .fetch => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, html_chunk_cap));
                    if (fetch.isBlockedHost("docs.example.com")) sink +%= 1;
                    const text = fetch.stripHtmlToText(arena_state.allocator(), shared.html_buf[0..n]) catch "";
                    sink +%= text.len;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .image => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, png_chunk_cap));
                    const slice = shared.png_buf[0..n];
                    const mime = image.sniffMime(slice) orelse "image/png";
                    const uri = image.encodeDataUri(arena_state.allocator(), mime, slice) catch "";
                    sink +%= uri.len;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .subagent => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, subagent_chunk_cap));
                    const depth = subagent.parseDepth("1") catch 0;
                    const formatted = subagent.formatSubagentResult(arena_state.allocator(), 0, shared.line_buf[0..n], "", 32768) catch "";
                    sink +%= formatted.len +% depth;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .lsp => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const frame = if (rem < shared.lsp_big.len) shared.lsp_small else shared.lsp_big;
                    if (lsp.parseFrameHeader(frame)) |hdr| {
                        const body = frame[hdr.body_start..@min(frame.len, hdr.body_start + hdr.content_length)];
                        const diag = lsp.formatPublishDiagnostics(arena_state.allocator(), body, 64) catch "";
                        sink +%= diag.len;
                    }
                    _ = arena_state.reset(.retain_capacity);
                    rem -|= frame.len;
                }
            },
            .glob => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, glob_chunk_cap));
                    var it = std.mem.splitScalar(u8, shared.glob_buf[0..n], '\n');
                    while (it.next()) |path| {
                        if (path.len == 0) continue;
                        if (glob_mod.matchGlob("src/**/*.zig", path)) sink +%= 1;
                    }
                    rem -= n;
                }
            },
            .tree => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const target: usize = @intCast(@min(rem, tree_chunk_cap));
                    var out: std.ArrayList(u8) = .empty;
                    out.ensureTotalCapacity(arena_state.allocator(), target + 64) catch {};
                    var k: usize = 0;
                    while (out.items.len < target) : (k += 1) {
                        const is_dir = (k & 7) == 0;
                        tree_mod.formatTreeEntry(
                            arena_state.allocator(),
                            &out,
                            "|   |-- ",
                            (k & 3) == 3,
                            "line_buffer.zig",
                            is_dir,
                            if (is_dir) null else 4096,
                        ) catch break;
                    }
                    sink +%= out.items.len;
                    _ = arena_state.reset(.retain_capacity);
                    rem -|= out.items.len;
                }
            },
            .read_many => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, chunk_cap));
                    sink +%= read_many.sliceLines(shared.line_buf[0..n], 1, 20_000).len;
                    rem -= n;
                }
            },
            .diff => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const use_small = rem < shared.diff_big_a.len;
                    const a = if (use_small) shared.diff_small_a else shared.diff_big_a;
                    const b = if (use_small) shared.diff_small_b else shared.diff_big_b;
                    const d = diff_mod.unifiedDiff(arena_state.allocator(), "a/sample.zig", "b/sample.zig", a, b, 3) catch "";
                    sink +%= d.len;
                    _ = arena_state.reset(.retain_capacity);
                    rem -|= a.len;
                }
            },
            .apply_patch => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const use_small = rem < shared.diff_big_a.len;
                    const a = if (use_small) shared.diff_small_a else shared.diff_big_a;
                    const p = if (use_small) shared.diff_small_patch else shared.diff_big_patch;
                    if (patch_mod.parseUnifiedDiff(arena_state.allocator(), p)) |fps| {
                        if (fps.len > 0) {
                            const patched = patch_mod.applyFilePatch(arena_state.allocator(), a, fps[0]) catch "";
                            sink +%= patched.len;
                        }
                    } else |_| {}
                    _ = arena_state.reset(.retain_capacity);
                    rem -|= a.len;
                }
            },
            .json_edit => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const payload = if (rem < shared.json_big.len) shared.json_small else shared.json_big;
                    const edited = json_edit.editJson(arena_state.allocator(), payload, .set, "/cells/0/source/0", "\"updated\"") catch "";
                    sink +%= edited.len;
                    _ = arena_state.reset(.retain_capacity);
                    rem -|= payload.len;
                }
            },
            .memory => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, mem_chunk_cap));
                    if (memory_mod.isValidKey("project_build_flags")) sink +%= 1;
                    if (memory_mod.looksLikeSecret(shared.mem_buf[0..n])) sink +%= 1;
                    rem -= n;
                }
            },
            .bg_process => {
                bg_ring.reset();
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, bg_chunk_cap));
                    bg_ring.append(shared.line_buf[0..n]);
                    const tail = bg_ring.readTail(arena_state.allocator(), 4096) catch "";
                    sink +%= tail.len;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .file_ops => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, glob_chunk_cap));
                    var it = std.mem.splitScalar(u8, shared.glob_buf[0..n], '\n');
                    while (it.next()) |path| {
                        if (path.len == 0) continue;
                        if (file_ops.validatePath(path)) sink +%= 1;
                    }
                    rem -= n;
                }
            },
            .stat => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, chunk_cap));
                    const lines = stat_mod.countLines(shared.line_buf[0..n]);
                    const formatted = stat_mod.formatStat(
                        arena_state.allocator(),
                        path_sample,
                        "file",
                        n,
                        1700000000,
                        0o644,
                        lines,
                        null,
                    ) catch "";
                    sink +%= formatted.len +% lines;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .find_symbol => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, outline_chunk_cap));
                    var out: std.ArrayList(u8) = .empty;
                    const hits = find_symbol.findInContent(
                        arena_state.allocator(),
                        .zig,
                        "src/compute.zig",
                        shared.outline_buf[0..n],
                        "computeBlock",
                        false,
                        60,
                        &out,
                    ) catch 0;
                    sink +%= out.items.len +% hits;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .think => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, mem_chunk_cap));
                    const ok = think_mod.validateThought(shared.mem_buf[0..n]) catch "";
                    sink +%= ok.len;
                    rem -= n;
                }
            },
            .http => {
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, subagent_chunk_cap));
                    if (http_tool.isAllowedUrl("https://api.example.com/v1/items", false)) sink +%= 1;
                    if (http_tool.validateHeader("Authorization", "Bearer tok_12345")) sink +%= 1;
                    const resp = http_tool.formatResponse(arena_state.allocator(), 200, "application/json", shared.line_buf[0..n], false) catch "";
                    sink +%= resp.len;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
                }
            },
            .ask_user => {
                const choices = [_][]const u8{ "ReleaseFast", "ReleaseSmall", "ReleaseSafe", "Debug" };
                var rem: u64 = scale;
                while (rem > 0) {
                    const n: usize = @intCast(@min(rem, ask_user.max_question_bytes));
                    const prompt = ask_user.formatPrompt(arena_state.allocator(), shared.mem_buf[0..n], &choices) catch "";
                    const ans = ask_user.resolveAnswer("  2\r\n", &choices);
                    sink +%= prompt.len +% ans.len;
                    _ = arena_state.reset(.retain_capacity);
                    rem -= n;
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

    const outline_buf = try gpa.alloc(u8, outline_chunk_cap);
    defer gpa.free(outline_buf);
    {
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
        while (pos + block.len <= outline_buf.len) : (pos += block.len) {
            @memcpy(outline_buf[pos .. pos + block.len], block);
        }
        @memset(outline_buf[pos..], ' ');
    }

    const html_buf = try gpa.alloc(u8, html_chunk_cap);
    defer gpa.free(html_buf);
    {
        const block = "<article><h2>Section</h2><p>Hello &amp; welcome to <b>microagent</b> &mdash; zero-libc tool.</p><script>var x=1;</script><style>.a{color:red}</style></article>\n";
        var pos: usize = 0;
        while (pos + block.len <= html_buf.len) : (pos += block.len) {
            @memcpy(html_buf[pos .. pos + block.len], block);
        }
        @memset(html_buf[pos..], ' ');
    }

    const png_buf = try gpa.alloc(u8, png_chunk_cap);
    defer gpa.free(png_buf);
    {
        const sig = "\x89PNG\r\n\x1a\n";
        @memcpy(png_buf[0..sig.len], sig);
        for (png_buf[sig.len..], 0..) |*b, i| {
            b.* = @truncate((i *% 131) +% 17);
        }
    }

    const lsp_big = try buildLspFrame(gpa, 25);
    defer gpa.free(lsp_big);
    const lsp_small = try buildLspFrame(gpa, 1);
    defer gpa.free(lsp_small);

    const glob_buf = try gpa.alloc(u8, glob_chunk_cap);
    defer gpa.free(glob_buf);
    {
        const line = "src/components/editor/viewport/rendering/line_buffer.zig\n";
        var pos: usize = 0;
        while (pos + line.len <= glob_buf.len) : (pos += line.len) {
            @memcpy(glob_buf[pos .. pos + line.len], line);
        }
        @memset(glob_buf[pos..], ' ');
    }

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

    const mem_buf = try gpa.alloc(u8, mem_chunk_cap);
    defer gpa.free(mem_buf);
    {
        const line = "Architecture note: microagent uses zero-libc Zig 0.17.1 with bounded arenas and SIMD hotpaths.\n";
        var pos: usize = 0;
        while (pos + line.len <= mem_buf.len) : (pos += line.len) {
            @memcpy(mem_buf[pos .. pos + line.len], line);
        }
        @memset(mem_buf[pos..], ' ');
    }

    var shared = SharedState{
        .io = io,
        .line_buf = line_buf,
        .blame_buf = blame_buf,
        .cmd_buf = cmd_buf,
        .todo_big = todo_json_list.items,
        .outline_buf = outline_buf,
        .html_buf = html_buf,
        .png_buf = png_buf,
        .lsp_big = lsp_big,
        .lsp_small = lsp_small,
        .glob_buf = glob_buf,
        .diff_big_a = diff_big.a,
        .diff_big_b = diff_big.b,
        .diff_big_patch = diff_big.diff,
        .diff_small_a = diff_small.a,
        .diff_small_b = diff_small.b,
        .diff_small_patch = diff_small.diff,
        .json_big = json_big,
        .json_small = json_small,
        .mem_buf = mem_buf,
    };

    var threads: [num_tools]std.Thread = undefined;
    for (all_tools, 0..) |tk, i| {
        threads[i] = try std.Thread.spawn(.{}, workerMain, .{WorkerArgs{
            .shared = &shared,
            .kind = tk,
        }});
    }

    try w.print("\nAll-28-tools concurrent sweep: 1 -> 100B per tool (28 -> 2.8T aggregate) on 28 threads (Zig 0.17.1, ReleaseFast, x86_64 Linux)\n", .{});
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
