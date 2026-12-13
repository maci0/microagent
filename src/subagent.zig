//! Scoped self-exec subagent runner.
//!
//! Spawns a fresh instance of the microagent binary in its own process group
//! with a bounded turn budget, wall-clock timeout, output cap, and depth guard
//! (`MICROAGENT_SUBAGENT_DEPTH`) to prevent unbounded recursive nesting.
//!
//! The process-spawning entry point (`run`) is `noinline` with
//! `@branchHint(.cold)` so ordinary turns that never invoke a subagent do not
//! pull subprocess machinery into hot code paths.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const max_nesting_depth: u8 = 2;
pub const default_max_turns: u32 = 8;
pub const max_allowed_turns: u32 = 32;
pub const default_timeout_ms: u32 = 60_000;
pub const max_output_bytes: usize = 32 * 1024;
pub const depth_env_var = "MICROAGENT_SUBAGENT_DEPTH";

const truncation_suffix = "\n[truncated]";
const stderr_separator = "\n[stderr]\n";

const wait_poll_interval: Io.Clock.Duration = .{
    .raw = .{ .nanoseconds = 5 * std.time.ns_per_ms },
    .clock = .awake,
};

/// Parses the optional `MICROAGENT_SUBAGENT_DEPTH` environment variable.
/// `null` or empty string maps to depth `0`. Any non-numeric value, overflow,
/// or depth `>= max_nesting_depth` is rejected with
/// `error.MaxSubagentDepthExceeded` to prevent recursive fork bombs.
pub fn parseDepth(raw: ?[]const u8) error{MaxSubagentDepthExceeded}!u8 {
    const s = raw orelse return 0;
    if (s.len == 0) return 0;
    var depth: u16 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return error.MaxSubagentDepthExceeded;
        depth = depth * 10 + (c - '0');
        if (depth >= max_nesting_depth) return error.MaxSubagentDepthExceeded;
    }
    return @intCast(depth);
}

/// Formats a subagent's captured `stdout` (and `stderr` on non-zero exit) into
/// a newly allocated buffer bounded to at most `cap` bytes.
///
/// Trims leading and trailing ASCII whitespace from each stream. When the
/// formatted output exceeds `cap`, truncates on a UTF-8 codepoint boundary and
/// appends `\n[truncated]` (fitting within `cap`).
pub fn formatSubagentResult(
    allocator: std.mem.Allocator,
    exit_code: u8,
    stdout: []const u8,
    stderr: []const u8,
    cap: usize,
) std.mem.Allocator.Error![]u8 {
    if (cap == 0) return allocator.alloc(u8, 0);

    const out = std.mem.trim(u8, stdout, &std.ascii.whitespace);

    if (exit_code == 0) {
        if (out.len <= cap) {
            return allocator.dupe(u8, out);
        }
        if (cap <= truncation_suffix.len) {
            return allocator.dupe(u8, utf8Prefix(out, cap));
        }
        const prefix = utf8Prefix(out, cap - truncation_suffix.len);
        const buf = try allocator.alloc(u8, prefix.len + truncation_suffix.len);
        @memcpy(buf[0..prefix.len], prefix);
        @memcpy(buf[prefix.len..], truncation_suffix);
        return buf;
    }

    const err_out = std.mem.trim(u8, stderr, &std.ascii.whitespace);

    var header_buf: [16]u8 = undefined;
    const header = formatExitHeader(&header_buf, exit_code);

    // Assemble logical parts:
    //   header
    //   (optional "\n" + out)
    //   (optional "\n[stderr]\n" + err_out)
    var parts_buf: [5][]const u8 = undefined;
    var parts_len: usize = 0;
    parts_buf[parts_len] = header;
    parts_len += 1;

    if (out.len > 0) {
        parts_buf[parts_len] = "\n";
        parts_len += 1;
        parts_buf[parts_len] = out;
        parts_len += 1;
    }
    if (err_out.len > 0) {
        parts_buf[parts_len] = stderr_separator;
        parts_len += 1;
        parts_buf[parts_len] = err_out;
        parts_len += 1;
    }
    const parts = parts_buf[0..parts_len];

    var total: usize = 0;
    for (parts) |p| total +|= p.len;

    if (total <= cap) {
        const buf = try allocator.alloc(u8, total);
        var pos: usize = 0;
        for (parts) |p| {
            @memcpy(buf[pos..][0..p.len], p);
            pos += p.len;
        }
        return buf;
    }

    const use_suffix = cap > truncation_suffix.len;
    const body_cap = if (use_suffix) cap - truncation_suffix.len else cap;

    // First pass: compute exact UTF-8-safe length across parts up to body_cap
    // so we allocate the exact final slice size in a single allocation.
    var body_len: usize = 0;
    for (parts) |p| {
        const remaining = body_cap - body_len;
        if (remaining == 0) break;
        if (p.len <= remaining) {
            body_len += p.len;
        } else {
            body_len += utf8Prefix(p, remaining).len;
            break;
        }
    }

    const suffix_len: usize = if (use_suffix) truncation_suffix.len else 0;
    const buf = try allocator.alloc(u8, body_len + suffix_len);
    var pos: usize = 0;
    for (parts) |p| {
        const remaining = body_len - pos;
        if (remaining == 0) break;
        const take = @min(p.len, remaining);
        @memcpy(buf[pos..][0..take], p[0..take]);
        pos += take;
    }
    if (use_suffix) {
        @memcpy(buf[pos..], truncation_suffix);
    }
    return buf;
}

/// Spawns a scoped self-exec subagent process (`exe_path --max-turns <N> -- <prompt>`)
/// in an isolated process group, enforces `timeout_ms` (killing the process
/// group on expiry), captures up to `max_output_bytes + 1` bytes of stdout and
/// stderr, and returns the formatted result.
pub noinline fn run(
    io: std.Io,
    allocator: std.mem.Allocator,
    exe_path: []const u8,
    prompt: []const u8,
    max_turns: u32,
    timeout_ms: u32,
    current_depth: u8,
    base_env: *const std.process.Environ.Map,
) ![]u8 {
    @branchHint(.cold);

    if (std.mem.trim(u8, prompt, &std.ascii.whitespace).len == 0) return error.EmptyPrompt;
    if (current_depth >= max_nesting_depth) return error.MaxSubagentDepthExceeded;
    if (exe_path.len == 0 or
        std.mem.indexOfScalar(u8, exe_path, 0) != null or
        std.mem.indexOfScalar(u8, prompt, 0) != null)
    {
        return error.InvalidArguments;
    }

    const clamped_turns = std.math.clamp(max_turns, 1, max_allowed_turns);
    var turns_buf: [16]u8 = undefined;
    const turns_str = try std.fmt.bufPrint(&turns_buf, "{d}", .{clamped_turns});

    var depth_buf: [4]u8 = undefined;
    const next_depth_str = formatU8(&depth_buf, current_depth + 1);

    var env = try base_env.clone(allocator);
    defer env.deinit();
    try env.put(depth_env_var, next_depth_str);

    var child = try std.process.spawn(io, .{
        .argv = &.{ exe_path, "--max-turns", turns_str, "--", prompt },
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .environ_map = &env,
    });

    const pgid: std.posix.pid_t = @intCast(child.id.?);
    defer {
        signalGroup(pgid);
        child.kill(io);
    }

    const files = [2]Io.File{ child.stdout.?, child.stderr.? };
    var bufs: [2][4096]u8 = undefined;
    var vecs: [2][1][]u8 = undefined;
    var stdout_list: std.ArrayList(u8) = .empty;
    defer stdout_list.deinit(allocator);
    var stderr_list: std.ArrayList(u8) = .empty;
    defer stderr_list.deinit(allocator);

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

    const effective_timeout_ms: u64 = if (timeout_ms == 0) default_timeout_ms else timeout_ms;
    const timeout: Io.Timeout = .{
        .duration = .{
            .raw = .{ .nanoseconds = effective_timeout_ms *| std.time.ns_per_ms },
            .clock = .awake,
        },
    };
    const deadline = timeout.toDeadline(io);

    const capture_limit = max_output_bytes + 1;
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
            if (n > 0) {
                const dst = if (i == 0) &stdout_list else &stderr_list;
                if (dst.items.len < capture_limit) {
                    const take = @min(n, capture_limit - dst.items.len);
                    try dst.appendSlice(allocator, bufs[i][0..take]);
                }
            }
            vecs[i] = .{&bufs[i]};
            batch.addAt(i, .{ .file_read_streaming = .{
                .file = files[i],
                .data = &vecs[i],
            } });
        }
    }

    if (timed_out) return error.Timeout;

    const term = try waitBounded(io, &child, pgid, deadline);
    const exit_code: u8 = switch (term) {
        .exited => |code| code,
        .signal => |sig| @as(u8, 128) +| @as(u8, @truncate(@backingInt(sig))),
        .stopped, .unknown => 1,
    };

    return formatSubagentResult(allocator, exit_code, stdout_list.items, stderr_list.items, max_output_bytes);
}

/// Returns the longest prefix of `s` with length `<= max` that does not split a
/// multi-byte UTF-8 codepoint.
fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and (s[end] & 0xc0) == 0x80) {
        end -= 1;
    }
    return s[0..end];
}

fn formatU8(buf: []u8, val: u8) []const u8 {
    if (val >= 100) {
        buf[0] = '0' + (val / 100);
        buf[1] = '0' + ((val / 10) % 10);
        buf[2] = '0' + (val % 10);
        return buf[0..3];
    } else if (val >= 10) {
        buf[0] = '0' + (val / 10);
        buf[1] = '0' + (val % 10);
        return buf[0..2];
    } else {
        buf[0] = '0' + val;
        return buf[0..1];
    }
}

fn formatExitHeader(buf: *[16]u8, code: u8) []const u8 {
    const prefix = "[exit ";
    @memcpy(buf[0..prefix.len], prefix);
    const digits = formatU8(buf[prefix.len..], code);
    buf[prefix.len + digits.len] = ']';
    return buf[0 .. prefix.len + digits.len + 1];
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

test "parseDepth accepts null, empty, 0, 1 and rejects >= max_nesting_depth or invalid" {
    try std.testing.expectEqual(@as(u8, 0), try parseDepth(null));
    try std.testing.expectEqual(@as(u8, 0), try parseDepth(""));
    try std.testing.expectEqual(@as(u8, 0), try parseDepth("0"));
    try std.testing.expectEqual(@as(u8, 1), try parseDepth("1"));

    try std.testing.expectError(error.MaxSubagentDepthExceeded, parseDepth("2"));
    try std.testing.expectError(error.MaxSubagentDepthExceeded, parseDepth("3"));
    try std.testing.expectError(error.MaxSubagentDepthExceeded, parseDepth("999"));
    try std.testing.expectError(error.MaxSubagentDepthExceeded, parseDepth("-1"));
    try std.testing.expectError(error.MaxSubagentDepthExceeded, parseDepth("abc"));
    try std.testing.expectError(error.MaxSubagentDepthExceeded, parseDepth("1a"));
    try std.testing.expectError(error.MaxSubagentDepthExceeded, parseDepth(" 1"));
}

test "formatSubagentResult trims whitespace on success" {
    const allocator = std.testing.allocator;
    const res = try formatSubagentResult(allocator, 0, "  \n\thello world\r\n  ", "ignored stderr", 1024);
    defer allocator.free(res);
    try std.testing.expectEqualStrings("hello world", res);
}

test "formatSubagentResult includes exit code and stderr on failure" {
    const allocator = std.testing.allocator;

    const both = try formatSubagentResult(allocator, 1, "  partial output\n", "  boom!\n", 1024);
    defer allocator.free(both);
    try std.testing.expectEqualStrings("[exit 1]\npartial output\n[stderr]\nboom!", both);

    const err_only = try formatSubagentResult(allocator, 127, "   ", "\tnot found\n", 1024);
    defer allocator.free(err_only);
    try std.testing.expectEqualStrings("[exit 127]\n[stderr]\nnot found", err_only);

    const code_only = try formatSubagentResult(allocator, 2, "", "", 1024);
    defer allocator.free(code_only);
    try std.testing.expectEqualStrings("[exit 2]", code_only);
}

test "formatSubagentResult truncates with suffix and respects UTF-8 boundaries" {
    const allocator = std.testing.allocator;

    // ASCII truncation
    const ascii = try formatSubagentResult(allocator, 0, "0123456789abcdefghij", "", 16);
    defer allocator.free(ascii);
    try std.testing.expect(ascii.len <= 16);
    try std.testing.expectEqualStrings("0123\n[truncated]", ascii);

    // UTF-8 4-byte emoji boundary: "ab" (2) + "😀" (4) + "cd" (2) = 8 bytes.
    // With cap = 16, body_cap = 16 - 12 = 4, which lands inside "😀" (bytes 2..6).
    // Must back up to byte 2 ("ab") so the emoji is not split.
    const utf8_in = "ab\xf0\x9f\x98\x80cd0123456789";
    const utf8_res = try formatSubagentResult(allocator, 0, utf8_in, "", 16);
    defer allocator.free(utf8_res);
    try std.testing.expect(utf8_res.len <= 16);
    try std.testing.expect(std.unicode.utf8ValidateSlice(utf8_res));
    try std.testing.expectEqualStrings("ab\n[truncated]", utf8_res);

    // Non-zero exit truncation also stays <= cap and valid UTF-8.
    const fail_res = try formatSubagentResult(allocator, 1, "ok", "xx\xf0\x9f\x98\x80yyyyyyyyyyyy", 36);
    defer allocator.free(fail_res);
    try std.testing.expect(fail_res.len <= 36);
    try std.testing.expect(std.unicode.utf8ValidateSlice(fail_res));
    try std.testing.expect(std.mem.endsWith(u8, fail_res, truncation_suffix));

    // Tiny cap <= truncation_suffix.len never exceeds cap.
    const tiny = try formatSubagentResult(allocator, 0, "a\xf0\x9f\x98\x80b", "", 3);
    defer allocator.free(tiny);
    try std.testing.expect(tiny.len <= 3);
    try std.testing.expect(std.unicode.utf8ValidateSlice(tiny));
    try std.testing.expectEqualStrings("a", tiny);
}

test "run rejects empty prompt and max nesting depth" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();

    try std.testing.expectError(error.EmptyPrompt, run(io, allocator, "/bin/echo", "", 4, 5_000, 0, &env));
    try std.testing.expectError(error.EmptyPrompt, run(io, allocator, "/bin/echo", "   \n\t ", 4, 5_000, 0, &env));
    try std.testing.expectError(error.MaxSubagentDepthExceeded, run(io, allocator, "/bin/echo", "hi", 4, 5_000, max_nesting_depth, &env));
}

test "run spawns executable, clamps max_turns, propagates depth env, and captures output" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    // Verify argv layout and clamping of max_turns via /bin/echo.
    const echoed = try run(io, allocator, "/bin/echo", "hello subagent", 999, 5_000, 0, &env);
    defer allocator.free(echoed);
    try std.testing.expectEqualStrings("--max-turns 32 -- hello subagent", echoed);

    // Base env must not be mutated.
    try std.testing.expect(env.get(depth_env_var) == null);

    // Verify depth propagation and clamping of 0 -> 1 using a temporary script.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "mock_agent.sh",
        .data = "#!/bin/sh\nprintf 'depth=%s args=%s|%s|%s|%s' \"$MICROAGENT_SUBAGENT_DEPTH\" \"$1\" \"$2\" \"$3\" \"$4\"\n",
    });
    {
        const f = try tmp.dir.openFile(io, "mock_agent.sh", .{});
        defer f.close(io);
        try f.setPermissions(io, Io.File.Permissions.fromMode(0o755));
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const script_path = try std.fs.path.join(allocator, &.{ dir_path, "mock_agent.sh" });
    defer allocator.free(script_path);

    const out = try run(io, allocator, script_path, "check env", 0, 5_000, 1, &env);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("depth=2 args=--max-turns|1|--|check env", out);
}

test "run captures stderr on non-zero exit and enforces timeout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var env: std.process.Environ.Map = .init(allocator);
    defer env.deinit();
    try env.put("PATH", "/bin:/usr/bin");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "fail_agent.sh",
        .data = "#!/bin/sh\nprintf 'out msg'\nprintf 'err msg' >&2\nexit 3\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "slow_agent.sh",
        .data = "#!/bin/sh\nsleep 5\n",
    });
    for ([_][]const u8{ "fail_agent.sh", "slow_agent.sh" }) |name| {
        const f = try tmp.dir.openFile(io, name, .{});
        defer f.close(io);
        try f.setPermissions(io, Io.File.Permissions.fromMode(0o755));
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const fail_path = try std.fs.path.join(allocator, &.{ dir_path, "fail_agent.sh" });
    defer allocator.free(fail_path);
    const fail_out = try run(io, allocator, fail_path, "fail please", 4, 5_000, 0, &env);
    defer allocator.free(fail_out);
    try std.testing.expectEqualStrings("[exit 3]\nout msg\n[stderr]\nerr msg", fail_out);

    const slow_path = try std.fs.path.join(allocator, &.{ dir_path, "slow_agent.sh" });
    defer allocator.free(slow_path);
    try std.testing.expectError(error.Timeout, run(io, allocator, slow_path, "sleep", 4, 150, 0, &env));
}
