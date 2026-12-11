//! CLI Spec 0.3 for this binary: the `schema` document, `-o`/`--output`, and the
//! JSON error envelope. The unflagged pipe contract is the model's text, so
//! `auto` stays text and only an explicit `json` selects the envelope.
//! `schema` itself is always the document.

const std = @import("std");
const builtin = @import("builtin");
const chat = @import("chat.zig");
const net = @import("net.zig");

const version = @import("build_options").version;

/// CPUs this process may run on, for the overlap gates in the threaded
/// tests below: the host count capped by the process affinity mask where
/// the platform exposes one (`taskset`, a cgroup cpuset). `getCpuCount`
/// alone is the host's online count on the BSDs and macOS, so a process
/// pinned to one CPU there read as multi-core and the gates demanded an
/// overlap no single allowed CPU can give -- a failure, not the skip the
/// one-CPU case is owed. Linux (and emscripten) already count the mask,
/// and a platform with no readable mask falls back to the host count.
fn runnableCpus() usize {
    const host = std.Thread.getCpuCount() catch return 1;
    if (builtin.os.tag == .linux) return host;
    const set = std.posix.sched_getaffinity(0) catch return host;
    const allowed = std.posix.CPU_COUNT(set);
    if (allowed == 0) return host;
    return @min(allowed, host);
}

/// This build's optimization mode, spelled as `zig build -Doptimize=` takes
/// it. A timing, benchmark or profile figure is only comparable in the mode
/// it was taken in, so the version line names it: a figure a gate or record
/// takes without its mode beside it reads as the shipped mode's whatever
/// mode produced it.
pub const build_mode: []const u8 = switch (builtin.mode) {
    .debug => "Debug",
    .small => "ReleaseSmall",
    .safe => "ReleaseSafe",
    .fast => "ReleaseFast",
};

/// The version line, ending in a newline: name, version and build mode.
pub const version_line: []const u8 = "microagent " ++ version ++ " (" ++ build_mode ++ ")\n";

pub const OutputMode = enum { auto, text, json };

/// Explicit `-o json` only. `auto` is text on a pipe because the tool declares
/// `piped: text`.
///
/// An atomic because a run reads it on worker tasks (an ACP prompt runs on
/// the `Io` thread pool while the stdin reader thread also writes its
/// failure line): a plain `bool` would be a data race between the one write
/// in `select` and those reads, and an atomic store in `select` -- which
/// still happens before any task is spawned, so start ordering already
/// publishes it -- makes every read defined rather than merely ordered.
var json_mode: std.atomic.Value(bool) = .init(false);

pub fn jsonMode() bool {
    return json_mode.load(.acquire);
}

pub fn select(mode: OutputMode) void {
    json_mode.store(mode == .json, .release);
}

pub fn parseMode(value: []const u8) ?OutputMode {
    if (std.mem.eql(u8, value, "auto")) return .auto;
    if (std.mem.eql(u8, value, "text")) return .text;
    if (std.mem.eql(u8, value, "json")) return .json;
    return null;
}

pub const schema_usage =
    \\usage: microagent schema [command]
    \\
    \\Print the CLI Spec 0.3 document for this program on stdout and exit 0.
    \\No config, no credentials, and no network. A command path keeps that
    \\command and any command whose path starts with it.
    \\
    \\  -h, --help     this text ("microagent help schema" too)
    \\  -V, --version  version
    \\  -o, --output   accepted; the document is JSON either way
    \\
;

const CommandKind = enum { schema, help, setup, update, acp };

/// The invocable commands. `schema` walks this table, so a command added only
/// in the writer or only here cannot drift from the other.
const commands = [_]struct { name: []const u8, kind: CommandKind }{
    .{ .name = "schema", .kind = .schema },
    .{ .name = "help", .kind = .help },
    .{ .name = "setup", .kind = .setup },
    .{ .name = "update", .kind = .update },
    .{ .name = "upgrade", .kind = .update },
    .{ .name = "acp", .kind = .acp },
};

fn wanted(filter: []const u8, name: []const u8) bool {
    if (filter.len == 0) return true;
    if (std.mem.eql(u8, name, filter)) return true;
    return name.len > filter.len and std.mem.startsWith(u8, name, filter) and name[filter.len] == ' ';
}

fn matchesAny(filter: []const u8) bool {
    if (filter.len == 0) return true;
    for (commands) |command| if (wanted(filter, command.name)) return true;
    return false;
}

const Doc = struct {
    w: *std.Io.Writer,
    pretty: bool,
    first: [12]bool = @splat(true),
    depth: usize = 0,

    fn indent(self: *Doc) !void {
        if (!self.pretty) return;
        try self.w.writeByte('\n');
        // One write for the whole indent rather than one per level. The
        // depth is refused past `first`'s length (12) by `beginObj` and
        // `beginArr` before it can index past it, and twice a depth of 11
        // never exceeds the spaces held here.
        const spaces = "                        ";
        try self.w.writeAll(spaces[0 .. self.depth * 2]);
    }

    fn sep(self: *Doc) !void {
        if (self.first[self.depth]) {
            self.first[self.depth] = false;
        } else {
            try self.w.writeByte(',');
        }
        try self.indent();
    }

    fn beginRoot(self: *Doc) !void {
        try self.w.writeByte('{');
        self.depth = 1;
        self.first[1] = true;
    }

    fn endRoot(self: *Doc) !void {
        const empty = self.first[self.depth];
        self.depth = 0;
        if (self.pretty and !empty) try self.w.writeByte('\n');
        try self.w.writeAll("}\n");
    }

    fn field(self: *Doc, name: []const u8) !void {
        try self.sep();
        try chat.writeJsonString(self.w, name);
        try self.w.writeAll(if (self.pretty) ": " else ":");
    }

    fn fieldStr(self: *Doc, name: []const u8, value: []const u8) !void {
        try self.field(name);
        try chat.writeJsonString(self.w, value);
    }

    fn fieldBool(self: *Doc, name: []const u8, value: bool) !void {
        try self.field(name);
        try self.w.writeAll(if (value) "true" else "false");
    }

    fn fieldInt(self: *Doc, name: []const u8, value: i64) !void {
        try self.field(name);
        try self.w.print("{d}", .{value});
    }

    fn beginObj(self: *Doc) !void {
        // `first` holds one flag per depth and the indent holds twice the
        // deepest depth of spaces; past depth 11 both would index out of
        // bounds. The schema nests four deep, so refusing the twelfth
        // level costs no document this writer emits.
        if (self.depth >= self.first.len - 1) return error.TooDeep;
        try self.w.writeByte('{');
        self.depth += 1;
        self.first[self.depth] = true;
    }

    fn endObj(self: *Doc) !void {
        const empty = self.first[self.depth];
        self.depth -= 1;
        if (self.pretty and !empty) try self.indent();
        try self.w.writeByte('}');
    }

    fn beginArr(self: *Doc) !void {
        if (self.depth >= self.first.len - 1) return error.TooDeep;
        try self.w.writeByte('[');
        self.depth += 1;
        self.first[self.depth] = true;
    }

    fn endArr(self: *Doc) !void {
        const empty = self.first[self.depth];
        self.depth -= 1;
        if (self.pretty and !empty) try self.indent();
        try self.w.writeByte(']');
    }

    fn elemStr(self: *Doc, value: []const u8) !void {
        try self.sep();
        try chat.writeJsonString(self.w, value);
    }

    fn beginElemObj(self: *Doc) !void {
        try self.sep();
        try self.beginObj();
    }
};

fn stdoutPretty(io: std.Io) bool {
    return std.Io.File.stdout().isTty(io) catch false;
}

/// The bytes of the error envelope's own message and hint, before escaping.
/// A message quotes a value the operator wrote -- a config key, a url, a
/// model -- so the cut that keeps the envelope short is a byte count over
/// text that may be any encoding of any character, and it is taken with
/// `chat.clamp` rather than by slicing: a slice at byte 800 of a message whose
/// last character is `日` leaves one byte of a three-byte sequence, and
/// `writeJsonString` writes that byte as U+FFFD, so the message a caller reads
/// names a replacement glyph instead of the value it is reporting. `clamp`
/// backs up to the character before the cut, which is what the rest of this
/// program already does at every other budget.
const max_message_bytes = 800;
const max_hint_bytes = 400;
/// The kind field's own budget, clamped like the other two: every kind this
/// program writes is a short literal (`failure`, `incomplete`, ...), so 32
/// bytes is ample for any of them, and bounding it is what lets the buffer
/// below reserve its worst-case escapes instead of discovering them at
/// write time. A kind past the budget reads back truncated to a whole
/// character at the cut, the same cut `message` and `hint` take.
const max_kind_bytes = 32;

/// The envelope's storage, sized for the worst case of what it holds: every
/// byte of all three fields is a C0 control, and `writeJsonString` writes
/// each of those as a six-byte `\u00XX` escape. A buffer sized for the raw
/// bytes -- or for two of the three fields, as this was when `kind` took
/// the spare bytes the fixed 64 allowed -- makes `writeError` fail its own
/// write and return with nothing on stderr at all, which is a run that
/// exits 2 with no diagnostic.
const error_envelope_bytes = 6 * (max_kind_bytes + max_message_bytes + max_hint_bytes) + 64;

fn writeErrorJson(w: *std.Io.Writer, kind: []const u8, message: []const u8, hint: []const u8) !void {
    try w.writeAll("{\"error\":{\"kind\":");
    try chat.writeJsonString(w, chat.clamp(kind, max_kind_bytes));
    try w.writeAll(",\"message\":");
    try chat.writeJsonString(w, chat.clamp(message, max_message_bytes));
    try w.writeAll(",\"hint\":");
    try chat.writeJsonString(w, chat.clamp(hint, max_hint_bytes));
    try w.writeAll("}}\n");
}

pub fn writeError(io: std.Io, kind: []const u8, message: []const u8, hint: []const u8) void {
    var storage: [error_envelope_bytes]u8 = undefined;
    var w: std.Io.Writer = .fixed(&storage);
    writeErrorJson(&w, kind, message, hint) catch return;
    net.writeErr(io, w.buffered());
}

pub fn writeVersion(io: std.Io) !void {
    var storage: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&storage);
    var doc: Doc = .{ .w = &w, .pretty = stdoutPretty(io) };
    try doc.beginRoot();
    try doc.fieldStr("name", "microagent");
    try doc.fieldStr("version", version);
    try doc.fieldStr("optimize", build_mode);
    try doc.endRoot();
    try net.writeOut(io, w.buffered());
}

pub fn setupJson(arena: std.mem.Allocator, changed: bool, path: []const u8, pretty: bool) ![]u8 {
    // The arguments travel with the call rather than through fields of a
    // function-scoped struct. Such a struct is one per compilation, so a field
    // written by one call and read by its body is one slot every caller
    // shares: two setups writing at once would each print the other's path.
    const Body = struct {
        changed_bit: bool,
        path_text: []const u8,
        fn body(ctx: *const anyopaque, doc: *Doc) !void {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            try doc.beginRoot();
            try doc.fieldBool("changed", self.changed_bit);
            try doc.fieldStr("path", self.path_text);
            try doc.endRoot();
        }
    };
    const body: Body = .{ .changed_bit = changed, .path_text = path };
    // Reserved once from the path length: the ladder this writer otherwise
    // walks doubles a few-hundred-byte line a handful of times per call.
    var aw = std.Io.Writer.Allocating.initCapacity(arena, path.len +| 64) catch std.Io.Writer.Allocating.init(arena);
    var doc: Doc = .{ .w = &aw.writer, .pretty = pretty };
    try Body.body(&body, &doc);
    return aw.written();
}

pub fn writeSetup(io: std.Io, arena: std.mem.Allocator, changed: bool, path: []const u8) !void {
    try net.writeOut(io, try setupJson(arena, changed, path, stdoutPretty(io)));
}

pub const UpdateStatus = struct {
    tag: []const u8,
    page: []const u8,
    running: []const u8,
    relation: []const u8,
    current: bool,
    changed: bool,
    path: ?[]const u8,
};

fn updateStatusJson(arena: std.mem.Allocator, status: UpdateStatus, pretty: bool) ![]u8 {
    // The status travels with the call, for the same reason `setupJson` keeps
    // its arguments off a function-scoped struct: a field of one is a single
    // slot shared by every caller, and two status lines writing at once would
    // each report the other's tag.
    const Body = struct {
        held: UpdateStatus,
        fn body(ctx: *const anyopaque, doc: *Doc) !void {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            try doc.beginRoot();
            try doc.fieldStr("tag", self.held.tag);
            try doc.fieldStr("page", self.held.page);
            try doc.fieldStr("running", self.held.running);
            try doc.fieldStr("relation", self.held.relation);
            try doc.fieldBool("current", self.held.current);
            try doc.fieldBool("changed", self.held.changed);
            if (self.held.path) |path| try doc.fieldStr("path", path) else try doc.field("path");
            if (self.held.path == null) try doc.w.writeAll("null");
            try doc.endRoot();
        }
    };
    const body: Body = .{ .held = status };
    var aw = std.Io.Writer.Allocating.initCapacity(arena, status.tag.len +| status.page.len +| status.running.len +| status.relation.len +| (status.path orelse @as([]const u8, "")).len +| 128) catch std.Io.Writer.Allocating.init(arena);
    var doc: Doc = .{ .w = &aw.writer, .pretty = pretty };
    try Body.body(&body, &doc);
    return aw.written();
}

pub fn writeUpdateStatus(io: std.Io, arena: std.mem.Allocator, status: UpdateStatus) !void {
    try net.writeOut(io, try updateStatusJson(arena, status, stdoutPretty(io)));
}

test "concurrent status lines each carry the call that wrote them" {
    const io = std.testing.io;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    var locked: chat.LockedArena = .{ .io = io, .inner = state.allocator() };
    const arena = locked.allocator();
    var setup_out: ?[]u8 = null;
    var status_out: ?[]u8 = null;
    var gate: std.Io.Event = .unset;
    const Pair = struct {
        fn setup(io_: std.Io, gate_: *std.Io.Event, allocator: std.mem.Allocator, out: *?[]u8) void {
            gate_.wait(io_) catch return;
            out.* = setupJson(allocator, true, "/tmp/one", false) catch null;
        }
        fn status(io_: std.Io, gate_: *std.Io.Event, allocator: std.mem.Allocator, out: *?[]u8) void {
            gate_.wait(io_) catch return;
            out.* = updateStatusJson(allocator, .{
                .tag = "v9",
                .page = "https://example.test/v9",
                .running = "v1",
                .relation = "behind",
                .current = false,
                .changed = true,
                .path = "/bin/microagent",
            }, false) catch null;
        }
    };
    var tasks: std.Io.Group = .init;
    defer tasks.cancel(io);
    try tasks.concurrent(io, Pair.setup, .{ io, &gate, arena, &setup_out });
    try tasks.concurrent(io, Pair.status, .{ io, &gate, arena, &status_out });
    gate.set(io);
    try tasks.await(io);
    const setup_line = setup_out orelse return error.TestUnexpectedResult;
    const status_line = status_out orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, setup_line, "\"path\":\"/tmp/one\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, setup_line, "v9") == null);
    try std.testing.expect(std.mem.indexOf(u8, status_line, "\"tag\":\"v9\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, status_line, "/tmp/one") == null);
}

// `setupJson` and `updateStatusJson` each keep their arguments in a
// call-scoped body (`Body`), because a field of a function-scoped struct is
// one slot every caller shares and two calls writing at once would each
// print the other's arguments. The test above runs one call of each kind at
// once, which catches that only if the two bodies read different fields;
// two calls of the same function at once read the same fields, so a shared
// slot would land one call's line in the other's output whole. This runs
// both kinds twice, and compares every threaded line byte for byte with the
// same call made inline on this thread, so a threaded result that differs
// from the one-thread result -- each call printing the other's path, say --
// fails however the sharing happens.
test "concurrent status lines equal the inline lines, call for call" {
    const io = std.testing.io;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    var locked: chat.LockedArena = .{ .io = io, .inner = state.allocator() };
    const arena = locked.allocator();
    const one_status = UpdateStatus{
        .tag = "v9",
        .page = "https://example.test/v9",
        .running = "v1",
        .relation = "behind",
        .current = false,
        .changed = true,
        .path = "/bin/microagent",
    };
    const two_status = UpdateStatus{
        .tag = "v10",
        .page = "https://example.test/v10",
        .running = "v2",
        .relation = "older",
        .current = true,
        .changed = false,
        .path = null,
    };
    // The one-thread bytes each concurrent call has to match, made inline
    // before any task is spawned.
    const inline_setup_one = try setupJson(arena, true, "/tmp/one", false);
    const inline_setup_two = try setupJson(arena, false, "/tmp/two", false);
    const inline_status_one = try updateStatusJson(arena, one_status, false);
    const inline_status_two = try updateStatusJson(arena, two_status, false);
    var setup_out_one: ?[]u8 = null;
    var setup_out_two: ?[]u8 = null;
    var status_out_one: ?[]u8 = null;
    var status_out_two: ?[]u8 = null;
    var gate: std.Io.Event = .unset;
    const Calls = struct {
        fn setup(io_: std.Io, gate_: *std.Io.Event, allocator: std.mem.Allocator, changed: bool, path: []const u8, out: *?[]u8) void {
            gate_.wait(io_) catch return;
            out.* = setupJson(allocator, changed, path, false) catch null;
        }
        fn status(io_: std.Io, gate_: *std.Io.Event, allocator: std.mem.Allocator, held: UpdateStatus, out: *?[]u8) void {
            gate_.wait(io_) catch return;
            out.* = updateStatusJson(allocator, held, false) catch null;
        }
    };
    var tasks: std.Io.Group = .init;
    defer tasks.cancel(io);
    try tasks.concurrent(io, Calls.setup, .{ io, &gate, arena, true, "/tmp/one", &setup_out_one });
    try tasks.concurrent(io, Calls.setup, .{ io, &gate, arena, false, "/tmp/two", &setup_out_two });
    try tasks.concurrent(io, Calls.status, .{ io, &gate, arena, one_status, &status_out_one });
    try tasks.concurrent(io, Calls.status, .{ io, &gate, arena, two_status, &status_out_two });
    gate.set(io);
    try tasks.await(io);
    const setup_one = setup_out_one orelse return error.TestUnexpectedResult;
    const setup_two = setup_out_two orelse return error.TestUnexpectedResult;
    const status_one = status_out_one orelse return error.TestUnexpectedResult;
    const status_two = status_out_two orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, inline_setup_one, setup_one);
    try std.testing.expectEqualSlices(u8, inline_setup_two, setup_two);
    try std.testing.expectEqualSlices(u8, inline_status_one, status_one);
    try std.testing.expectEqualSlices(u8, inline_status_two, status_two);
    // Not two copies of one call's line: the four inline references differ,
    // so the equalities above cannot pass on a single shared result.
    try std.testing.expect(!std.mem.eql(u8, inline_setup_one, inline_setup_two));
    try std.testing.expect(!std.mem.eql(u8, inline_status_one, inline_status_two));
}

// The test above compares threaded bytes with inline bytes, but on
// `std.testing.io` -- which has no threads, so `Group.concurrent` runs each
// job inline on this thread and the gate cannot force a second thread --
// that comparison proves only that one call of each kind agrees with
// itself. This repeats it over `Io.Threaded`, with the pretty spelling the
// tty path prints (the compact tests above never exercise `indent` or the
// pretty `first`/`depth` walk), pre-filling every destination with noise so
// an unwritten or short result shows, and counting overlap: each job
// raises the in-flight count and records the high-water mark before the
// barrier. A single-core host is skipped, because it cannot overlap; a
// multi-core host whose jobs never overlap fails, because a one-thread
// fallback on a host with cores is a threaded proof that compared one
// thread with itself and passed -- the same refusal the batch test below
// already makes.
// Equality is byte-for-byte, the contract `writeSetup`/`writeUpdateStatus`
// already keep on a pipe.
test "threaded pretty status lines equal the inline lines, with overlap proven" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cpu_count = runnableCpus();
    if (cpu_count < 2) {
        std.debug.print("\nskipped: one CPU, so no threaded overlap to prove here\n", .{});
        return error.SkipZigTest;
    }
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    // The concurrent calls below grow this arena from worker threads, so
    // they take the mutex-wrapped allocator the compact tests above use:
    // the bare arena's unsynchronized concurrent growth is the race
    // `LockedArena` exists to refuse, and pre-growing the nodes inline
    // only narrows that window to allocations past the inline bytes.
    var locked: chat.LockedArena = .{ .io = io, .inner = state.allocator() };
    const arena = locked.allocator();
    const one_status = UpdateStatus{
        .tag = "v9",
        .page = "https://example.test/v9",
        .running = "v1",
        .relation = "behind",
        .current = false,
        .changed = true,
        .path = "/bin/microagent",
    };
    const two_status = UpdateStatus{
        .tag = "v10",
        .page = "https://example.test/v10",
        .running = "v2",
        .relation = "older",
        .current = true,
        .changed = false,
        .path = null,
    };
    const inline_setup_one = try setupJson(arena, true, "/tmp/one", true);
    const inline_setup_two = try setupJson(arena, false, "/tmp/two", true);
    const inline_status_one = try updateStatusJson(arena, one_status, true);
    const inline_status_two = try updateStatusJson(arena, two_status, true);
    try std.testing.expect(std.mem.indexOfScalar(u8, inline_setup_one, '\n') != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, inline_status_one, '\n') != null);
    // Noise-filled destinations: a job that wrote nothing, or wrote to the
    // wrong slot, leaves 0xaa where the inline bytes belong.
    const noise = try arena.dupe(u8, inline_setup_one);
    @memset(noise, 0xaa);
    var setup_one_slot: ?[]u8 = noise;
    var setup_two_slot: ?[]u8 = noise;
    var status_one_slot: ?[]u8 = noise;
    var status_two_slot: ?[]u8 = noise;
    var gate: std.Io.Event = .unset;
    var in_flight: std.atomic.Value(u32) = .init(0);
    var max_in_flight: std.atomic.Value(u32) = .init(0);
    const Calls = struct {
        // Record this job in flight, then hold it until a second job is
        // also in flight (or a short bound passes). Recording and exiting
        // at once measures only whether two spawns happened to overlap:
        // the gate opens before any worker starts, so the first job can
        // finish its whole body before the second worker is even spawned,
        // and the test skips on every multi-CPU host instead of proving
        // the threaded bytes. Holding here makes the overlap the spawn
        // order cannot: on a one-worker pool the bound expires, the
        // high-water mark stays 1, and the caller fails as below.
        fn enter(io_: std.Io, active: *std.atomic.Value(u32), high: *std.atomic.Value(u32)) void {
            const now = active.fetchAdd(1, .acq_rel) + 1;
            // `fetchMax` records the true high-water mark: the CAS loop it
            // replaced broke out on a failed compare-exchange, so two jobs
            // racing to record the same `now` left the mark at the loser's
            // stale value and under-reported overlap the jobs had in fact
            // reached -- a flake here, not a proof.
            _ = high.fetchMax(now, .acq_rel);
            var waited_ns: i64 = 0;
            while (active.load(.acquire) < 2 and waited_ns < 250 * std.time.ns_per_ms) {
                io_.sleep(.{ .nanoseconds = std.time.ns_per_ms }, .awake) catch return;
                waited_ns += std.time.ns_per_ms;
            }
        }
        fn setup(io_: std.Io, gate_: *std.Io.Event, active: *std.atomic.Value(u32), high: *std.atomic.Value(u32), allocator: std.mem.Allocator, changed: bool, path: []const u8, out: *?[]u8) void {
            gate_.wait(io_) catch return;
            enter(io_, active, high);
            out.* = setupJson(allocator, changed, path, true) catch null;
            _ = active.fetchSub(1, .acq_rel);
        }
        fn status(io_: std.Io, gate_: *std.Io.Event, active: *std.atomic.Value(u32), high: *std.atomic.Value(u32), allocator: std.mem.Allocator, held: UpdateStatus, out: *?[]u8) void {
            gate_.wait(io_) catch return;
            enter(io_, active, high);
            out.* = updateStatusJson(allocator, held, true) catch null;
            _ = active.fetchSub(1, .acq_rel);
        }
    };
    var tasks: std.Io.Group = .init;
    defer tasks.cancel(io);
    try tasks.concurrent(io, Calls.setup, .{ io, &gate, &in_flight, &max_in_flight, arena, true, "/tmp/one", &setup_one_slot });
    try tasks.concurrent(io, Calls.setup, .{ io, &gate, &in_flight, &max_in_flight, arena, false, "/tmp/two", &setup_two_slot });
    try tasks.concurrent(io, Calls.status, .{ io, &gate, &in_flight, &max_in_flight, arena, one_status, &status_one_slot });
    try tasks.concurrent(io, Calls.status, .{ io, &gate, &in_flight, &max_in_flight, arena, two_status, &status_two_slot });
    gate.set(io);
    try tasks.await(io);
    // The overlap proof the compact test cannot give: without two jobs in
    // flight at once this compared one thread with itself. Fail rather
    // than skip: the CPU count above already refused a one-CPU host, so
    // reaching here with no overlap means the threaded form never ran
    // threaded, and a skip here (counted as a pass) would let the pretty
    // path keep a green verdict on a host where it was never exercised
    // concurrently -- the refusal the batch test below already makes.
    try std.testing.expect(max_in_flight.load(.acquire) >= 2);
    try std.testing.expectEqualSlices(u8, inline_setup_one, setup_one_slot.?);
    try std.testing.expectEqualSlices(u8, inline_setup_two, setup_two_slot.?);
    try std.testing.expectEqualSlices(u8, inline_status_one, status_one_slot.?);
    try std.testing.expectEqualSlices(u8, inline_status_two, status_two_slot.?);
    try std.testing.expect(!std.mem.eql(u8, inline_setup_one, inline_setup_two));
    try std.testing.expect(!std.mem.eql(u8, inline_status_one, inline_status_two));
}

// Every job exactly once over `Io.Threaded`, at odd and short batch sizes
// (fewer jobs than threads, one job, many jobs). A hand-rolled band count
// or a pool that miscounts its jobs runs one twice and another never; the
// per-job counter catches both, and the byte compare against the inline
// reference -- destinations pre-filled with noise -- catches a slot no job
// wrote or a write past its slot, over odd sizes and fewer rows than bands.
// Each job holds itself in flight until a second job joins it (bounded),
// and the high-water mark is asserted: without that, every assertion here
// also passes if the pool silently fell back to one thread, comparing the
// one-thread code with itself -- the failure the pretty test above guards
// by skipping when no two jobs overlapped. Here the batch of 17 must show
// overlap or the test fails, not skips: `runnableCpus` above already
// refused a process allowed one CPU, so reaching the batch with no overlap
// means the threaded form did not run threaded.
test "every threaded job runs exactly once, at odd and short batch sizes" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cpu_count = runnableCpus();
    if (cpu_count < 2) {
        std.debug.print("\nskipped: one CPU, so the threaded jobs have no second thread to run on here\n", .{});
        return error.SkipZigTest;
    }
    const gpa = std.testing.allocator;
    const Job = struct {
        fn run(io_: std.Io, marker: u8, runs_: *std.atomic.Value(u32), active: *std.atomic.Value(u32), high: *std.atomic.Value(u32), hold: bool, out: *[64]u8) void {
            _ = runs_.fetchAdd(1, .acq_rel);
            const now = active.fetchAdd(1, .acq_rel) + 1;
            _ = high.fetchMax(now, .acq_rel);
            if (hold) {
                var waited_ns: i64 = 0;
                while (active.load(.acquire) < 2 and waited_ns < 250 * std.time.ns_per_ms) {
                    io_.sleep(.{ .nanoseconds = std.time.ns_per_ms }, .awake) catch break;
                    waited_ns += std.time.ns_per_ms;
                }
            }
            for (out, 0..) |*byte, at| byte.* = marker +% @as(u8, @intCast(at % 251));
            _ = active.fetchSub(1, .acq_rel);
        }
    };
    for ([_]usize{ 1, 2, 5, 17 }) |count| {
        const runs = try gpa.alloc(std.atomic.Value(u32), count);
        defer gpa.free(runs);
        for (runs) |*counter| counter.* = .init(0);
        var active: std.atomic.Value(u32) = .init(0);
        var high: std.atomic.Value(u32) = .init(0);
        const threaded_out = try gpa.alloc([64]u8, count);
        defer gpa.free(threaded_out);
        for (threaded_out) |*slot| @memset(slot, 0xaa);
        var group: std.Io.Group = .init;
        defer group.cancel(io);
        for (threaded_out, runs, 0..) |*slot, *counter, index| {
            try group.concurrent(io, Job.run, .{ io, @as(u8, @intCast(index + 1)), counter, &active, &high, count > 1, slot });
        }
        try group.await(io);
        for (runs) |*counter| try std.testing.expectEqual(@as(u32, 1), counter.load(.acquire));
        if (count > 1) try std.testing.expect(high.load(.acquire) >= 2);
        const inline_out = try gpa.alloc([64]u8, count);
        defer gpa.free(inline_out);
        for (inline_out) |*slot| @memset(slot, 0xaa);
        const inline_runs = try gpa.alloc(std.atomic.Value(u32), count);
        defer gpa.free(inline_runs);
        for (inline_runs) |*counter| counter.* = .init(0);
        for (inline_out, inline_runs, 0..) |*slot, *counter, index| {
            Job.run(io, @as(u8, @intCast(index + 1)), counter, &active, &high, false, slot);
        }
        for (inline_runs) |*counter| try std.testing.expectEqual(@as(u32, 1), counter.load(.acquire));
        for (threaded_out, inline_out) |*got_slot, *want_slot| try std.testing.expectEqualSlices(u8, want_slot, got_slot);
    }
}

// `matchesAny` decides `error.NoMatch` before `schemaJson` writes a byte, so
// a wrong answer is a document for a command that does not exist or a refusal
// of one that does. The prefix form needs the space after the filter: "up"
// must not match "update", and a longer filter matches no shorter command.
test "a schema filter matches a command whole or as a path prefix, not inside a name" {
    try std.testing.expect(matchesAny(""));
    try std.testing.expect(matchesAny("update"));
    try std.testing.expect(matchesAny("upgrade"));
    try std.testing.expect(!matchesAny("update --check"));
    try std.testing.expect(matchesAny("acp"));
    try std.testing.expect(!matchesAny("up"));
    try std.testing.expect(!matchesAny("updates"));
    try std.testing.expect(!matchesAny("schema2"));
    try std.testing.expect(!matchesAny("nope"));
    for (commands) |command| try std.testing.expect(matchesAny(command.name));
}

pub fn schemaJson(arena: std.mem.Allocator, filter: []const u8, pretty: bool) ![]u8 {
    // No `matchesAny` pre-scan: `writeDocument` re-tests `wanted` for every
    // command as it writes, so a separate scan here classified the same
    // six names twice before a byte landed. The refusal for a filter that
    // keeps nothing moves below, after the document is built: it is then
    // the absence of every command, read off the count the writer kept,
    // with the same `error.NoMatch` and no partial document handed back.
    // Reserved near the document's whole size (7.4 KiB compact measured on
    // this document, less for a filtered one) so the writer does not walk
    // the doubling ladder copying the prefix a dozen times; a filtered
    // call over-reserves arena bytes it never writes, bounded by this size.
    var aw = std.Io.Writer.Allocating.initCapacity(arena, 8192) catch std.Io.Writer.Allocating.init(arena);
    var doc: Doc = .{ .w = &aw.writer, .pretty = pretty };
    if (!try writeDocument(&doc, filter)) return error.NoMatch;
    return aw.written();
}

pub fn writeSchema(io: std.Io, arena: std.mem.Allocator, filter: []const u8) !void {
    const bytes = try schemaJson(arena, filter, stdoutPretty(io));
    try net.writeOut(io, bytes);
}

/// Returns whether any command survived the filter, so `schemaJson` refuses
/// a filter that keeps nothing without scanning the table a second time.
fn writeDocument(doc: *Doc, filter: []const u8) !bool {
    try doc.beginRoot();
    try doc.fieldStr("clispec", "0.3");
    try doc.fieldStr("name", "microagent");
    try doc.fieldStr("version", version);
    try doc.fieldStr("description", "Tiny OpenAI-compatible coding agent. The default invocation is microagent [flags] \"<prompt>\" and is not a named subcommand: a bare word other than help, schema, setup, update, or acp is the task. The default invocation also accepts --prompt-file PATH for up to 32 MiB of UTF-8 text, or --prompt-file - for stdin. That run's stdout is the model's text plus one {\"type\":\"usage\"} line per response, and -o does not re-encode it. A retry is not safe, because the run edits the tree and calls tools, and there is no idempotency key.");
    try doc.field("output");
    try doc.beginObj();
    try doc.fieldStr("tty", "text");
    try doc.fieldStr("piped", "text");
    try doc.endObj();
    try doc.field("global_args");
    try doc.beginArr();
    try writeOutputArg(doc);
    try doc.endArr();
    try doc.field("commands");
    try doc.beginArr();
    var kept_any = false;
    for (commands) |command| {
        if (!wanted(filter, command.name)) continue;
        kept_any = true;
        switch (command.kind) {
            .schema => try writeSchemaCommand(doc),
            .help => try writeHelpCommand(doc),
            .setup => try writeSetupCommand(doc),
            .update => try writeUpdateCommand(doc, command.name),
            .acp => try writeAcpCommand(doc),
        }
    }
    try doc.endArr();
    try doc.field("errors");
    try doc.beginArr();
    try writeErr(doc, "usage", 2, false, "The command line was wrong. Nothing was attempted.");
    try writeErr(doc, "config", 2, false, "The command line parsed, but a configuration value or credential could not be used. The API key comes from --api-key, MICROAGENT_API_KEY, or api_key in the config file, and is never printed.");
    try writeErr(doc, "failure", 1, false, "The command failed. A retry of an agent run is not safe when it already edited the tree or called tools.");
    try writeErr(doc, "conflict", 1, false, "The config changed while setup was running. Review it before running setup again.");
    try writeErr(doc, "incomplete", 3, false, "The run stopped without an answer. Stdout is a prefix of the work.");
    try writeErr(doc, "interrupted", 130, false, "Interrupted (Ctrl+C or kill). The signal handler exits 130 and does not write the envelope.");
    try doc.endArr();
    try doc.endRoot();
    return kept_any;
}

fn writeOutputArg(doc: *Doc) !void {
    try doc.beginElemObj();
    try doc.fieldStr("name", "--output");
    try doc.fieldStr("short", "-o");
    try doc.fieldStr("type", "string");
    try doc.field("enum");
    try doc.beginArr();
    try doc.elemStr("auto");
    try doc.elemStr("text");
    try doc.elemStr("json");
    try doc.endArr();
    try doc.fieldStr("default", "auto");
    try doc.fieldStr("description", "auto and text keep the text a command already prints. json asks --version, setup, and update for one JSON document. Schema always prints JSON. ACP frames and the default run output keep their existing formats. Accepted before the subcommand.");
    try doc.endObj();
}

fn writeErr(doc: *Doc, kind: []const u8, code: i64, retryable: bool, description: []const u8) !void {
    try doc.beginElemObj();
    try doc.fieldStr("kind", kind);
    try doc.fieldInt("exit_code", code);
    try doc.fieldBool("retryable", retryable);
    try doc.fieldStr("description", description);
    try doc.endObj();
}

fn writeKinds(doc: *Doc, kinds: []const []const u8) !void {
    try doc.field("errors");
    try doc.beginArr();
    for (kinds) |kind| try doc.elemStr(kind);
    try doc.endArr();
}

const Field = struct {
    name: []const u8,
    typ: []const u8,
    nullable: bool = false,
    desc: []const u8 = "",
    items: ?[]const u8 = null,
    enum_vals: ?[]const []const u8 = null,
};

fn writeFields(doc: *Doc, fields: []const Field) !void {
    try doc.field("output_fields");
    try doc.beginArr();
    for (fields) |field| {
        try doc.beginElemObj();
        try doc.fieldStr("name", field.name);
        try doc.fieldStr("type", field.typ);
        if (field.nullable) try doc.fieldBool("nullable", true);
        if (field.desc.len != 0) try doc.fieldStr("description", field.desc);
        if (field.enum_vals) |vals| {
            try doc.field("enum");
            try doc.beginArr();
            for (vals) |value| try doc.elemStr(value);
            try doc.endArr();
        }
        if (std.mem.eql(u8, field.typ, "array")) {
            try doc.field("items");
            try doc.beginObj();
            try doc.fieldStr("type", field.items orelse "object");
            try doc.endObj();
        }
        try doc.endObj();
    }
    try doc.endArr();
}

fn writeSchemaCommand(doc: *Doc) !void {
    try doc.beginElemObj();
    try doc.fieldStr("name", "schema");
    try doc.fieldStr("description", "Print this document and exit 0. Reads no config, no credentials, and no network. A command path keeps that command and any command whose path starts with it. -o does not change the document.");
    try doc.fieldStr("effects", "read_only");
    try doc.fieldStr("cardinality", "single");
    try doc.field("args");
    try doc.beginArr();
    try doc.beginElemObj();
    try doc.fieldStr("name", "command");
    try doc.fieldStr("type", "string");
    try doc.fieldStr("description", "Command path to keep. Omitted, every command is listed.");
    try doc.endObj();
    try doc.endArr();
    try writeFields(doc, &.{
        .{ .name = "clispec", .typ = "string" },
        .{ .name = "name", .typ = "string" },
        .{ .name = "version", .typ = "string" },
        .{ .name = "output", .typ = "object", .desc = "tty and piped default formats." },
        .{ .name = "global_args", .typ = "array", .items = "object" },
        .{ .name = "commands", .typ = "array", .items = "object" },
        .{ .name = "errors", .typ = "array", .items = "object" },
    });
    try writeKinds(doc, &.{ "usage", "failure" });
    try doc.endObj();
}

fn writeHelpCommand(doc: *Doc) !void {
    try doc.beginElemObj();
    try doc.fieldStr("name", "help");
    try doc.fieldStr("description", "Print the usage text. With a subcommand name, print that command's usage text. -o json does not change these bytes.");
    try doc.fieldStr("effects", "read_only");
    try doc.fieldStr("output_kind", "opaque");
    try doc.fieldStr("media_type", "text/plain");
    try doc.field("args");
    try doc.beginArr();
    try doc.beginElemObj();
    try doc.fieldStr("name", "command");
    try doc.fieldStr("type", "string");
    try doc.fieldStr("description", "setup, update, schema, or acp. Omitted, the top-level usage text.");
    try doc.endObj();
    try doc.endArr();
    try writeKinds(doc, &.{ "usage", "failure" });
    try doc.endObj();
}

fn writeSetupCommand(doc: *Doc) !void {
    try doc.beginElemObj();
    try doc.fieldStr("name", "setup");
    try doc.fieldStr("description", "Write the config the answers describe. The same answers leave the file unchanged and exit 0. A retry is safe. Reads answers from stdin. Questions are displayed only on a terminal.");
    try doc.fieldStr("effects", "idempotent");
    try doc.fieldStr("cardinality", "single");
    try doc.field("args");
    try doc.beginArr();
    try doc.beginElemObj();
    try doc.fieldStr("name", "--config");
    try doc.fieldStr("type", "path");
    try doc.fieldStr("description", "Config file. Else MICROAGENT_CONFIG, else ~/.microagent/config.toml.");
    try doc.endObj();
    try doc.endArr();
    try writeFields(doc, &.{
        .{ .name = "changed", .typ = "boolean", .desc = "True when setup created or edited the config." },
        .{ .name = "path", .typ = "string" },
    });
    try writeKinds(doc, &.{ "usage", "config", "failure", "conflict", "interrupted" });
    try doc.endObj();
}

fn writeUpdateCommand(doc: *Doc, name: []const u8) !void {
    try doc.beginElemObj();
    try doc.fieldStr("name", name);
    try doc.fieldStr("description", "Install the latest GitHub release when this build is older, and exit 0 when it is already current. --check reports and installs nothing. A retry is safe: the binary is replaced only after the checksum matches, and a current build is left in place.");
    try doc.fieldStr("effects", "idempotent");
    try doc.fieldStr("cardinality", "single");
    try doc.field("args");
    try doc.beginArr();
    try doc.beginElemObj();
    try doc.fieldStr("name", "--check");
    try doc.fieldStr("short", "-c");
    try doc.fieldStr("type", "boolean");
    try doc.fieldStr("description", "Report the latest release and install nothing.");
    try doc.endObj();
    try doc.endArr();
    try writeFields(doc, &.{
        .{ .name = "tag", .typ = "string", .desc = "Latest release tag." },
        .{ .name = "page", .typ = "string", .desc = "Release page URL." },
        .{ .name = "running", .typ = "string", .desc = "This build's version." },
        .{ .name = "relation", .typ = "string", .enum_vals = &.{ "current", "older", "newer", "incomparable" }, .desc = "current: this build is the release. older: a newer release exists. newer: this build is ahead. incomparable: the tag is not a version triple." },
        .{ .name = "current", .typ = "boolean" },
        .{ .name = "changed", .typ = "boolean", .desc = "True only when this run replaced the binary." },
        .{ .name = "path", .typ = "string", .nullable = true, .desc = "Installed path, or null when nothing was replaced." },
    });
    try writeKinds(doc, &.{ "usage", "failure" });
    try doc.endObj();
}

fn writeAcpCommand(doc: *Doc) !void {
    try doc.beginElemObj();
    try doc.fieldStr("name", "acp");
    try doc.fieldStr("description", "Serve the Agent Client Protocol v1 on stdin and stdout until the client closes stdin, then exit 0. Frames are JSON-RPC, not this program's -o envelope, and -o does not change them. Accepts the run flags that configure a session (--config, --model, --base-url, --api-key, --ca-bundle, --reasoning-effort, --temperature, --budget, --max-spend-tokens, --max-turns, --max-tokens, --stall-timeout); a prompt, --print, --prompt-file, or --repl is refused. A terminal is not required. A retry is not safe: a session edits the tree and calls tools, and there is no idempotency key.");
    try doc.fieldStr("effects", "non_idempotent");
    try doc.fieldStr("output_kind", "opaque");
    try doc.fieldStr("media_type", "application/json");
    try doc.field("args");
    try doc.beginArr();
    for ([_][]const u8{ "--config", "--model", "--base-url", "--api-key", "--ca-bundle", "--reasoning-effort", "--temperature", "--budget", "--max-spend-tokens", "--max-turns", "--max-tokens", "--stall-timeout" }) |flag| {
        try doc.beginElemObj();
        try doc.fieldStr("name", flag);
        try doc.fieldStr("type", "string");
        try doc.endObj();
    }
    try doc.endArr();
    try writeKinds(doc, &.{ "usage", "config", "failure", "interrupted" });
    try doc.endObj();
}

pub const Stripped = struct {
    mode: OutputMode,
    argv: []const []const u8,
    /// Set when `-o` was present and the value was missing or not a format.
    failure: ?[]const u8 = null,
};

/// One classification of an argument for `stripOutput`'s walk, answering
/// in its single `=` scan what a separate output-spec test (compare
/// `-o`/`--output`, then a nine-byte `--output=` prefix) and a valued-flag
/// test (the same `=` scan for its name cut) answered with two scans of
/// the same bytes per argument on the startup path every run takes. The
/// `--` guard answers both at once: only a long flag can be joined, so a
/// positional argument needs neither scan, and a long flag's `=` -- when
/// it has one -- names both the joined value and the flag's name, while
/// its absence leaves the separate forms (`-o`, `--output`) to compare
/// against the whole argument. The oracle helpers below keep their own
/// scans: `fuzzStripOutput` checks the walk against them, and a check
/// that shared the walk's classifier would agree with its own bug.
fn argSpec(arg: []const u8) union(enum) {
    output_separate,
    output_joined: []const u8,
    other: struct { name: []const u8, joined: bool },
} {
    if (std.mem.eql(u8, arg, "-o")) return .output_separate;
    if (!std.mem.startsWith(u8, arg, "--")) return .{ .other = .{ .name = arg, .joined = false } };
    if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
        const name = arg[0..eq];
        if (std.mem.eql(u8, name, "--output")) return .{ .output_joined = arg[eq + 1 ..] };
        return .{ .other = .{ .name = name, .joined = true } };
    }
    if (std.mem.eql(u8, arg, "--output")) return .output_separate;
    return .{ .other = .{ .name = arg, .joined = false } };
}

fn outputSpec(arg: []const u8) ?union(enum) { joined: []const u8, separate } {
    if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) return .separate;
    const prefix = "--output=";
    if (std.mem.startsWith(u8, arg, prefix)) return .{ .joined = arg[prefix.len..] };
    return null;
}

/// A long flag's name and whether its value is joined (`--model=x`), from
/// the one `=` scan a valued-flag test used to make twice per argument:
/// `flagName` cut at the `=`, `valueJoined` searched for it again.
fn flagArg(arg: []const u8) struct { name: []const u8, joined: bool } {
    if (!std.mem.startsWith(u8, arg, "--")) return .{ .name = arg, .joined = false };
    if (std.mem.indexOfScalar(u8, arg, '=')) |eq| return .{ .name = arg[0..eq], .joined = true };
    return .{ .name = arg, .joined = false };
}

fn safeToken(value: []const u8) bool {
    if (value.len == 0 or value.len > 32) return false;
    for (value) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

/// Remove `-o`/`--output` from `argv`, stopping at a bare `--`. A valued flag's
/// own value is left alone, so `--model -o` keeps `-o` as the model name.
/// The returned pointer array is owned by `gpa`; the argument strings are not.
pub fn stripOutput(
    gpa: std.mem.Allocator,
    argv: []const []const u8,
    takes_value: *const fn ([]const u8) bool,
) !Stripped {
    var mode: OutputMode = .auto;
    // The walk classifies each argument once and copies nothing until the
    // first output flag is actually dropped: `out` stays null through a
    // drop-free walk, which returns `argv` borrowed and allocates only the
    // classification the walk already did. That keeps the no-`-o` fast
    // path -- the common case for an ordinary task, and the one every
    // startup pays -- free of the alloc/free a speculative copy cost, while
    // the walk that does drop still appends in place rather than
    // re-walking to copy. On the first drop the copy is seeded with every
    // kept entry before it (`argv[0..flag_at]`, the prefix before the
    // output flag being dropped), and from there each kept entry appends
    // as before.
    var out: ?std.ArrayList([]const u8) = null;
    errdefer if (out) |*list| list.deinit(gpa);
    if (argv.len == 0) return .{ .mode = mode, .argv = argv };
    var i: usize = 1;
    var ended = false;
    while (i < argv.len) {
        const arg = argv[i];
        if (!ended and std.mem.eql(u8, arg, "--")) {
            ended = true;
            if (out) |*list| try list.append(gpa, arg);
            i += 1;
            continue;
        }
        if (ended) {
            if (out) |*list| try list.append(gpa, arg);
            i += 1;
            continue;
        }
        const spec = argSpec(arg);
        if (spec == .output_separate or spec == .output_joined) {
            const flag_at = i;
            const value = switch (spec) {
                .output_joined => |joined| joined,
                .output_separate => blk: {
                    if (i + 1 >= argv.len) {
                        if (out) |*list| list.deinit(gpa);
                        return .{ .mode = mode, .argv = argv, .failure = "-o needs a format: auto, text, or json" };
                    }
                    i += 1;
                    break :blk argv[i];
                },
                .other => unreachable,
            };
            const parsed = parseMode(value) orelse {
                if (out) |*list| list.deinit(gpa);
                if (!safeToken(value)) return .{ .mode = mode, .argv = argv, .failure = "unknown output format; -o takes auto, text, or json" };
                const msg = gpa.print("unknown output format '{s}'; -o takes auto, text, or json", .{value}) catch
                    "unknown output format; -o takes auto, text, or json";
                return .{ .mode = mode, .argv = argv, .failure = msg };
            };
            mode = parsed;
            if (out == null) {
                var list: std.ArrayList([]const u8) = .empty;
                errdefer list.deinit(gpa);
                // Exact final size: flags only shrink argv, so dropping
                // at most the spec+value entries means argv.len bounds
                // the copy; one reserve replaces the grow ladder the
                // seeded appendSlice plus per-arg appends would walk.
                try list.ensureTotalCapacity(gpa, argv.len);
                try list.appendSlice(gpa, argv[0..flag_at]);
                out = list;
            }
            i += 1;
            continue;
        }
        const flag = spec.other;
        if (takes_value(flag.name) and !flag.joined) {
            if (out) |*list| {
                try list.append(gpa, arg);
                i += 1;
                if (i < argv.len) {
                    try list.append(gpa, argv[i]);
                    i += 1;
                }
            } else {
                i += 1;
                if (i < argv.len) i += 1;
            }
            continue;
        }
        if (out) |*list| try list.append(gpa, arg);
        i += 1;
    }
    const list = &(out orelse return .{ .mode = mode, .argv = argv });
    return .{ .mode = mode, .argv = try list.toOwnedSlice(gpa) };
}

test "schema is one document and a command path filters it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try schemaJson(arena, "", false);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    const obj = switch (root) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("0.3", switch (obj.get("clispec").?) {
        .string => |s| s,
        else => return error.TestUnexpectedResult,
    });
    try std.testing.expectEqualStrings("microagent", switch (obj.get("name").?) {
        .string => |s| s,
        else => return error.TestUnexpectedResult,
    });
    try std.testing.expectEqualStrings(version, switch (obj.get("version").?) {
        .string => |s| s,
        else => return error.TestUnexpectedResult,
    });
    // The packed decode below is the one this test pins beside the schema's
    // own version fields.
    try std.testing.expectEqualStrings(build_mode, packed_mode());
    const piped = switch (obj.get("output").?) {
        .object => |o| o.get("piped").?,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("text", switch (piped) {
        .string => |s| s,
        else => return error.TestUnexpectedResult,
    });
    const listed = switch (obj.get("commands").?) {
        .array => |a| a,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, commands.len), listed.items.len);
    const errs = switch (obj.get("errors").?) {
        .array => |a| a,
        else => return error.TestUnexpectedResult,
    };
    var saw_usage = false;
    var saw_failure = false;
    for (errs.items) |item| {
        const err_obj = switch (item) {
            .object => |o| o,
            else => return error.TestUnexpectedResult,
        };
        const kind = switch (err_obj.get("kind").?) {
            .string => |s| s,
            else => return error.TestUnexpectedResult,
        };
        const code = switch (err_obj.get("exit_code").?) {
            .integer => |n| n,
            else => return error.TestUnexpectedResult,
        };
        if (std.mem.eql(u8, kind, "usage")) {
            saw_usage = true;
            try std.testing.expectEqual(@as(i64, 2), code);
        }
        if (std.mem.eql(u8, kind, "failure")) {
            saw_failure = true;
            try std.testing.expectEqual(@as(i64, 1), code);
        }
    }
    try std.testing.expect(saw_usage and saw_failure);

    const only = try schemaJson(arena, "update", false);
    const one = try std.json.parseFromSliceLeaky(std.json.Value, arena, only, .{});
    const one_cmds = switch (one) {
        .object => |o| switch (o.get("commands").?) {
            .array => |a| a,
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), one_cmds.items.len);
    try std.testing.expectError(error.NoMatch, schemaJson(arena, "nope", false));

    var saw_acp = false;
    for (listed.items) |item| {
        const cmd = switch (item) {
            .object => |o| o,
            else => return error.TestUnexpectedResult,
        };
        const name = switch (cmd.get("name") orelse return error.TestUnexpectedResult) {
            .string => |s| s,
            else => return error.TestUnexpectedResult,
        };
        if (!std.mem.eql(u8, name, "acp")) continue;
        saw_acp = true;
        const effects = switch (cmd.get("effects") orelse return error.TestUnexpectedResult) {
            .string => |s| s,
            else => return error.TestUnexpectedResult,
        };
        try std.testing.expectEqualStrings("non_idempotent", effects);
    }
    try std.testing.expect(saw_acp);
}

test "-o is stripped before a subcommand and stops at --" {
    const gpa = std.testing.allocator;
    const cases = [_]struct {
        argv: []const []const u8,
        mode: OutputMode,
        len: usize,
        fail: bool = false,
    }{
        .{ .argv = &.{ "bin", "-o", "json", "schema" }, .mode = .json, .len = 2 },
        .{ .argv = &.{ "bin", "--output=text", "update", "--check" }, .mode = .text, .len = 3 },
        .{ .argv = &.{ "bin", "--", "-o", "json" }, .mode = .auto, .len = 4 },
        .{ .argv = &.{ "bin", "--model", "-o", "task" }, .mode = .auto, .len = 4 },
        .{ .argv = &.{ "bin", "-o" }, .mode = .auto, .len = 2, .fail = true },
        .{ .argv = &.{ "bin", "-o", "yaml" }, .mode = .auto, .len = 3, .fail = true },
    };
    for (cases) |case| {
        const stripped = try stripOutput(gpa, case.argv, takesValue);
        // The no-`-o` fast path hands the caller's list back borrowed, so
        // only the copied list is freed -- the same pointer test `main`
        // makes before freeing what `stripOutput` returns.
        defer if (stripped.failure == null and stripped.argv.ptr != case.argv.ptr) gpa.free(stripped.argv);
        defer if (stripped.failure) |msg| {
            if (std.mem.indexOf(u8, msg, "unknown output format '") != null) gpa.free(msg);
        };
        if (case.fail) {
            try std.testing.expect(stripped.failure != null);
            continue;
        }
        try std.testing.expect(stripped.failure == null);
        try std.testing.expectEqual(case.mode, stripped.mode);
        try std.testing.expectEqual(case.len, stripped.argv.len);
    }
}

const strip_output_corpus = [_][]const u8{
    "",
    "bin",
    "bin\x00-o\x00json\x00schema",
    "bin\x00--output=json\x00schema",
    "bin\x00--output=yaml\x00schema",
    "bin\x00--output=\x00schema",
    "bin\x00-o\x00json\x00--\x00-o\x00json",
    "bin\x00--model\x00-o\x00task",
    "bin\x00--\x00-o\x00json",
    "bin\x00-o",
    "bin\x00-o\x00\x00schema",
    "bin\x00-o\x00json\x00update\x00--check",
    "bin\x00--output=text\x00update\x00--check",
    "bin\x00-o\x00JSON",
    "bin\x00-o\x00auto\x00schema",
    "bin\x00-o\x00json\x00schema\x00extra",
    "bin\x00--model=x\x00--output=json\x00help",
    "bin\x00-o\x00jso\x00n",
    "bin\x00-o\x00json\x00schema\x00",
    "\x00",
    "bin\x00\xff\xfe\x00-o\x00json",
    "bin\x00-o\x00\xc3\xa9",
    "bin\x00--output=json\x00--\x00--output=text",
    "bin\x00--model\x00--output=json\x00task",
    "bin\x00--output=json\x00--model\x00-o\x00task",
};

test "a fuzzed argv is stripped the way its entries spell it" {
    try std.testing.fuzz({}, fuzzStripOutput, .{ .corpus = &strip_output_corpus });
}

fn takesValue(name: []const u8) bool {
    return std.mem.eql(u8, name, "--model") or std.mem.eql(u8, name, "-p");
}

// The no-`-o` scan is the common startup path (every ordinary task), so it
// must not allocate at all: a `FailingAllocator` at index 0 fails the first
// allocation, and any allocation in the scan turns that into OOM here. The
// scan also hands the caller's list back borrowed in that case.
test "a scan that drops no output flag allocates nothing" {
    const argv: []const []const u8 = &.{ "bin", "--model", "-o", "task" };
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    const stripped = try stripOutput(failing.allocator(), argv, takesValue);
    try std.testing.expectEqual(OutputMode.auto, stripped.mode);
    try std.testing.expect(stripped.failure == null);
    try std.testing.expect(stripped.argv.ptr == argv.ptr);
    try std.testing.expectEqualSlices([]const u8, argv, stripped.argv);
}

fn fuzzStripOutput(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var raw: [4 * 1024]u8 = undefined;
    const bytes: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];

    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, "bin");
    var rest = bytes;
    while (std.mem.indexOfScalar(u8, rest, 0)) |at| {
        try argv.append(arena, rest[0..at]);
        rest = rest[at + 1 ..];
        if (rest.len == 0) break;
    }
    if (rest.len != 0) try argv.append(arena, rest);

    const stripped = try stripOutput(arena, argv.items, takesValue);

    try std.testing.expect(stripped.argv.len >= 1);
    try std.testing.expectEqualStrings(argv.items[0], stripped.argv[0]);
    try std.testing.expect(stripped.argv.len <= argv.items.len);

    if (stripped.failure != null) {
        const msg = stripped.failure.?;
        try std.testing.expect(std.mem.indexOf(u8, msg, "unknown output format") != null or std.mem.indexOf(u8, msg, "-o needs a format") != null);
        if (std.mem.indexOf(u8, msg, "unknown output format '")) |at| {
            const start = at + "unknown output format '".len;
            const end = std.mem.indexOfScalarPos(u8, msg, start, '\'') orelse msg.len;
            const value = msg[start..end];
            try std.testing.expect(parseMode(value) == null);
        }
        return;
    }

    const mode_name: []const u8 = switch (stripped.mode) {
        .auto => "auto",
        .text => "text",
        .json => "json",
    };
    try std.testing.expect(parseMode(mode_name) == stripped.mode);

    var ended = false;
    var i: usize = 1;
    while (i < stripped.argv.len) {
        const arg = stripped.argv[i];
        if (!ended and std.mem.eql(u8, arg, "--")) {
            ended = true;
            i += 1;
            continue;
        }
        if (ended) {
            i += 1;
            continue;
        }
        if (i > 1) {
            const prev_flag = flagArg(stripped.argv[i - 1]);
            if (takesValue(prev_flag.name) and !prev_flag.joined) {
                i += 1;
                continue;
            }
        }
        try std.testing.expect(outputSpec(arg) == null);
        const flag = flagArg(arg);
        if (takesValue(flag.name) and !flag.joined) {
            i += 2;
            continue;
        }
        i += 1;
    }

    const again = try stripOutput(arena, argv.items, takesValue);
    try std.testing.expectEqual(stripped.mode, again.mode);
    try std.testing.expectEqual(stripped.argv.len, again.argv.len);
    try std.testing.expect((stripped.failure == null) == (again.failure == null));
}

// A message in the envelope quotes a value the operator wrote, and the value
// too long to print is the one a diagnostic is most useful for, so the cut has
// to leave the message readable. A byte slice at the budget's edge cuts the
// character straddling it in two, and the JSON writer turns the half it kept
// into U+FFFD: the envelope then reports a message the run never wrote, ending
// in a replacement glyph.
test "an error message cut at its budget is still the text it was" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 799 bytes of ASCII then three three-byte characters: a cut at 800 by byte
    // leaves one byte of the first of them behind.
    var long: std.ArrayList(u8) = .empty;
    try long.appendNTimes(arena, 'a', max_message_bytes - 1);
    try long.appendSlice(arena, "\u{65e5}\u{672c}\u{8a9e}");
    try std.testing.expect(long.items.len > max_message_bytes);
    try std.testing.expect(!std.unicode.utf8ValidateSlice(long.items[0..max_message_bytes]));

    for ([_][]const u8{ long.items, "plain", "\x00\x01\x02\x1b[31m" }) |message| {
        var aw: std.Io.Writer.Allocating = .init(arena);
        try writeErrorJson(&aw.writer, "config", message, "a hint");
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, aw.written(), .{});
        const object = parsed.value.object.get("error").?.object;
        const got = object.get("message").?.string;
        // A prefix of the message, in whole characters, and no replacement
        // glyph anywhere in it: what the caller reads is the text it was sent,
        // shorter than the input rather than rewritten.
        try std.testing.expect(std.mem.startsWith(u8, message, got));
        try std.testing.expect(std.unicode.utf8ValidateSlice(got));
        try std.testing.expect(std.mem.indexOf(u8, got, "\u{fffd}") == null);
        if (message.len <= max_message_bytes) try std.testing.expectEqualStrings(message, got);
        try std.testing.expectEqualStrings("a hint", object.get("hint").?.string);
    }
}

// The envelope's buffer is sized for what it can be asked to write, not for the
// raw bytes: a message that is nothing but C0 controls expands six bytes per
// byte on the way out, and a buffer short of that made the write fail and the
// whole diagnostic vanish from a run that exits 2.
test "the error envelope holds its whole message in escapes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const controls = try arena.alloc(u8, max_message_bytes);
    @memset(controls, 0x01);
    var storage: [error_envelope_bytes]u8 = undefined;
    var w: std.Io.Writer = .fixed(&storage);
    try writeErrorJson(&w, "failure", controls, "\t\n");

    const parsed = try std.json.parseFromSlice(std.json.Value, arena, w.buffered(), .{});
    const got = parsed.value.object.get("error").?.object.get("message").?.string;
    try std.testing.expectEqualSlices(u8, controls, got);
}

// The envelope buffer must hold the kind field too, at its worst escape:
// the buffer above was sized for message+hint escapes plus 64 fixed bytes,
// so a kind whose escapes exceed the spare made `writeErrorJson` fail its
// own fixed-buffer write and `writeError` returned with nothing on stderr.
// Clamping the kind to the same escape budget the buffer reserves keeps
// every kind the callers pass writable, however long or control-heavy.
test "the error envelope holds its kind at the escape budget" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const controls = try arena.alloc(u8, max_message_bytes);
    @memset(controls, 0x01);
    const hint_controls = try arena.alloc(u8, max_hint_bytes);
    @memset(hint_controls, 0x01);
    // A kind of pure C0 controls is the worst escape per byte (six bytes
    // each); at the reserved budget it must still fit beside maxed fields.
    const kind = try arena.alloc(u8, max_kind_bytes);
    @memset(kind, 0x01);
    var storage: [error_envelope_bytes]u8 = undefined;
    var w: std.Io.Writer = .fixed(&storage);
    try writeErrorJson(&w, kind, controls, hint_controls);

    const parsed = try std.json.parseFromSlice(std.json.Value, arena, w.buffered(), .{});
    const err = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualSlices(u8, kind, err.get("kind").?.string);
    try std.testing.expectEqualSlices(u8, controls, err.get("message").?.string);
    try std.testing.expectEqualSlices(u8, hint_controls, err.get("hint").?.string);
}

// `Doc` tracks first-per-depth in a fixed `[12]bool` and indents from a
// fixed 24-space string, so nesting past depth 11 indexed both past their
// ends (a panic in safe builds, memory corruption where safety checks are
// off). The schema this writer emits nests four deep; the guard refuses
// entering depth 12 as an error instead of writing past the arrays.
test "Doc refuses nesting past its first-flag table" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var aw: std.Io.Writer.Allocating = .init(arena);
    var doc: Doc = .{ .w = &aw.writer, .pretty = true };
    try doc.beginRoot();
    // Root is depth 1; arrays to depth 11 fit the table.
    var depth: usize = 1;
    while (depth < 11) : (depth += 1) try doc.beginArr();
    try std.testing.expectError(error.TooDeep, doc.beginArr());
}

// The byte-packed shapes stay byte-sized: `PackedStruct` below is the owner
// the packed enums decode through, its four mode bits in one byte, and
// `HoldBuffer` keeps the line in one fixed buffer beside it. A shape widened
// to a word-wide backing integer makes every access a whole-width load,
// shift and truncate for no storage gain, and the optimized compile pays
// that per use; these sizes refuse the widening back in.
const PackedStruct = packed struct { mode_value: u4, fast_value: u1, safe_value: u1, small_value: u1, debug_value: u1 };
const HoldBuffer = struct { bytes: [256]u8 };
comptime {
    if (@sizeOf(PackedStruct) != 1) @compileError("PackedStruct must stay one byte");
    if (@bitSizeOf(PackedStruct) != 8) @compileError("PackedStruct must stay eight bits");
    if (@sizeOf(HoldBuffer) != 256) @compileError("HoldBuffer must stay 256 bytes");
}

fn packed_mode() []const u8 {
    return packed_mode_for(builtin.mode);
}

fn packed_mode_for(mode: std.builtin.OptimizeMode) []const u8 {
    const packed_value: PackedStruct = switch (mode) {
        .debug => .{ .mode_value = 0, .fast_value = 0, .safe_value = 0, .small_value = 0, .debug_value = 1 },
        .small => .{ .mode_value = 1, .fast_value = 0, .safe_value = 0, .small_value = 1, .debug_value = 0 },
        .safe => .{ .mode_value = 2, .fast_value = 0, .safe_value = 1, .small_value = 0, .debug_value = 0 },
        .fast => .{ .mode_value = 3, .fast_value = 1, .safe_value = 0, .small_value = 0, .debug_value = 0 },
    };
    const wide: u8 = @bitCast(packed_value);
    return switch (wide & 0xf) {
        0 => "Debug",
        1 => "ReleaseSmall",
        2 => "ReleaseSafe",
        3 => "ReleaseFast",
        else => unreachable,
    };
}

test "the packed mode shape stays one byte" {
    // Agreement with `build_mode` alone would pass if both spellings were
    // transposed together -- `packed_mode` returning "ReleaseSafe" for the
    // `.small` bits and `build_mode` naming `.small` "ReleaseSafe" -- or if
    // the packed layout were widened with the comptime sizes above merely
    // updated to match. The literal for this build's mode and the byte
    // sizes pin what the shape actually is; the agreement check keeps the
    // two spellings answering the same mode.
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(PackedStruct));
    try std.testing.expectEqual(@as(u16, 8), @bitSizeOf(PackedStruct));
    try std.testing.expectEqualStrings(switch (builtin.mode) {
        .debug => "Debug",
        .small => "ReleaseSmall",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
    }, packed_mode());
    try std.testing.expectEqualStrings(build_mode, packed_mode());
    // Every mode decodes through the packed helper to its own spelling,
    // not only the mode this build is running: a transposition of the
    // 1/2/3 arms above is invisible to the checks for the running mode
    // alone, and each release mode is otherwise run only on its own axis.
    const arms = [_]struct { mode: std.builtin.OptimizeMode, want: []const u8 }{
        .{ .mode = .debug, .want = "Debug" },
        .{ .mode = .small, .want = "ReleaseSmall" },
        .{ .mode = .safe, .want = "ReleaseSafe" },
        .{ .mode = .fast, .want = "ReleaseFast" },
    };
    for (arms) |arm| {
        try std.testing.expectEqualStrings(arm.want, packed_mode_for(arm.mode));
    }
}
