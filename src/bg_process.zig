//! Opt-in background process manager (`start`, `logs`, `stop`, `list`, `stopAll`).
//!
//! Standalone leaf module importing only `std` and `builtin`.
//! Uses a fixed-size slot table (`max_slots`) with an inline bounded ring buffer
//! (`log_cap_bytes`) per slot so memory usage is strictly O(1).

const std = @import("std");
const builtin = @import("builtin");

pub const max_slots: usize = 8;
pub const log_cap_bytes: usize = 32 * 1024;
const cmd_preview_cap: usize = 256;

const stop_grace_poll: std.Io.Clock.Duration = .{
    .raw = .{ .nanoseconds = 5 * std.time.ns_per_ms },
    .clock = .awake,
};
const stop_grace_timeout_ns: i96 = 50 * std.time.ns_per_ms; // 50 ms grace window between SIGTERM and SIGKILL

const SpinLock = struct {
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(self: *SpinLock) void {
        var spins: u32 = 0;
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            if (spins < 64) {
                spins += 1;
                std.atomic.spinLoopHint();
            } else {
                std.Thread.yield() catch std.atomic.spinLoopHint();
            }
        }
    }

    fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};

/// Thread-safe, fixed-capacity circular byte buffer for capturing process logs
/// in strictly O(1) memory.
pub const RingBuf = struct {
    buf: [log_cap_bytes]u8 = undefined,
    head: usize = 0,
    len: usize = 0,
    mu: SpinLock = .{},

    pub fn init() RingBuf {
        return .{};
    }

    pub fn reset(self: *RingBuf) void {
        self.mu.lock();
        defer self.mu.unlock();
        self.head = 0;
        self.len = 0;
    }

    pub fn append(self: *RingBuf, bytes: []const u8) void {
        if (bytes.len == 0) return;

        self.mu.lock();
        defer self.mu.unlock();

        if (bytes.len >= log_cap_bytes) {
            @memcpy(&self.buf, bytes[bytes.len - log_cap_bytes ..]);
            self.head = 0;
            self.len = log_cap_bytes;
            return;
        }

        const first = @min(bytes.len, log_cap_bytes - self.head);
        @memcpy(self.buf[self.head .. self.head + first], bytes[0..first]);
        const rem = bytes.len - first;
        if (rem > 0) {
            @memcpy(self.buf[0..rem], bytes[first..]);
        }

        self.head = (self.head + bytes.len) % log_cap_bytes;
        self.len = @min(self.len + bytes.len, log_cap_bytes);
    }

    pub fn readTail(self: *RingBuf, allocator: std.mem.Allocator, max_bytes: usize) std.mem.Allocator.Error![]u8 {
        self.mu.lock();
        defer self.mu.unlock();

        const n = @min(self.len, max_bytes);
        const out = try allocator.alloc(u8, n);
        if (n == 0) return out;

        const tail_start = (self.head + log_cap_bytes - n) % log_cap_bytes;
        const first = @min(n, log_cap_bytes - tail_start);
        @memcpy(out[0..first], self.buf[tail_start .. tail_start + first]);
        const rem = n - first;
        if (rem > 0) {
            @memcpy(out[first..], self.buf[0..rem]);
        }
        return out;
    }
};

const State = enum(u8) {
    empty,
    running,
    exited,
    failed,
};

const Slot = struct {
    in_use: bool = false,
    stopping: bool = false,
    state: State = .empty,
    exit_code: u32 = 0,
    pgid: std.posix.pid_t = 0,
    cmd_buf: [cmd_preview_cap]u8 = undefined,
    cmd_len: usize = 0,
    ring: RingBuf = .{},
    thread: ?std.Thread = null,
    exited_event: std.Io.Event = .unset,
    child: std.process.Child = undefined,
};

var table_mu: SpinLock = .{};
var slots: [max_slots]Slot = @splat(.{});

/// Spawns `/bin/sh -c <cmd>` in its own process group (`pgid = 0`), drains
/// combined stdout+stderr into the slot's bounded `RingBuf` on a background
/// thread, and returns the 1-based slot id (`1..max_slots`).
pub noinline fn start(
    io: std.Io,
    allocator: std.mem.Allocator,
    cmd: []const u8,
    env: *const std.process.Environ.Map,
) !u32 {
    @branchHint(.cold);
    _ = allocator;

    if (cmd.len == 0 or std.mem.indexOfScalar(u8, cmd, 0) != null) {
        return error.InvalidCommand;
    }

    var slot_idx: ?usize = null;
    table_mu.lock();
    for (&slots, 0..) |*s, i| {
        if (!s.in_use) {
            s.in_use = true;
            s.stopping = false;
            s.state = .running;
            s.exit_code = 0;
            s.pgid = 0;
            s.thread = null;
            const preview_len = @min(cmd.len, cmd_preview_cap);
            @memcpy(s.cmd_buf[0..preview_len], cmd[0..preview_len]);
            s.cmd_len = preview_len;
            s.ring.reset();
            s.exited_event.reset();
            slot_idx = i;
            break;
        }
    }
    table_mu.unlock();

    const idx = slot_idx orelse return error.NoFreeSlot;
    const slot = &slots[idx];

    var child = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", cmd },
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .environ_map = env,
    }) catch |err| {
        clearSlot(slot);
        return err;
    };

    const pgid: std.posix.pid_t = @intCast(child.id.?);

    table_mu.lock();
    slot.pgid = pgid;
    slot.child = child;
    table_mu.unlock();

    const thread = std.Thread.spawn(.{}, drainSlot, .{ io, slot }) catch |err| {
        signalGroup(pgid, .KILL);
        child.kill(io);
        clearSlot(slot);
        return err;
    };

    table_mu.lock();
    slot.thread = thread;
    table_mu.unlock();

    return @intCast(idx + 1);
}

/// Returns status (`running` / `exited <code>`) plus the last `tail_bytes` of
/// captured output for slot `id` (`1..max_slots`).
pub noinline fn logs(allocator: std.mem.Allocator, id: u32, tail_bytes: usize) ![]u8 {
    @branchHint(.cold);

    const slot = slotById(id) orelse return error.InvalidSlot;

    table_mu.lock();
    if (!slot.in_use) {
        table_mu.unlock();
        return error.InvalidSlot;
    }
    const state = slot.state;
    const exit_code = slot.exit_code;
    table_mu.unlock();

    const tail = try slot.ring.readTail(allocator, tail_bytes);
    defer allocator.free(tail);

    return switch (state) {
        .running => std.fmt.allocPrint(allocator, "status: running\n{s}", .{tail}),
        .exited => std.fmt.allocPrint(allocator, "status: exited {d}\n{s}", .{ exit_code, tail }),
        .failed => std.fmt.allocPrint(allocator, "status: exited {d}\n{s}", .{ exit_code, tail }),
        .empty => error.InvalidSlot,
    };
}

/// Sends SIGTERM then SIGKILL to the slot's process group, joins the drainer
/// thread, and frees the slot for reuse.
pub noinline fn stop(io: std.Io, id: u32) !void {
    @branchHint(.cold);

    const slot = slotById(id) orelse return error.InvalidSlot;

    table_mu.lock();
    if (!slot.in_use or slot.stopping) {
        table_mu.unlock();
        return error.InvalidSlot;
    }
    slot.stopping = true;
    const pgid = slot.pgid;
    const thread = slot.thread;
    slot.thread = null;
    table_mu.unlock();

    if (pgid != 0) {
        signalGroup(pgid, .TERM);

        const grace_timeout: std.Io.Timeout = .{
            .duration = .{
                .raw = .{ .nanoseconds = stop_grace_timeout_ns },
                .clock = .awake,
            },
        };
        slot.exited_event.waitTimeout(io, grace_timeout) catch {};

        table_mu.lock();
        const still_alive = slot.pgid != 0;
        table_mu.unlock();
        if (still_alive) {
            signalGroup(pgid, .KILL);
        }
    }

    if (thread) |t| {
        t.join();
    }

    clearSlot(slot);
}

/// Lists all active and finished slots with id, status, and command preview.
pub noinline fn list(allocator: std.mem.Allocator) ![]u8 {
    @branchHint(.cold);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var preview_buf: [cmd_preview_cap]u8 = undefined;

    for (&slots, 0..) |*slot, i| {
        table_mu.lock();
        if (!slot.in_use) {
            table_mu.unlock();
            continue;
        }
        const state = slot.state;
        const exit_code = slot.exit_code;
        const cmd_len = slot.cmd_len;
        @memcpy(preview_buf[0..cmd_len], slot.cmd_buf[0..cmd_len]);
        table_mu.unlock();

        const preview = preview_buf[0..cmd_len];
        const line = switch (state) {
            .running => try std.fmt.allocPrint(allocator, "[{d}] running: {s}\n", .{ i + 1, preview }),
            .exited, .failed => try std.fmt.allocPrint(allocator, "[{d}] exited {d}: {s}\n", .{ i + 1, exit_code, preview }),
            .empty => continue,
        };
        defer allocator.free(line);
        try out.appendSlice(allocator, line);
    }

    if (out.items.len == 0) {
        try out.appendSlice(allocator, "(no background processes)\n");
    }

    return out.toOwnedSlice(allocator);
}

/// Stops and frees all active/finished slots. Intended for process-exit cleanup.
pub noinline fn stopAll(io: std.Io) void {
    @branchHint(.cold);
    for (1..max_slots + 1) |id| {
        stop(io, @intCast(id)) catch {};
    }
}

fn slotById(id: u32) ?*Slot {
    if (id == 0 or id > max_slots) return null;
    return &slots[id - 1];
}

fn clearSlot(slot: *Slot) void {
    table_mu.lock();
    slot.in_use = false;
    slot.stopping = false;
    slot.state = .empty;
    slot.exit_code = 0;
    slot.pgid = 0;
    slot.cmd_len = 0;
    slot.thread = null;
    slot.ring.reset();
    table_mu.unlock();
}

fn signalGroup(pgid: std.posix.pid_t, sig: std.posix.SIG) void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    if (pgid <= 0) return;
    const rc = std.posix.system.kill(-pgid, sig);
    switch (std.posix.errno(rc)) {
        .SUCCESS, .SRCH, .PERM, .INVAL => return,
        else => return,
    }
}

fn drainSlot(io: std.Io, slot: *Slot) void {
    const files = [2]std.Io.File{ slot.child.stdout.?, slot.child.stderr.? };
    var bufs: [2][4096]u8 = undefined;
    var vecs: [2][1][]u8 = undefined;

    var storage: [2]std.Io.Operation.Storage = undefined;
    var batch: std.Io.Batch = .init(&storage);
    defer batch.cancel(io);

    for (0..2) |i| {
        vecs[i] = .{&bufs[i]};
        batch.addAt(@intCast(i), .{ .file_read_streaming = .{
            .file = files[i],
            .data = &vecs[i],
        } });
    }

    var draining: usize = files.len;
    while (draining > 0) {
        batch.awaitConcurrent(io, .none) catch break;
        while (batch.next()) |completion| {
            const i = completion.index;
            const n = completion.result.file_read_streaming catch {
                draining -= 1;
                continue;
            };
            if (n > 0) {
                slot.ring.append(bufs[i][0..n]);
            }
            vecs[i] = .{&bufs[i]};
            batch.addAt(i, .{ .file_read_streaming = .{
                .file = files[i],
                .data = &vecs[i],
            } });
        }
    }

    const term = slot.child.wait(io) catch {
        table_mu.lock();
        slot.state = .failed;
        slot.exit_code = 1;
        slot.pgid = 0;
        table_mu.unlock();
        slot.exited_event.set(io);
        return;
    };

    table_mu.lock();
    switch (term) {
        .exited => |code| {
            slot.state = .exited;
            slot.exit_code = code;
        },
        .signal => |sig| {
            slot.state = .exited;
            slot.exit_code = 128 + @as(u32, @backingInt(sig));
        },
        .stopped, .unknown => {
            slot.state = .failed;
            slot.exit_code = 1;
        },
    }
    slot.pgid = 0;
    table_mu.unlock();
    slot.exited_event.set(io);
}

test "RingBuf append, wrap-around, oversize append, and readTail" {
    const allocator = std.testing.allocator;
    var rb = RingBuf.init();

    // Empty read.
    const empty = try rb.readTail(allocator, 64);
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);

    // Basic append and partial/full tail read.
    rb.append("hello ");
    rb.append("world");
    const tail5 = try rb.readTail(allocator, 5);
    defer allocator.free(tail5);
    try std.testing.expectEqualStrings("world", tail5);

    const full = try rb.readTail(allocator, 100);
    defer allocator.free(full);
    try std.testing.expectEqualStrings("hello world", full);

    // Wrap-around across log_cap_bytes boundary.
    rb.reset();
    var chunk: [4096]u8 = undefined;
    // Fill 32 KiB with 'A', then overwrite 10 bytes with "0123456789".
    @memset(&chunk, 'A');
    for (0..(log_cap_bytes / chunk.len)) |_| {
        rb.append(&chunk);
    }
    rb.append("0123456789");

    const wrapped = try rb.readTail(allocator, 16);
    defer allocator.free(wrapped);
    try std.testing.expectEqualStrings("AAAAAA0123456789", wrapped);

    const capped = try rb.readTail(allocator, log_cap_bytes + 100);
    defer allocator.free(capped);
    try std.testing.expectEqual(log_cap_bytes, capped.len);
    try std.testing.expectEqualStrings("0123456789", capped[capped.len - 10 ..]);

    // Single append larger than log_cap_bytes keeps only the trailing log_cap_bytes.
    const big = try allocator.alloc(u8, log_cap_bytes + 50);
    defer allocator.free(big);
    @memset(big, 'X');
    @memcpy(big[big.len - 4 ..], "TAIL");
    rb.append(big);

    const after_big = try rb.readTail(allocator, 8);
    defer allocator.free(after_big);
    try std.testing.expectEqualStrings("XXXXTAIL", after_big);
}

test "bg_process start, logs, list, and stop lifecycle" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    defer stopAll(io);

    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const id = try start(io, allocator, "echo hello-bg; sleep 10", &env);
    try std.testing.expect(id >= 1 and id <= max_slots);

    // Poll briefly until the child's echo reaches the ring buffer.
    var saw_output = false;
    for (0..100) |_| {
        const out = try logs(allocator, id, 1024);
        defer allocator.free(out);
        if (std.mem.indexOf(u8, out, "hello-bg") != null) {
            try std.testing.expect(std.mem.startsWith(u8, out, "status: running\n"));
            saw_output = true;
            break;
        }
        stop_grace_poll.sleep(io) catch {};
    }
    try std.testing.expect(saw_output);

    const listing = try list(allocator);
    defer allocator.free(listing);
    try std.testing.expect(std.mem.indexOf(u8, listing, "running: echo hello-bg; sleep 10") != null);

    try stop(io, id);

    // Stopping frees the slot; querying logs now fails with InvalidSlot.
    try std.testing.expectError(error.InvalidSlot, logs(allocator, id, 1024));

    const empty_list = try list(allocator);
    defer allocator.free(empty_list);
    try std.testing.expectEqualStrings("(no background processes)\n", empty_list);
}

test "bg_process reports exited status for finished commands" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    defer stopAll(io);

    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    const id = try start(io, allocator, "echo bye-bg; exit 7", &env);

    var saw_exited = false;
    for (0..100) |_| {
        const out = try logs(allocator, id, 1024);
        defer allocator.free(out);
        if (std.mem.startsWith(u8, out, "status: exited 7\n")) {
            try std.testing.expect(std.mem.indexOf(u8, out, "bye-bg") != null);
            saw_exited = true;
            break;
        }
        stop_grace_poll.sleep(io) catch {};
    }
    try std.testing.expect(saw_exited);

    try stop(io, id);
}
