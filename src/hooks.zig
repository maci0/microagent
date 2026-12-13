//! Lifecycle hooks configured under `[hooks]` in `config.toml`.
//!
//! Every public entry point is `noinline` with `@branchHint(.cold)` so default
//! runs with no hooks configured never execute or fault in these pages.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const chat = @import("chat.zig");

pub const Event = enum { pre_tool, post_tool, on_edit, on_stop };

pub const Result = struct {
    allowed: bool = true,
    output: []const u8 = "",
};

const max_output_bytes: usize = 16 * 1024;
const max_tool_args_bytes: usize = 4096;

const wait_poll_interval: Io.Clock.Duration = .{
    .raw = .{ .nanoseconds = 5 * std.time.ns_per_ms },
    .clock = .awake,
};

/// Runs one lifecycle hook command via `/bin/sh -c <cmd>` with a cloned copy of
/// `base_env` augmented with hook metadata. Captures up to 16 KiB of combined
/// stdout/stderr and enforces `timeout_ms`, killing the child process group on
/// expiry.
pub noinline fn run(
    io: std.Io,
    arena: std.mem.Allocator,
    cmd: []const u8,
    event: Event,
    tool_name: []const u8,
    tool_args: []const u8,
    tool_outcome: []const u8,
    base_env: *const std.process.Environ.Map,
    timeout_ms: u64,
) Result {
    @branchHint(.cold);
    if (cmd.len == 0) return .{ .allowed = true, .output = "" };
    if (std.mem.indexOfScalar(u8, cmd, 0) != null)
        return .{ .allowed = false, .output = chat.coldBytes("hook command contains NUL byte") };

    var child = blk: {
        var scratch_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        var env = base_env.clone(scratch) catch
            return .{ .allowed = false, .output = chat.coldBytes("hook failed: out of memory") };

        const safe_name = stripNul(scratch, tool_name) catch
            return .{ .allowed = false, .output = chat.coldBytes("hook failed: out of memory") };
        const safe_args = stripNul(scratch, chat.clamp(tool_args, max_tool_args_bytes)) catch
            return .{ .allowed = false, .output = chat.coldBytes("hook failed: out of memory") };
        const safe_outcome = stripNul(scratch, tool_outcome) catch
            return .{ .allowed = false, .output = chat.coldBytes("hook failed: out of memory") };

        env.put("MICROAGENT_HOOK_EVENT", @tagName(event)) catch
            return .{ .allowed = false, .output = chat.coldBytes("hook failed: out of memory") };
        env.put("MICROAGENT_TOOL_NAME", safe_name) catch
            return .{ .allowed = false, .output = chat.coldBytes("hook failed: out of memory") };
        env.put("MICROAGENT_TOOL_ARGS", safe_args) catch
            return .{ .allowed = false, .output = chat.coldBytes("hook failed: out of memory") };
        env.put("MICROAGENT_TOOL_OUTCOME", safe_outcome) catch
            return .{ .allowed = false, .output = chat.coldBytes("hook failed: out of memory") };

        break :blk std.process.spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", cmd },
            .pgid = 0,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .environ_map = &env,
        }) catch return .{ .allowed = false, .output = chat.coldBytes("hook failed: could not spawn /bin/sh") };
    };

    const pgid: std.posix.pid_t = @intCast(child.id.?);
    defer {
        signalGroup(pgid);
        child.kill(io);
    }

    const files = [2]Io.File{ child.stdout.?, child.stderr.? };
    var bufs: [2][4096]u8 = undefined;
    var vecs: [2][1][]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;

    var storage: [2]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    for (0..2) |i| {
        vecs[i] = .{&bufs[i]};
        batch.addAt(@intCast(i), .{ .file_read_streaming = .{
            .file = files[i],
            .data = &vecs[i],
        } });
    }

    const timeout: Io.Timeout = .{
        .duration = .{
            .raw = .{ .nanoseconds = timeout_ms *| std.time.ns_per_ms },
            .clock = .awake,
        },
    };
    const deadline = timeout.toDeadline(io);

    var draining: usize = files.len;
    var timed_out = false;
    while (draining > 0) {
        batch.awaitConcurrent(io, deadline) catch |err| {
            if (err == error.Timeout) timed_out = true;
            break;
        };
        while (batch.next()) |completion| {
            const i = completion.index;
            const n = completion.result.file_read_streaming catch {
                draining -= 1;
                continue;
            };
            if (n > 0 and out.items.len < max_output_bytes) {
                const take = @min(n, max_output_bytes - out.items.len);
                out.appendSlice(arena, bufs[i][0..take]) catch {};
            }
            vecs[i] = .{&bufs[i]};
            batch.addAt(i, .{ .file_read_streaming = .{
                .file = files[i],
                .data = &vecs[i],
            } });
        }
    }

    if (timed_out) {
        return .{
            .allowed = false,
            .output = if (out.items.len > 0) out.items else chat.coldBytes("hook timed out"),
        };
    }

    const term = waitBounded(io, &child, pgid, deadline) catch |err| {
        if (err == error.Timeout) {
            return .{
                .allowed = false,
                .output = if (out.items.len > 0) out.items else chat.coldBytes("hook timed out"),
            };
        }
        return .{
            .allowed = false,
            .output = if (out.items.len > 0) out.items else chat.coldBytes("hook wait failed"),
        };
    };

    return switch (term) {
        .exited => |code| if (code == 0)
            .{ .allowed = true, .output = out.items }
        else
            .{
                .allowed = false,
                .output = if (out.items.len > 0) out.items else chat.coldBytes("hook exited with non-zero status"),
            },
        .signal => .{
            .allowed = false,
            .output = if (out.items.len > 0) out.items else chat.coldBytes("hook terminated by signal"),
        },
        .stopped, .unknown => .{
            .allowed = false,
            .output = if (out.items.len > 0) out.items else chat.coldBytes("hook terminated abnormally"),
        },
    };
}

fn stripNul(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, text, 0) == null) return text;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, text.len);
    for (text) |byte| {
        if (byte != 0) out.appendAssumeCapacity(byte);
    }
    return out.items;
}

fn signalGroup(pgid: std.posix.pid_t) void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    if (pgid <= 0) return;
    const rc = std.posix.system.kill(-pgid, .KILL);
    switch (std.posix.errno(rc)) {
        .SUCCESS, .SRCH, .PERM, .INVAL => return,
        else => return,
    }
}

fn waitBounded(
    io: Io,
    child: *std.process.Child,
    pgid: std.posix.pid_t,
    deadline: Io.Timeout,
) !std.process.Child.Term {
    const opening = deadline.toDurationFromNow(io) orelse return child.wait(io);
    if (opening.raw.nanoseconds <= 0) return error.Timeout;

    if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        if (child.id) |pid| {
            var status: if (builtin.link_libc) c_int else i32 = undefined;
            while (true) {
                const rc = std.posix.system.waitpid(pid, &status, std.posix.W.NOHANG);
                switch (std.posix.errno(rc)) {
                    .SUCCESS => {
                        if (rc != 0) {
                            if (child.stdin) |*f| {
                                f.close(io);
                                child.stdin = null;
                            }
                            if (child.stdout) |*f| {
                                f.close(io);
                                child.stdout = null;
                            }
                            if (child.stderr) |*f| {
                                f.close(io);
                                child.stderr = null;
                            }
                            child.id = null;
                            const ustatus: u32 = @bitCast(status);
                            return if (std.posix.W.IFEXITED(ustatus))
                                .{ .exited = std.posix.W.EXITSTATUS(ustatus) }
                            else if (std.posix.W.IFSIGNALED(ustatus))
                                .{ .signal = std.posix.W.TERMSIG(ustatus) }
                            else if (std.posix.W.IFSTOPPED(ustatus))
                                .{ .stopped = std.posix.W.STOPSIG(ustatus) }
                            else
                                .{ .unknown = ustatus };
                        }
                        break;
                    },
                    .INTR => continue,
                    else => break,
                }
            }
        }
    }

    const Waiting = struct {
        child: *std.process.Child,
        io: Io,
        pgid: std.posix.pid_t,
        deadline: Io.Timeout,
        term: std.process.Child.Term = .{ .exited = 0 },
        wait_err: ?anyerror = null,
        settled: std.atomic.Value(bool) = .init(false),
        timed_out: std.atomic.Value(bool) = .init(false),

        fn waitForExit(self: *@This()) void {
            if (self.child.wait(self.io)) |t| {
                self.term = t;
            } else |err| {
                self.wait_err = err;
            }
            _ = self.settled.cmpxchgStrong(false, true, .acq_rel, .acquire);
        }

        fn signalAtDeadline(self: *@This()) void {
            while (!self.settled.load(.acquire)) {
                const left = self.deadline.toDurationFromNow(self.io) orelse return;
                if (left.raw.nanoseconds <= 0) break;
                const slice: Io.Clock.Duration = .{
                    .raw = .{ .nanoseconds = @min(left.raw.nanoseconds, wait_poll_interval.raw.nanoseconds) },
                    .clock = .awake,
                };
                slice.sleep(self.io) catch break;
            }
            if (self.settled.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
            self.timed_out.store(true, .release);
            signalGroup(self.pgid);
        }
    };

    var waiting: Waiting = .{ .child = child, .io = io, .pgid = pgid, .deadline = deadline };
    var group: Io.Group = .init;
    defer group.cancel(io);
    group.concurrent(io, Waiting.waitForExit, .{&waiting}) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.NoConcurrency,
        else => |e| return e,
    };
    group.concurrent(io, Waiting.signalAtDeadline, .{&waiting}) catch |err| switch (err) {
        error.ConcurrencyUnavailable => {
            signalGroup(pgid);
            return error.NoConcurrency;
        },
    };
    group.await(io) catch {};
    if (waiting.timed_out.load(.acquire)) return error.Timeout;
    if (waiting.wait_err) |err| return err;
    return waiting.term;
}

test "hook pre_tool exit 0 returns allowed = true" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/bin:/usr/bin");

    const res = run(io, arena, "printf 'ok'", .pre_tool, "bash", "{\"cmd\":\"ls\"}", "", &env, 5_000);
    try std.testing.expect(res.allowed);
    try std.testing.expectEqualStrings("ok", res.output);
}

test "hook pre_tool exit 1 returns allowed = false and captures stdout message" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/bin:/usr/bin");

    const res = run(io, arena, "printf 'blocked by policy'; exit 1", .pre_tool, "bash", "{\"cmd\":\"rm -rf /\"}", "", &env, 5_000);
    try std.testing.expect(!res.allowed);
    try std.testing.expectEqualStrings("blocked by policy", res.output);
}

test "hook exposes MICROAGENT_HOOK_* environment variables and caps tool args" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/bin:/usr/bin");
    try env.put("INHERITED_VAR", "kept");

    const res = run(
        io,
        arena,
        "printf '%s|%s|%s|%s|%s' \"$MICROAGENT_HOOK_EVENT\" \"$MICROAGENT_TOOL_NAME\" \"$MICROAGENT_TOOL_ARGS\" \"$MICROAGENT_TOOL_OUTCOME\" \"$INHERITED_VAR\"",
        .post_tool,
        "edit",
        "{\"path\":\"a.zig\"}",
        "ok",
        &env,
        5_000,
    );
    try std.testing.expect(res.allowed);
    try std.testing.expectEqualStrings("post_tool|edit|{\"path\":\"a.zig\"}|ok|kept", res.output);

    // Base env is not mutated by hook execution.
    try std.testing.expect(env.get("MICROAGENT_HOOK_EVENT") == null);

    // MICROAGENT_TOOL_ARGS is capped at 4096 bytes.
    const big_args = try arena.alloc(u8, 6000);
    @memset(big_args, 'a');
    const capped = run(io, arena, "printf '%s' \"${#MICROAGENT_TOOL_ARGS}\"", .on_edit, "write", big_args, "written", &env, 5_000);
    try std.testing.expect(capped.allowed);
    try std.testing.expectEqualStrings("4096", capped.output);
}

test "hook enforces timeout_ms and caps combined output at 16 KiB" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/bin:/usr/bin");

    const slow = run(io, arena, "sleep 5", .on_stop, "", "", "", &env, 150);
    try std.testing.expect(!slow.allowed);
    try std.testing.expect(slow.output.len > 0);

    const loud = run(io, arena, "dd if=/dev/zero bs=1024 count=32 2>/dev/null | tr '\\0' 'x'", .post_tool, "bash", "", "", &env, 5_000);
    try std.testing.expect(loud.allowed);
    try std.testing.expectEqual(@as(usize, 16 * 1024), loud.output.len);
}
