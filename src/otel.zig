//! OpenTelemetry export: GenAI spans and metrics as OTLP/HTTP JSON, read from
//! the standard `OTEL_*` variables once at startup and off unless
//! `OTEL_EXPORTER_OTLP_ENDPOINT` names a collector. Export never fails or
//! slows a run: a full buffer drops data, a failed post is one stderr note,
//! and the flush at exit is bounded by `export_timeout_ms`.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const chat = @import("chat.zig");
const net = @import("net.zig");

const version = @import("build_options").version;

/// Bound on one export, including the flush at exit.
pub const export_timeout_ms: u64 = 10_000;
const default_interval_ms: u64 = 60_000;
/// Finished spans held between exports; past it a span is dropped and counted.
const max_pending_span_bytes: usize = 512 * 1024;
/// Distinct metric attribute sets kept; an observation of a new one past it is dropped and counted.
const max_points: usize = 64;
/// Longest attribute value taken from the model or the wire (tool name, model name).
const max_attr_bytes: usize = 256;
/// Attributes a `chat` span can carry: five always, six more when the provider sent them.
const max_chat_attrs: usize = 11;
/// How often the periodic export checks for a SIGINT or SIGTERM to flush on.
const interrupt_poll_ms: u64 = 100;
/// W3C trace-context limit on `tracestate`.
const max_tracestate_bytes: usize = 512;
const traceparent_len: usize = 55;
const default_service_name = "microagent";

/// The GenAI semantic conventions' recommended explicit bucket boundaries.
const token_bounds = [_]f64{ 1, 4, 16, 64, 256, 1024, 4096, 16384, 65536, 262144, 1048576, 4194304, 16777216, 67108864 };
const duration_bounds = [_]f64{ 0.01, 0.02, 0.04, 0.08, 0.16, 0.32, 0.64, 1.28, 2.56, 5.12, 10.24, 20.48, 40.96, 81.92 };
comptime {
    std.debug.assert(token_bounds.len == duration_bounds.len);
}

/// The explicit-bounds JSON for `writeMetrics`, spelled once rather than
/// formatted per data point: the loop prints the same 14 numbers for every
/// point of a metric, so the joined spelling is a frame-invariant here.
fn boundsJson(bounds: []const f64) []const u8 {
    const joined = std.fmt.comptimePrint("{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d}", .{
        bounds[0], bounds[1], bounds[2], bounds[3],  bounds[4],  bounds[5],  bounds[6],
        bounds[7], bounds[8], bounds[9], bounds[10], bounds[11], bounds[12], bounds[13],
    });
    return joined;
}

const token_bounds_json = boundsJson(&token_bounds);
const duration_bounds_json = boundsJson(&duration_bounds);

const endpoint_var = "OTEL_EXPORTER_OTLP_ENDPOINT";
pub const headers_var = "OTEL_EXPORTER_OTLP_HEADERS";
const protocol_var = "OTEL_EXPORTER_OTLP_PROTOCOL";
const disabled_var = "OTEL_SDK_DISABLED";
const interval_var = "OTEL_METRIC_EXPORT_INTERVAL";
const service_var = "OTEL_SERVICE_NAME";
const resource_var = "OTEL_RESOURCE_ATTRIBUTES";
const traces_exporter_var = "OTEL_TRACES_EXPORTER";
const metrics_exporter_var = "OTEL_METRICS_EXPORTER";

/// Every `OTEL_*` variable read. Any other set `OTEL_EXPORTER_OTLP_*` is
/// refused at startup rather than ignored, except `OTEL_EXPORTER_OTLP_LOGS_*`:
/// no logs are exported, and other agents in the same environment read those.
pub const vars = [_][]const u8{ endpoint_var, headers_var, protocol_var, disabled_var, interval_var, service_var, resource_var, traces_exporter_var, metrics_exporter_var };
/// The W3C trace context a parent process hands down.
pub const context_vars = [_][]const u8{ "TRACEPARENT", "TRACESTATE" };

pub const Parent = struct {
    trace_id: [16]u8,
    span_id: [8]u8,
    sampled: bool,
    state: []const u8 = "",
};

pub const Config = struct {
    traces_url: []const u8,
    metrics_url: []const u8,
    headers: []const std.http.Header,
    interval_ms: u64,
    /// The resource's attributes, as an OTLP JSON array.
    resource: []const u8,
    parent: ?Parent,
    /// Whether spans, and metrics, are exported; `none` turns one off.
    traces: bool = true,
    metrics: bool = true,
};

/// The export configuration, or null when export is off. A value this cannot
/// use is `error.Invalid` with `problem` naming the variable, never a header value.
pub fn fromEnv(arena: std.mem.Allocator, env: *const std.process.Environ.Map, problem: *[]const u8) error{ Invalid, OutOfMemory }!?Config {
    if (value(env, disabled_var)) |v| {
        if (std.ascii.eqlIgnoreCase(v, "true")) return null;
        if (!std.ascii.eqlIgnoreCase(v, "false")) return fail(arena, problem, disabled_var ++ " is true or false", .{});
    }
    const base = value(env, endpoint_var) orelse return null;
    for (env.keys()) |name| {
        const exporter = std.mem.startsWith(u8, name, "OTEL_EXPORTER_OTLP_") and !std.mem.startsWith(u8, name, "OTEL_EXPORTER_OTLP_LOGS_");
        if (!exporter or value(env, name) == null) continue;
        for (vars) |known| {
            if (std.mem.eql(u8, name, known)) break;
        } else return fail(arena, problem, "{s} is not supported; the exporter reads " ++ endpoint_var ++ ", " ++ headers_var ++ " and " ++ protocol_var, .{chat.safeTextAll(arena, name)});
    }
    if (value(env, protocol_var)) |p| {
        if (!std.mem.eql(u8, p, "http/json"))
            return fail(arena, problem, protocol_var ++ " is {s}; only http/json is supported", .{chat.safeText(arena, p, net.quoted_value_bytes)});
    }
    const traces = try exporterOn(arena, env, traces_exporter_var, problem);
    const metrics = try exporterOn(arena, env, metrics_exporter_var, problem);
    if (!traces and !metrics) return null;
    // Not quoted back: a url may carry userinfo.
    const uri = std.Uri.parse(base) catch return fail(arena, problem, endpoint_var ++ " is not a url", .{});
    const web = std.ascii.eqlIgnoreCase(uri.scheme, "http") or std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!web or uri.query != null or uri.fragment != null or !net.hasUsableHost(base) or net.hasHeaderControlBytes(base))
        return fail(arena, problem, endpoint_var ++ " is not an http or https base url with a host and no query", .{});
    if (net.hasIpLiteralHost(base))
        return fail(arena, problem, endpoint_var ++ " names its host as an IP literal in brackets, which this http client cannot dial; use a host name", .{});

    var headers: std.ArrayList(std.http.Header) = .empty;
    for (try pairs(arena, env, headers_var, problem)) |pair| {
        for (pair[0]) |c| if (c <= ' ' or c == ':' or c >= 0x7f) return fail(arena, problem, headers_var ++ " holds a header name that is not a token", .{});
        if (net.hasHeaderControlBytes(pair[1])) return fail(arena, problem, headers_var ++ " holds a value with a control character", .{});
        try headers.append(arena, .{ .name = pair[0], .value = pair[1] });
    }
    // The rule the provider key is held to: a credential never crosses the network in the clear.
    if (headers.items.len != 0 and !net.urlCarriesKey(base))
        return fail(arena, problem, headers_var ++ " would go to " ++ endpoint_var ++ " in the clear; use https, or http on loopback", .{});

    var interval_ms = default_interval_ms;
    if (value(env, interval_var)) |v| {
        interval_ms = std.fmt.parseInt(u64, v, 10) catch 0;
        if (interval_ms == 0) return fail(arena, problem, interval_var ++ " is a whole number of milliseconds, at least 1", .{});
    }

    const attrs = try pairs(arena, env, resource_var, problem);
    var service: []const u8 = default_service_name;
    for (attrs) |a| if (std.mem.eql(u8, a[0], "service.name")) {
        service = a[1];
    };
    if (value(env, service_var)) |s| service = s;
    const resource = resourceJson(arena, service, attrs) catch return error.OutOfMemory;

    var parent = if (value(env, "TRACEPARENT")) |v| traceparent(v) else null;
    if (parent) |*p| if (value(env, "TRACESTATE")) |s| {
        if (s.len <= max_tracestate_bytes and !net.hasHeaderControlBytes(s)) p.state = try arena.dupe(u8, s);
    };

    const trimmed = std.mem.trimEnd(u8, base, "/");
    return .{
        .traces_url = try arena.print("{s}/v1/traces", .{trimmed}),
        .metrics_url = try arena.print("{s}/v1/metrics", .{trimmed}),
        .headers = headers.items,
        .interval_ms = interval_ms,
        .resource = resource,
        .parent = parent,
        .traces = traces,
        .metrics = metrics,
    };
}

/// Whether `name`, a comma list of `otlp` and `none`, leaves its signal on:
/// unset or naming `otlp` does, `none` alone does not. Any other exporter is
/// refused, `prometheus` included: a run ends before anything scrapes it.
fn exporterOn(arena: std.mem.Allocator, env: *const std.process.Environ.Map, name: []const u8, problem: *[]const u8) error{ Invalid, OutOfMemory }!bool {
    var on = false;
    var it = std.mem.splitScalar(u8, value(env, name) orelse return true, ',');
    while (it.next()) |raw| {
        const item = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, item, "otlp")) {
            on = true;
        } else if (item.len != 0 and !std.mem.eql(u8, item, "none")) {
            return fail(arena, problem, "{s} names {s}; only otlp and none are supported", .{ name, chat.safeText(arena, item, net.quoted_value_bytes) });
        }
    }
    return on;
}

fn resourceJson(arena: std.mem.Allocator, service: []const u8, attrs: []const [2][]const u8) Io.Writer.Error![]const u8 {
    var resource: Io.Writer.Allocating = .init(arena);
    const w = &resource.writer;
    try w.writeAll("[");
    try writeAttr(w, "service.name", .{ .string = service });
    try w.writeAll(",");
    try writeAttr(w, "service.version", .{ .string = version });
    for (attrs) |a| {
        if (std.mem.eql(u8, a[0], "service.name") or std.mem.eql(u8, a[0], "service.version")) continue;
        try w.writeAll(",");
        try writeAttr(w, a[0], .{ .string = a[1] });
    }
    try w.writeAll("]");
    return resource.written();
}

fn value(env: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const v = net.trimEnvValue(env.get(name) orelse return null);
    return if (v.len == 0) null else v;
}

fn fail(arena: std.mem.Allocator, problem: *[]const u8, comptime fmt: []const u8, args: anytype) error{ Invalid, OutOfMemory } {
    problem.* = try arena.print(fmt, args);
    return error.Invalid;
}

/// `key=value,...` with each value percent-decoded, copied into `arena` so the
/// caller may remove the variable afterwards. An entry is named by position:
/// a value may be a secret.
fn pairs(arena: std.mem.Allocator, env: *const std.process.Environ.Map, name: []const u8, problem: *[]const u8) ![]const [2][]const u8 {
    var out: std.ArrayList([2][]const u8) = .empty;
    const raw = value(env, name) orelse return &.{};
    var it = std.mem.splitScalar(u8, raw, ',');
    // One allocation for the pair list, sized by the commas it holds,
    // rather than one per doubling while it fills.
    try out.ensureTotalCapacity(arena, std.mem.countScalar(u8, raw, ',') + 1);
    var n: usize = 0;
    while (it.next()) |item| {
        n +|= 1;
        if (std.mem.trim(u8, item, " \t").len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, item, '=') orelse return fail(arena, problem, "{s} entry {d} has no '='", .{ name, n });
        const key = std.mem.trim(u8, item[0..eq], " \t");
        if (key.len == 0) return fail(arena, problem, "{s} entry {d} has no key", .{ name, n });
        const decoded = std.Uri.percentDecodeInPlace(try arena.dupe(u8, std.mem.trim(u8, item[eq + 1 ..], " \t")));
        try out.append(arena, .{ try arena.dupe(u8, key), decoded });
    }
    return out.items;
}

/// A W3C `traceparent`, or null for any value the spec says to ignore.
fn traceparent(v: []const u8) ?Parent {
    if (v.len < traceparent_len or (v.len > traceparent_len and v[traceparent_len] != '-')) return null;
    if (v[2] != '-' or v[35] != '-' or v[52] != '-') return null;
    for (v[0..traceparent_len]) |c| if (std.ascii.isUpper(c)) return null;
    var ver: [1]u8 = undefined;
    var flags: [1]u8 = undefined;
    var p: Parent = .{ .trace_id = undefined, .span_id = undefined, .sampled = false };
    _ = std.fmt.hexToBytes(&ver, v[0..2]) catch return null;
    _ = std.fmt.hexToBytes(&p.trace_id, v[3..35]) catch return null;
    _ = std.fmt.hexToBytes(&p.span_id, v[36..52]) catch return null;
    _ = std.fmt.hexToBytes(&flags, v[53..55]) catch return null;
    if (ver[0] == 0xff or (ver[0] == 0 and v.len != traceparent_len)) return null;
    if (std.mem.allEqual(u8, &p.trace_id, 0) or std.mem.allEqual(u8, &p.span_id, 0)) return null;
    p.sampled = flags[0] & 1 == 1;
    return p;
}

const Value = union(enum) {
    string: []const u8,
    int: u64,
    strings: []const []const u8,
};
const Attr = struct { key: []const u8, value: Value };

fn writeAttr(w: *Io.Writer, key: []const u8, v: Value) Io.Writer.Error!void {
    // Attribute keys here are compile-time literals (`gen_ai.*`, `server.*`,
    // `error.type`) or the resource keys below, never model or wire bytes:
    // quoted like `writeQuotedLiteral` in acp.zig, they carry no quote,
    // backslash or control byte, so the scan `writeJsonString` spends proving
    // that per key per span is skipped. `writeMetrics` writes two or three
    // of these per point, so the saving is per point, not per export.
    try w.writeAll("{\"key\":\"");
    try w.writeAll(key);
    try w.writeAll("\",\"value\":");
    switch (v) {
        .string => |s| {
            try w.writeAll("{\"stringValue\":");
            try chat.writeJsonString(w, s[0..@min(s.len, max_attr_bytes)]);
            try w.writeAll("}");
        },
        .int => |n| try w.print("{{\"intValue\":\"{d}\"}}", .{n}),
        .strings => |list| {
            try w.writeAll("{\"arrayValue\":{\"values\":[");
            for (list, 0..) |s, i| {
                if (i != 0) try w.writeAll(",");
                try w.writeAll("{\"stringValue\":");
                try chat.writeJsonString(w, s[0..@min(s.len, max_attr_bytes)]);
                try w.writeAll("}");
            }
            try w.writeAll("]}}");
        },
    }
    try w.writeAll("}");
}

/// The `gen_ai.provider.name` for a base url's host: the provider when the
/// host is one, else the host itself, so a self-hosted server groups as itself.
fn providerName(host: []const u8) []const u8 {
    const known = [_][2][]const u8{ .{ "openai.com", "openai" }, .{ "deepseek.com", "deepseek" }, .{ "openrouter.ai", "openrouter" }, .{ "opencode.ai", "opencode" } };
    for (known) |k| if (std.ascii.eqlIgnoreCase(host, k[0]) or net.asciiLabelSuffix(host, k[0])) return k[1];
    return host;
}

const Metric = enum { tokens, duration };

const Point = struct {
    metric: Metric,
    /// `input` or `output` for tokens, empty for duration.
    token_type: []const u8,
    model: []u8,
    provider: []u8,
    /// An error name, or empty.
    error_type: []const u8,
    counts: [token_bounds.len + 1]u64 = @splat(0),
    count: u64 = 0,
    sum: f64 = 0,
    min: f64 = std.math.inf(f64),
    max: f64 = -std.math.inf(f64),
};

/// One exporter for the process: the root `invoke_agent` span, and what every
/// model request and tool call adds under it. Shared by concurrent ACP
/// prompts, so everything it holds is behind `mutex`.
pub const Telemetry = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cfg: Config,
    client: std.http.Client,
    /// The trace id as lowercase hex, spelled once at start: `writeSpan`
    /// writes it for every span, so hexing the raw id per span would
    /// repeat work whose input never changes after `start`. The raw id
    /// itself is needed nowhere else, so it is not kept beside its
    /// spelling.
    trace_id_hex: [32]u8 = @splat(0),
    root_id: [8]u8 = undefined,
    started_ns: i96,
    /// An error name the root span ends with, set through `fail`.
    root_error: ?[]const u8 = null,
    mutex: Io.Mutex = .init,
    /// Finished spans, comma-joined OTLP JSON objects.
    spans: std.ArrayList(u8) = .empty,
    /// Scratch for the span being encoded, reused across `record` calls
    /// instead of allocated and freed per span. Held under `mutex` while
    /// it is written and drained into `spans`, so concurrent callers share
    /// one buffer without racing it.
    span_scratch: std.ArrayList(u8) = .empty,
    points: std.ArrayList(Point) = .empty,
    /// Spans and observations lost to a full buffer since the last export.
    dropped: usize = 0,
    ticker: Io.Group = .init,
    /// Signaled by `finish` to wake the ticker immediately instead of polling.
    stop_event: Io.Event = .unset,
    /// Linux self-pipe woken by `tool.onInterrupt` or `finish` so `tick` blocks
    /// for the full `interval_ms` instead of waking every 100 ms.
    wake_read_fd: i32 = -1,
    wake_write_fd: i32 = -1,
    /// Set under `mutex` by the first `endRoot` caller (the periodic tick on
    /// a signal, or `finish` at exit), so a second caller records no root.
    root_recorded: bool = false,

    /// Starts the root span and the periodic export. `t` must not move until `finish`.
    pub fn start(t: *Telemetry, gpa: std.mem.Allocator, io: Io, cfg: Config, ca_bundle: []const u8, arena: std.mem.Allocator) void {
        t.* = .{ .gpa = gpa, .io = io, .cfg = cfg, .client = .{ .allocator = gpa, .io = io }, .started_ns = now(io) };
        io.random(&t.root_id);
        var trace_id: [16]u8 = undefined;
        if (cfg.parent) |p| trace_id = p.trace_id else io.random(&trace_id);
        t.trace_id_hex = std.fmt.bytesToHex(trace_id, .lower);
        net.loadCaBundle(&t.client, io, gpa, ca_bundle, arena);
        if (builtin.os.tag == .linux) {
            var fds: [2]i32 = undefined;
            const rc = std.os.linux.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true });
            if (std.os.linux.errno(rc) == .SUCCESS) {
                t.wake_read_fd = fds[0];
                t.wake_write_fd = fds[1];
                net.interrupt_wake_fd.store(fds[1], .seq_cst);
            }
        }
        // Deferred before the ticker starts, not after it: the handler reads
        // this flag right after claiming the signal, so a signal landing
        // between the spawn and the store exits in the handler while the
        // tick is already waiting to flush-and-exit itself -- two exits
        // racing, and the handler's skips every `defer` this run holds.
        net.interrupt_exit_deferred.store(true, .seq_cst);
        t.ticker.concurrent(io, tick, .{t}) catch |err| {
            // No tick will ever wait to flush-and-exit, so the deferral this
            // function just published would leave a first signal returning
            // into a run nothing exits: clear it back on the way out.
            net.interrupt_exit_deferred.store(false, .seq_cst);
            t.closeWakePipe();
            net.note(io, arena, "microagent: otel: no periodic export ({s}); everything is exported at exit, except on SIGINT or SIGTERM\n", .{@errorName(err)});
            return;
        };
    }

    fn wakePipeWrite(t: *Telemetry) void {
        if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
        if (t.wake_write_fd >= 0) {
            const byte = [1]u8{1};
            _ = std.posix.system.write(t.wake_write_fd, &byte, 1);
        }
    }

    fn closeWakePipe(t: *Telemetry) void {
        if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
        if (t.wake_write_fd >= 0) {
            net.interrupt_wake_fd.store(-1, .seq_cst);
            _ = std.posix.system.close(t.wake_write_fd);
            t.wake_write_fd = -1;
        }
        if (t.wake_read_fd >= 0) {
            _ = std.posix.system.close(t.wake_read_fd);
            t.wake_read_fd = -1;
        }
    }

    /// Ends the root span and flushes, bounded by `export_timeout_ms`. Exits
    /// 130 when a SIGINT or SIGTERM arrived, as the signal handler would have.
    pub fn finish(t: *Telemetry) void {
        // `interrupt_exit_deferred` stays set until the flush and the frees
        // below are done, and is cleared only beside the signal check at the
        // end: the handler claims the signal first and reads the flag second
        // (both seq_cst), so a signal arriving while this join/flush/free
        // runs sees the flag still set and returns, leaving the exit to the
        // check below -- after every buffer is freed and this function's
        // caller can still run its own defers (the MCP shutdown above all).
        // Clearing it first let that signal read false and exit in the
        // handler mid-free, skipping those defers and orphaning the servers.
        // Join the ticker before any state below is touched: `cancel` only
        // requests cancellation, and the tick task may still be in `flush`
        // (exportAll swapping `spans`, posting on `client`) while this
        // thread frees those buffers. `await` on the cancelable io reports
        // the cancellation again, so retry until the task has joined or
        // finished on its own, as the MCP handshake join in mcp.zig does.
        // Only `ticker`'s task is ever cancelled.
        t.stop_event.set(t.io);
        t.wakePipeWrite();
        t.ticker.cancel(t.io);
        var joined = false;
        while (!joined) {
            t.ticker.await(t.io) catch |err| {
                if (err != error.Canceled) joined = true;
                continue;
            };
            joined = true;
        }
        t.closeWakePipe();
        t.endRoot();
        t.flush() catch {};
        t.client.deinit();
        t.span_scratch.deinit(t.gpa);
        t.spans.deinit(t.gpa);
        for (t.points.items) |p| {
            t.gpa.free(p.model);
            t.gpa.free(p.provider);
        }
        t.points.deinit(t.gpa);
        net.interrupt_exit_deferred.store(false, .seq_cst);
        // misra-lint: allow terminate_outside_main deferred SIGINT exit 130 after OTLP flush
        if (net.interrupt_signal.load(.seq_cst) != 0) std.process.exit(130);
    }

    /// Marks the root span failed with `name`, an `@errorName`; the first failure stands.
    pub fn fail(t: *Telemetry, name: []const u8) void {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        if (t.root_error == null) t.root_error = name;
    }

    /// Records the root span, failed with the signal's name after a SIGINT or SIGTERM.
    fn endRoot(t: *Telemetry) void {
        // Claim the root under the lock, then release it before `record`: a
        // concurrent `fail` may still be waiting, and holding `mutex`
        // across `record` (which locks it again for the append) would
        // self-deadlock on a non-reentrant mutex. The claim and the
        // snapshot are one step, so the tick on a signal and `finish` at
        // exit cannot both record the root: whichever claims first records
        // it, the other returns. A `fail` after the snapshot loses the root
        // error, which is the first-failure-wins rule at the root's own
        // recording moment.
        const failure = blk: {
            t.mutex.lockUncancelable(t.io);
            defer t.mutex.unlock(t.io);
            if (t.root_recorded) return;
            t.root_recorded = true;
            switch (net.interrupt_signal.load(.seq_cst)) {
                0 => break :blk t.root_error,
                @backingInt(std.posix.SIG.INT) => break :blk @as(?[]const u8, "SIGINT"),
                else => break :blk @as(?[]const u8, "SIGTERM"),
            }
        };
        const parent = if (t.cfg.parent) |p| p.span_id else null;
        t.record(t.root_id, parent, "invoke_agent microagent", .internal, t.started_ns, &.{
            .{ .key = "gen_ai.operation.name", .value = .{ .string = "invoke_agent" } },
            .{ .key = "gen_ai.agent.name", .value = .{ .string = "microagent" } },
        }, failure);
    }

    pub fn now(io: Io) i96 {
        return Io.Clock.real.now(io).nanoseconds;
    }

    /// One model request (a `chat` span and its metrics), started at `started`
    /// on the real clock. `result` is null when it failed with `failure`.
    pub fn chatRequest(t: *Telemetry, started: i96, model: []const u8, uri: std.Uri, result: ?*const chat.ChatResult, failure: ?[]const u8) void {
        const ended = now(t.io);
        var host_buf: [Io.net.HostName.max_len]u8 = undefined;
        const host = if (uri.host) |h| h.toRaw(&host_buf) catch "" else "";
        const port: u64 = uri.port orelse if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;
        const provider = providerName(host);
        var attr_buf: [max_chat_attrs]Attr = undefined;
        var attrs: std.ArrayList(Attr) = .initBuffer(&attr_buf);
        attrs.appendSliceAssumeCapacity(&.{
            .{ .key = "gen_ai.operation.name", .value = .{ .string = "chat" } },
            .{ .key = "gen_ai.provider.name", .value = .{ .string = provider } },
            .{ .key = "gen_ai.request.model", .value = .{ .string = model } },
            .{ .key = "server.address", .value = .{ .string = host } },
            .{ .key = "server.port", .value = .{ .int = port } },
        });
        var reasons: [1][]const u8 = undefined;
        if (result) |r| {
            if (r.served_model.len != 0) attrs.appendAssumeCapacity(.{ .key = "gen_ai.response.model", .value = .{ .string = r.served_model } });
            if (r.finish_reason.len != 0) {
                reasons[0] = r.finish_reason;
                attrs.appendAssumeCapacity(.{ .key = "gen_ai.response.finish_reasons", .value = .{ .strings = &reasons } });
            }
            if (r.prompt_reported) attrs.appendAssumeCapacity(.{ .key = "gen_ai.usage.input_tokens", .value = .{ .int = r.prompt_tokens } });
            if (r.completion_reported) attrs.appendAssumeCapacity(.{ .key = "gen_ai.usage.output_tokens", .value = .{ .int = r.completion_tokens } });
            if (r.cached_tokens != 0) attrs.appendAssumeCapacity(.{ .key = "gen_ai.usage.cache_read.input_tokens", .value = .{ .int = r.cached_tokens } });
            if (r.reasoning_tokens != 0) attrs.appendAssumeCapacity(.{ .key = "gen_ai.usage.reasoning.output_tokens", .value = .{ .int = r.reasoning_tokens } });
        }
        var name_buf: [max_attr_bytes + "chat ".len]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "chat {s}", .{model[0..@min(model.len, max_attr_bytes)]}) catch "chat";
        var id: [8]u8 = undefined;
        t.io.random(&id);
        t.record(id, t.root_id, name, .client, started, attrs.items, failure);

        if (!t.cfg.metrics) return;
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        // The real clock can step backwards (NTP, a manual set): a negative
        // gap is no duration, and recording it as 0s would book an
        // unmeasured request as an instant one -- a backwards step lowers
        // the histogram's mean and min exactly as a regression gate reads
        // them. Drop it and count it, as `observe` drops a non-finite
        // value, rather than persisting a value no run measured. The
        // subtraction is widened first, like `session.elapsedMs`: stamps
        // at opposite ends of `i96` would overflow it (a checked build
        // traps, a release build wraps to a bogus sign), and a gap
        // neither clock reading a run can produce is no duration either
        // -- `observe` drops the non-finite result. A gap still past
        // f64's exact range converts non-finite and drops the same way.
        // The same refusal in the integer domain for the merely huge: a
        // gap past 2^53 ns rounds on conversion, so the histogram would
        // book a duration no clock read, exactly as a token count past
        // 2^53 below -- refuse it here, where the count is still exact.
        const gap_ns: i128 = @as(i128, ended) - @as(i128, started);
        if (gap_ns < 0 or gap_ns > 9007199254740992) {
            t.dropped +|= 1;
        } else {
            const seconds = @as(f64, @floatFromInt(gap_ns)) / std.time.ns_per_s;
            t.observe(.duration, "", model, provider, failure orelse "", seconds);
        }
        if (result) |r| {
            // The counts are the histogram's only token inputs, and a count
            // past 2^53 has no exact f64 spelling: converting first would
            // round 2^53+1 to 2^53 and slip past `observe`'s guard, recording
            // a count nobody sent. Refuse in the integer domain here, where
            // the encoding is still exact; the span attributes above keep it.
            if (r.prompt_reported) blk: {
                if (r.prompt_tokens > 9007199254740992) {
                    t.dropped +|= 1;
                    break :blk;
                }
                t.observe(.tokens, "input", model, provider, "", @floatFromInt(r.prompt_tokens));
            }
            if (r.completion_reported) blk: {
                if (r.completion_tokens > 9007199254740992) {
                    t.dropped +|= 1;
                    break :blk;
                }
                t.observe(.tokens, "output", model, provider, "", @floatFromInt(r.completion_tokens));
            }
        }
    }

    /// One tool call's `execute_tool` span.
    pub fn toolCall(t: *Telemetry, started: i96, tool: []const u8, failure: ?[]const u8) void {
        var name_buf: [max_attr_bytes + "execute_tool ".len]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "execute_tool {s}", .{tool[0..@min(tool.len, max_attr_bytes)]}) catch "execute_tool";
        var id: [8]u8 = undefined;
        t.io.random(&id);
        t.record(id, t.root_id, name, .internal, started, &.{
            .{ .key = "gen_ai.operation.name", .value = .{ .string = "execute_tool" } },
            .{ .key = "gen_ai.tool.name", .value = .{ .string = tool } },
        }, failure);
    }

    const Kind = enum(u8) { internal = 1, client = 3 };

    fn record(t: *Telemetry, id: [8]u8, parent: ?[8]u8, name: []const u8, kind: Kind, started: i96, attrs: []const Attr, failure: ?[]const u8) void {
        if (!t.cfg.traces) return;
        // A parent that was not sampled asks for no spans below it.
        if (t.cfg.parent) |p| if (!p.sampled) return;
        // One scratch buffer for every span, grown only when a larger span
        // arrives and held across calls: allocating a fresh writer per
        // span freed and reallocated the same few hundred bytes on every
        // chat and tool span. The lock is held for the whole encode+drain
        // so no concurrent caller writes into the buffer mid-span.
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        // Adoption keeps the previous span's bytes at the front of the
        // writer buffer (`fromArrayList` sets `end` to the old length), so
        // hand the scratch back empty first: `clearRetainingCapacity`
        // resets the length while keeping the allocation the next span
        // reuses, grown only when a span needs more than the last did.
        t.span_scratch.clearRetainingCapacity();
        var span = std.Io.Writer.Allocating.fromArrayList(t.gpa, &t.span_scratch);
        defer t.span_scratch = span.toArrayList();
        t.writeSpan(&span.writer, id, parent, name, kind, started, attrs, failure) catch {
            t.dropped +|= 1;
            return;
        };
        const json = span.written();
        if (json.len > max_pending_span_bytes or t.spans.items.len + json.len + 1 > max_pending_span_bytes) {
            t.dropped +|= 1;
            return;
        }
        t.spans.ensureUnusedCapacity(t.gpa, json.len + 1) catch {
            t.dropped +|= 1;
            return;
        };
        if (t.spans.items.len != 0) t.spans.appendAssumeCapacity(',');
        t.spans.appendSliceAssumeCapacity(json);
    }

    fn writeSpan(t: *Telemetry, w: *Io.Writer, id: [8]u8, parent: ?[8]u8, name: []const u8, kind: Kind, started: i96, attrs: []const Attr, failure: ?[]const u8) Io.Writer.Error!void {
        try w.print("{{\"traceId\":\"{s}\",\"spanId\":\"{s}\"", .{ &t.trace_id_hex, &std.fmt.bytesToHex(id, .lower) });
        if (parent) |p| try w.print(",\"parentSpanId\":\"{s}\"", .{&std.fmt.bytesToHex(p, .lower)});
        if (t.cfg.parent) |p| if (p.state.len != 0) {
            try w.writeAll(",\"traceState\":");
            try chat.writeJsonString(w, p.state);
        };
        try w.writeAll(",\"name\":");
        try chat.writeJsonString(w, name);
        // `started` and the end read are the two clock values of this span,
        // widened once here rather than formatted straight from the i96
        // stamps: the formatter takes the wider path on i96 (it is not a
        // native integer the fast decimal routine covers), so the cast to
        // the i128 it holds costs less than the widened formatting saves on
        // every span. A stamp past i128 does not exist here: `now` is a
        // nanosecond clock reading, far inside it.
        try w.print(",\"kind\":{d},\"startTimeUnixNano\":\"{d}\",\"endTimeUnixNano\":\"{d}\",\"attributes\":[", .{ @backingInt(kind), @as(i128, started), @as(i128, now(t.io)) });
        for (attrs, 0..) |a, i| {
            if (i != 0) try w.writeAll(",");
            try writeAttr(w, a.key, a.value);
        }
        if (failure) |f| {
            if (attrs.len != 0) try w.writeAll(",");
            try writeAttr(w, "error.type", .{ .string = f });
        }
        try w.writeAll("]");
        if (failure != null) try w.writeAll(",\"status\":{\"code\":2}");
        try w.writeAll("}");
    }

    /// Adds one observation; the caller holds `mutex`.
    fn observe(t: *Telemetry, metric: Metric, token_type: []const u8, model: []const u8, provider: []const u8, error_type: []const u8, v_in: f64) void {
        // A NaN or infinite observation poisons the point forever: every
        // comparison against NaN is false (so it lands in the overflow
        // bucket), `sum += NaN` stays NaN, and `writeMetrics` would print
        // `nan`/`inf` -- not JSON numbers -- as sum/min/max. A negative is
        // likewise no measurement of tokens or seconds. Drop and count it
        // before a point is created, so no count-0 point reaches the wire
        // with `min=inf, max=-inf` either.
        if (!std.math.isFinite(v_in) or v_in < 0) {
            t.dropped +|= 1;
            return;
        }
        // A token count past 2^53 has no exact `f64` spelling: a provider
        // reporting 9007199254740993 (2^53+1) would land in the histogram
        // as 9007199254740992, and `u64` max as 18446744073709552000, so
        // sum/min/max on the wire would name counts nobody sent. The span
        // attributes keep the exact integer; the histogram drops such an
        // observation and counts it, like a non-finite one. Durations are
        // f64-native and a real run's gap is far under this, so no
        // duration is refused here.
        if (metric == .tokens and v_in > 9007199254740992.0) {
            t.dropped +|= 1;
            return;
        }
        const v = if (v_in == 0) @as(f64, 0) else v_in; // fold -0.0 to 0
        const p = for (t.points.items) |*p| {
            if (p.metric == metric and std.mem.eql(u8, p.token_type, token_type) and std.mem.eql(u8, p.model, model) and
                std.mem.eql(u8, p.provider, provider) and std.mem.eql(u8, p.error_type, error_type)) break p;
        } else blk: {
            if (t.points.items.len == max_points) {
                t.dropped +|= 1;
                return;
            }
            const owned = t.gpa.dupe(u8, model) catch {
                t.dropped +|= 1;
                return;
            };
            const owned_provider = t.gpa.dupe(u8, provider) catch {
                t.gpa.free(owned);
                t.dropped +|= 1;
                return;
            };
            t.points.append(t.gpa, .{ .metric = metric, .token_type = token_type, .model = owned, .provider = owned_provider, .error_type = error_type }) catch {
                t.gpa.free(owned);
                t.gpa.free(owned_provider);
                t.dropped +|= 1;
                return;
            };
            break :blk &t.points.items[t.points.items.len - 1];
        };
        const bounds: []const f64 = if (metric == .tokens) &token_bounds else &duration_bounds;
        const bucket = for (bounds, 0..) |b, i| {
            if (v <= b) break i;
        } else bounds.len;
        // A sum of finite observations can still overflow `f64` (two near
        // `f64` max): `writeMetrics` would print `inf`, which is not a
        // JSON number, for sum. Saturating at `f64` max keeps the wire
        // valid and points at the overflow bucket the value already took;
        // the count and bucket still record the observation.
        p.counts[bucket] +|= 1;
        p.count +|= 1;
        p.sum = @min(std.math.floatMax(f64), p.sum + v);
        p.min = @min(p.min, v);
        p.max = @max(p.max, v);
    }

    fn writeMetrics(t: *Telemetry, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{{\"resourceMetrics\":[{{\"resource\":{{\"attributes\":{s}}},\"scopeMetrics\":[{{\"scope\":{{\"name\":\"microagent\",\"version\":\"{s}\"}},\"metrics\":[", .{ t.cfg.resource, version });
        const at = now(t.io);
        var first_metric = true;
        // The metric's name, unit and explicit bounds are the same for
        // every point it carries, so each is resolved once per metric
        // rather than per point below.
        for ([_]Metric{ .tokens, .duration }) |metric| {
            const name, const unit, const bounds_json = if (metric == .tokens)
                .{ "gen_ai.client.token.usage", "{token}", token_bounds_json }
            else
                .{ "gen_ai.client.operation.duration", "s", duration_bounds_json };
            var first_point = true;
            for (t.points.items) |p| {
                if (p.metric != metric) continue;
                if (first_point) {
                    if (!first_metric) try w.writeAll(",");
                    first_metric = false;
                    // aggregationTemporality 2 is CUMULATIVE.
                    try w.print("{{\"name\":\"{s}\",\"unit\":\"{s}\",\"histogram\":{{\"aggregationTemporality\":2,\"dataPoints\":[", .{ name, unit });
                } else try w.writeAll(",");
                first_point = false;
                try w.writeAll("{\"attributes\":[");
                try writeAttr(w, "gen_ai.operation.name", .{ .string = "chat" });
                try w.writeAll(",");
                try writeAttr(w, "gen_ai.provider.name", .{ .string = p.provider });
                try w.writeAll(",");
                try writeAttr(w, "gen_ai.request.model", .{ .string = p.model });
                if (p.token_type.len != 0) {
                    try w.writeAll(",");
                    try writeAttr(w, "gen_ai.token.type", .{ .string = p.token_type });
                }
                if (p.error_type.len != 0) {
                    try w.writeAll(",");
                    try writeAttr(w, "error.type", .{ .string = p.error_type });
                }
                try w.print("],\"startTimeUnixNano\":\"{d}\",\"timeUnixNano\":\"{d}\",\"count\":\"{d}\",\"sum\":{d},\"min\":{d},\"max\":{d},\"bucketCounts\":[", .{ t.started_ns, at, p.count, p.sum, p.min, p.max });
                for (p.counts, 0..) |c, i| try w.print("{s}\"{d}\"", .{ if (i == 0) "" else ",", c });
                try w.writeAll("],\"explicitBounds\":[");
                try w.writeAll(bounds_json);
                try w.writeAll("]}");
            }
            if (!first_point) try w.writeAll("]}}");
        }
        try w.writeAll("]}]}]}");
    }

    fn drainWakePipe(t: *Telemetry) void {
        if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
        var buf: [32]u8 = undefined;
        while (true) {
            const rc = std.posix.system.read(t.wake_read_fd, &buf, buf.len);
            switch (std.posix.errno(rc)) {
                .SUCCESS => if (rc == 0) break,
                .INTR => continue,
                else => break,
            }
        }
    }

    /// Blocks for the full export interval via the interrupt self-pipe on Linux
    /// (falling back to bounded `interrupt_poll_ms` waits elsewhere) so an idle
    /// run emits zero 10 Hz wakeups while still flushing promptly on signals.
    fn tick(t: *Telemetry) Io.Cancelable!void {
        var remaining = t.cfg.interval_ms;
        const max_poll_ms: u64 = std.math.maxInt(i32);
        while (true) {
            if (builtin.os.tag == .linux and t.wake_read_fd >= 0) {
                const slice = @min(remaining, max_poll_ms);
                var pfd = [1]std.posix.pollfd{.{
                    .fd = t.wake_read_fd,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const rc = std.posix.system.poll(&pfd, 1, @intCast(slice));
                switch (std.posix.errno(rc)) {
                    .SUCCESS => {
                        if (rc > 0) t.drainWakePipe();
                    },
                    .INTR => {},
                    else => {},
                }
                if (net.interrupt_signal.load(.seq_cst) != 0) {
                    t.endRoot();
                    try t.flush();
                    // misra-lint: allow terminate_outside_main deferred SIGINT exit 130 after OTLP flush
                    std.process.exit(130);
                }
                if (t.stop_event.isSet()) return;
                if (rc > 0) continue;
                remaining -|= slice;
                if (remaining != 0) continue;
                remaining = t.cfg.interval_ms;
                try t.flush();
                continue;
            }
            const slice = @min(remaining, interrupt_poll_ms);
            t.stop_event.waitTimeout(t.io, net.durationMs(slice)) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return error.Canceled,
            };
            if (net.interrupt_signal.load(.seq_cst) != 0) {
                t.endRoot();
                try t.flush();
                // misra-lint: allow terminate_outside_main deferred SIGINT exit 130 after OTLP flush
                std.process.exit(130);
            }
            if (t.stop_event.isSet()) return;
            remaining -= slice;
            if (remaining != 0) continue;
            remaining = t.cfg.interval_ms;
            try t.flush();
        }
    }

    fn hasPending(t: *Telemetry) bool {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        return t.spans.items.len != 0 or t.points.items.len != 0 or t.dropped != 0;
    }

    fn flush(t: *Telemetry) Io.Cancelable!void {
        if (!t.hasPending()) return;
        net.withDeadline(t.io, net.durationMs(export_timeout_ms), exportAll, .{t}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => t.say("microagent: otel: export stopped ({s})\n", .{@errorName(err)}),
        };
    }

    fn exportAll(t: *Telemetry) Io.Cancelable!void {
        var metrics: Io.Writer.Allocating = .init(t.gpa);
        defer metrics.deinit();
        t.mutex.lockUncancelable(t.io);
        var spans = t.spans;
        t.spans = .empty;
        const dropped = t.dropped;
        t.dropped = 0;
        if (t.points.items.len != 0) t.writeMetrics(&metrics.writer) catch {
            metrics.clearRetainingCapacity();
            t.say("microagent: otel: the metrics could not be encoded (OutOfMemory)\n", .{});
        };
        t.mutex.unlock(t.io);
        defer spans.deinit(t.gpa);
        if (dropped != 0) t.say("microagent: otel: the export buffer was full; {d} span(s) or measurement(s) dropped\n", .{dropped});
        if (spans.items.len != 0) {
            var body: Io.Writer.Allocating = .init(t.gpa);
            defer body.deinit();
            if (body.writer.print("{{\"resourceSpans\":[{{\"resource\":{{\"attributes\":{s}}},\"scopeSpans\":[{{\"scope\":{{\"name\":\"microagent\",\"version\":\"{s}\"}},\"spans\":[{s}]}}]}}]}}", .{ t.cfg.resource, version, spans.items })) |_|
                try t.post("trace", t.cfg.traces_url, body.written())
            else |_|
                t.say("microagent: otel: the spans could not be encoded (OutOfMemory)\n", .{});
        }
        if (metrics.written().len != 0) try t.post("metric", t.cfg.metrics_url, metrics.written());
    }

    /// One POST, no retry. The note names the signal, never the url or a header.
    fn post(t: *Telemetry, signal: []const u8, url: []const u8, body: []const u8) Io.Cancelable!void {
        const answer = t.client.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = body,
            .redirect_behavior = .unhandled,
            .headers = .{ .content_type = .{ .override = "application/json" }, .user_agent = .{ .override = net.user_agent } },
            .extra_headers = t.cfg.headers,
        }) catch |err| {
            const any: anyerror = err;
            if (any == error.Canceled) return error.Canceled;
            return t.say("microagent: otel: {s} export failed ({s})\n", .{ signal, @errorName(err) });
        };
        if (answer.status.class() != .success)
            t.say("microagent: otel: {s} export failed (HTTP {d})\n", .{ signal, @backingInt(answer.status) });
    }

    fn say(t: *Telemetry, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        net.writeErr(t.io, std.fmt.bufPrint(&buf, fmt, args) catch return);
    }
};

test "the exporter reads its variables and refuses what it cannot use" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var problem: []const u8 = "";

    // No endpoint is no export, whatever else is set.
    try env.put(service_var, "svc");
    try std.testing.expectEqual(@as(?Config, null), try fromEnv(arena, &env, &problem));

    try env.put(endpoint_var, "http://localhost:4318/");
    try env.put(headers_var, " x-key = a%20b%2Cc , empty= ,");
    try env.put(resource_var, "service.name=ignored,deployment.environment=ci%2F1");
    try env.put(interval_var, "500");
    const cfg = (try fromEnv(arena, &env, &problem)).?;
    try std.testing.expectEqualStrings("http://localhost:4318/v1/traces", cfg.traces_url);
    try std.testing.expectEqualStrings("http://localhost:4318/v1/metrics", cfg.metrics_url);
    try std.testing.expectEqual(@as(usize, 2), cfg.headers.len);
    try std.testing.expectEqualStrings("x-key", cfg.headers[0].name);
    try std.testing.expectEqualStrings("a b,c", cfg.headers[0].value);
    try std.testing.expectEqualStrings("", cfg.headers[1].value);
    try std.testing.expectEqual(@as(u64, 500), cfg.interval_ms);
    try std.testing.expect(std.mem.indexOf(u8, cfg.resource, "\"svc\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfg.resource, "ignored") == null);
    try std.testing.expect(std.mem.indexOf(u8, cfg.resource, "\"ci/1\"") != null);

    try env.put(disabled_var, "TRUE");
    try std.testing.expectEqual(@as(?Config, null), try fromEnv(arena, &env, &problem));
    _ = env.swapRemove(disabled_var);

    // Exporter switches: otlp keeps a signal, none alone drops it, and what
    // only other agents read (logs) is left alone.
    const Switch = struct { traces: ?[]const u8, metrics: ?[]const u8, want: ?[2]bool };
    for ([_]Switch{
        .{ .traces = "otlp", .metrics = "otlp", .want = .{ true, true } },
        .{ .traces = "none", .metrics = null, .want = .{ false, true } },
        .{ .traces = null, .metrics = " none ", .want = .{ true, false } },
        .{ .traces = "none,otlp", .metrics = "otlp,", .want = .{ true, true } },
        .{ .traces = "none", .metrics = "none", .want = null },
    }) |c| {
        var e = try env.clone(arena);
        try e.put("OTEL_LOGS_EXPORTER", "otlp");
        try e.put("OTEL_EXPORTER_OTLP_LOGS_ENDPOINT", "http://elsewhere:4318/v1/logs");
        if (c.traces) |v| try e.put(traces_exporter_var, v);
        if (c.metrics) |v| try e.put(metrics_exporter_var, v);
        const got = try fromEnv(arena, &e, &problem);
        if (c.want) |w| {
            try std.testing.expectEqual(w[0], got.?.traces);
            try std.testing.expectEqual(w[1], got.?.metrics);
        } else try std.testing.expectEqual(@as(?Config, null), got);
    }

    const Refusal = struct { name: []const u8, value: []const u8, says: []const u8 };
    for ([_]Refusal{
        .{ .name = protocol_var, .value = "grpc", .says = "only http/json" },
        .{ .name = "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", .value = "http://x", .says = "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT is not supported" },
        .{ .name = "OTEL_EXPORTER_OTLP_METRICS_HEADERS", .value = "k=v", .says = "OTEL_EXPORTER_OTLP_METRICS_HEADERS is not supported" },
        .{ .name = metrics_exporter_var, .value = "prometheus", .says = metrics_exporter_var ++ " names prometheus" },
        .{ .name = traces_exporter_var, .value = "otlp,console", .says = traces_exporter_var ++ " names console" },
        .{ .name = disabled_var, .value = "yes", .says = "true or false" },
        .{ .name = interval_var, .value = "0", .says = interval_var },
        .{ .name = headers_var, .value = "secret-token", .says = "entry 1 has no '='" },
        .{ .name = endpoint_var, .value = "ftp://collector", .says = endpoint_var },
        .{ .name = endpoint_var, .value = "http://[::1]:4318", .says = "IP literal" },
        .{ .name = endpoint_var, .value = "http://collector:4318", .says = "in the clear" },
    }) |r| {
        var bad = try env.clone(arena);
        try bad.put(r.name, r.value);
        try std.testing.expectError(error.Invalid, fromEnv(arena, &bad, &problem));
        try std.testing.expect(std.mem.indexOf(u8, problem, r.says) != null);
        // A header value is a secret and never reaches the message.
        try std.testing.expect(std.mem.indexOf(u8, problem, "secret-token") == null);
    }
}

test "a traceparent is taken only when the W3C spec says it is valid" {
    const p = traceparent("00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01").?;
    try std.testing.expectEqualStrings("0af7651916cd43dd8448eb211c80319c", &std.fmt.bytesToHex(p.trace_id, .lower));
    try std.testing.expectEqualStrings("b7ad6b7169203331", &std.fmt.bytesToHex(p.span_id, .lower));
    try std.testing.expect(p.sampled);
    try std.testing.expect(!traceparent("00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-00").?.sampled);
    // A later version may append fields after a dash. The ids and sampled
    // flag are still the ones spelled before the extra field: a parse that
    // read past the dash offset into the suffix would pass `!= null` while
    // parenting spans to the wrong trace.
    const later = traceparent("01-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01-extra").?;
    try std.testing.expectEqualStrings("0af7651916cd43dd8448eb211c80319c", &std.fmt.bytesToHex(later.trace_id, .lower));
    try std.testing.expectEqualStrings("b7ad6b7169203331", &std.fmt.bytesToHex(later.span_id, .lower));
    try std.testing.expect(later.sampled);
    try std.testing.expect(!traceparent("01-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-00-extra").?.sampled);
    for ([_][]const u8{
        "",
        "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01-extra",
        "ff-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01",
        "00-0AF7651916CD43DD8448EB211C80319C-b7ad6b7169203331-01",
        "00-00000000000000000000000000000000-b7ad6b7169203331-01",
        "00-0af7651916cd43dd8448eb211c80319c-0000000000000000-01",
        "00-0af7651916cd43dd8448eb211c80319c-b7ad6b716920333g-01",
        "00_0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01",
    }) |bad| try std.testing.expect(traceparent(bad) == null);
}

test "the hoisted explicit bounds spell exactly what the per-point loop printed" {
    try std.testing.expectEqualStrings("1,4,16,64,256,1024,4096,16384,65536,262144,1048576,4194304,16777216,67108864", token_bounds_json);
    try std.testing.expectEqualStrings("0.01,0.02,0.04,0.08,0.16,0.32,0.64,1.28,2.56,5.12,10.24,20.48,40.96,81.92", duration_bounds_json);
}

test "a non-finite or negative observation is dropped, never persisted" {
    var t: Telemetry = .{ .gpa = std.testing.allocator, .io = std.testing.io, .cfg = undefined, .client = undefined, .started_ns = 0 };
    defer {
        for (t.points.items) |p| {
            t.gpa.free(p.model);
            t.gpa.free(p.provider);
        }
        t.points.deinit(t.gpa);
    }
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), -1, -0.5 }) |bad| {
        t.observe(.duration, "", "model", "provider", "", bad);
    }
    try std.testing.expectEqual(@as(usize, 0), t.points.items.len);
    try std.testing.expectEqual(@as(usize, 5), t.dropped);
    t.observe(.duration, "", "model", "provider", "", -0.0);
    try std.testing.expectEqual(@as(usize, 1), t.points.items.len);
    try std.testing.expectEqual(@as(u64, 1), t.points.items[0].count);
    try std.testing.expectEqual(@as(f64, 0), t.points.items[0].sum);
    try std.testing.expectEqual(@as(f64, 0), t.points.items[0].min);
    // The fold keeps +0.0 bits (sign clear), not -0.0, in sum and min.
    try std.testing.expectEqual(@as(u64, 0), @as(u64, @bitCast(t.points.items[0].sum)));
    try std.testing.expectEqual(@as(u64, 0), @as(u64, @bitCast(t.points.items[0].min)));
}

test "histogram buckets, sum and extremes keep the scalar bits at the edges" {
    var t: Telemetry = .{ .gpa = std.testing.allocator, .io = std.testing.io, .cfg = undefined, .client = undefined, .started_ns = 0 };
    defer {
        for (t.points.items) |p| {
            t.gpa.free(p.model);
            t.gpa.free(p.provider);
        }
        t.points.deinit(t.gpa);
    }
    // A value on a bound lands in that bound's bucket (v <= b); the next
    // f64 past it lands in the next bucket; the smallest subnormal lands
    // in bucket 0. Durations are f64-native, so none of these is refused.
    t.observe(.duration, "", "model", "provider", "", 0.01);
    t.observe(.duration, "", "model", "provider", "", std.math.nextAfter(f64, 0.01, std.math.inf(f64)));
    t.observe(.duration, "", "model", "provider", "", 5e-324);
    try std.testing.expectEqual(@as(usize, 1), t.points.items.len);
    try std.testing.expectEqual(@as(u64, 3), t.points.items[0].count);
    try std.testing.expectEqual(@as(u64, 2), t.points.items[0].counts[0]);
    try std.testing.expectEqual(@as(u64, 1), t.points.items[0].counts[1]);
    // Sequential scalar sum (no reassociation): ((0.01 + next) + 5e-324).
    // 5e-324 is far below one ulp of the partial sum, so the third add
    // changes no bit; a regrouped or fused form would land elsewhere.
    try std.testing.expectEqual(0.01 + std.math.nextAfter(f64, 0.01, std.math.inf(f64)), t.points.items[0].sum);
    try std.testing.expectEqual(5e-324, t.points.items[0].min);
    try std.testing.expectEqual(std.math.nextAfter(f64, 0.01, std.math.inf(f64)), t.points.items[0].max);
    // Past the last duration bound lands in the overflow bucket, and a
    // second near-max observation saturates the sum at floatMax (never
    // inf, which is not a JSON number) while count and bucket still move.
    t.observe(.duration, "", "model", "provider", "", std.math.floatMax(f64));
    t.observe(.duration, "", "model", "provider", "", std.math.floatMax(f64));
    try std.testing.expectEqual(@as(u64, 5), t.points.items[0].count);
    try std.testing.expectEqual(@as(u64, 2), t.points.items[0].counts[duration_bounds.len]);
    try std.testing.expectEqual(std.math.floatMax(f64), t.points.items[0].sum);
    try std.testing.expectEqual(std.math.floatMax(f64), t.points.items[0].max);
}

test "a token count past exact f64 range is dropped, and a huge sum saturates" {
    var t: Telemetry = .{ .gpa = std.testing.allocator, .io = std.testing.io, .cfg = undefined, .client = undefined, .started_ns = 0 };
    defer {
        for (t.points.items) |p| {
            t.gpa.free(p.model);
            t.gpa.free(p.provider);
        }
        t.points.deinit(t.gpa);
    }
    // The next f64 past 2^53 and u64 max spelled as f64: neither is a
    // count any provider sent (2^53+1 itself has no f64 spelling -- it
    // rounds to 2^53 before `observe` ever sees it, which is why the
    // guard is on the value that arrives).
    t.observe(.tokens, "input", "model", "provider", "", std.math.nextAfter(f64, @as(f64, 9007199254740992.0), std.math.inf(f64)));
    t.observe(.tokens, "input", "model", "provider", "", @floatFromInt(std.math.maxInt(u64)));
    try std.testing.expectEqual(@as(usize, 0), t.points.items.len);
    try std.testing.expectEqual(@as(usize, 2), t.dropped);
    // Exactly 2^53 is representable and kept.
    t.observe(.tokens, "input", "model", "provider", "", 9007199254740992.0);
    try std.testing.expectEqual(@as(usize, 1), t.points.items.len);
    try std.testing.expectEqual(@as(f64, 9007199254740992), t.points.items[0].sum);
    // Two near-max durations would sum to inf, which is not a JSON number.
    t.observe(.duration, "", "model", "provider", "", std.math.floatMax(f64));
    t.observe(.duration, "", "model", "provider", "", std.math.floatMax(f64));
    try std.testing.expectEqual(@as(usize, 2), t.points.items.len);
    try std.testing.expectEqual(std.math.floatMax(f64), t.points.items[1].sum);
}

test "a reported token count past 2^53 never reaches the histogram as its rounded neighbour" {
    var t: Telemetry = .{ .gpa = std.testing.allocator, .io = std.testing.io, .cfg = .{
        .traces_url = "",
        .metrics_url = "",
        .headers = &.{},
        .interval_ms = 0,
        .resource = "",
        .parent = null,
        .traces = false,
        .metrics = true,
    }, .client = undefined, .started_ns = 0 };
    defer {
        for (t.points.items) |p| {
            t.gpa.free(p.model);
            t.gpa.free(p.provider);
        }
        t.points.deinit(t.gpa);
    }
    const uri = std.Uri.parse("https://example.test/v1") catch unreachable;
    // 2^53+1 sent by a provider: `@floatFromInt` rounds it to 2^53 before
    // `observe` could refuse it, so the refusal has to happen on the u64.
    // The duration point always lands; no token point may appear.
    var over: chat.ChatResult = .{ .prompt_tokens = 9007199254740993, .prompt_reported = true, .completion_tokens = std.math.maxInt(u64), .completion_reported = true };
    defer over.deinit(std.testing.allocator);
    // Start at the real clock, not 0: a 0 start makes the duration gap a
    // whole epoch of nanoseconds, which the integer-domain guard in
    // `chatRequest` now drops -- and this case is about token counts.
    t.chatRequest(Telemetry.now(t.io), "model", uri, &over, null);
    try std.testing.expectEqual(@as(usize, 1), t.points.items.len);
    try std.testing.expectEqual(Metric.duration, t.points.items[0].metric);
    // Both refusals are counted, like every other drop: an uncounted
    // refusal leaves `dropped` naming no loss, so the wire carries a
    // histogram that silently omits the two counts it refused.
    try std.testing.expectEqual(@as(usize, 2), t.dropped);
    // Exactly 2^53 is representable and kept.
    var exact: chat.ChatResult = .{ .prompt_tokens = 9007199254740992, .prompt_reported = true };
    defer exact.deinit(std.testing.allocator);
    t.chatRequest(Telemetry.now(t.io), "model", uri, &exact, null);
    var found = false;
    for (t.points.items) |p| {
        if (p.metric == .tokens and std.mem.eql(u8, p.token_type, "input")) {
            found = true;
            try std.testing.expectEqual(@as(f64, 9007199254740992), p.sum);
        }
    }
    try std.testing.expect(found);
}

test "a backwards clock step drops the duration instead of booking 0s" {
    var t: Telemetry = .{ .gpa = std.testing.allocator, .io = std.testing.io, .cfg = .{
        .traces_url = "",
        .metrics_url = "",
        .headers = &.{},
        .interval_ms = 0,
        .resource = "",
        .parent = null,
        .traces = false,
        .metrics = true,
    }, .client = undefined, .started_ns = 0 };
    defer {
        for (t.points.items) |p| {
            t.gpa.free(p.model);
            t.gpa.free(p.provider);
        }
        t.points.deinit(t.gpa);
    }
    const uri = std.Uri.parse("https://example.test/v1") catch unreachable;
    // A stamp at the far end of the real clock's range, after any `now`
    // a run reaches: the gap is negative whatever the host clock reads.
    // The old clamp recorded this as a 0s duration, indistinguishable
    // from an instant reply; dropping it leaves no duration point and
    // counts the loss where a reader of the export can see it.
    const far_future: i96 = @as(i96, 1) << 94;
    var result: chat.ChatResult = .{};
    defer result.deinit(std.testing.allocator);
    t.chatRequest(far_future, "model", uri, &result, null);
    try std.testing.expectEqual(@as(usize, 0), t.points.items.len);
    try std.testing.expectEqual(@as(usize, 1), t.dropped);

    // The forward twin: a stamp at the far past end makes a gap past
    // f64's exact range whatever the host clock reads. Booking it would
    // record a rounded duration no run took; dropping it counts the
    // loss the same way, in the integer domain.
    const far_past: i96 = -(@as(i96, 1) << 94);
    t.chatRequest(far_past, "model", uri, &result, null);
    try std.testing.expectEqual(@as(usize, 0), t.points.items.len);
    try std.testing.expectEqual(@as(usize, 2), t.dropped);
}

test "writeSpan spells the trace id start spelled, for every span" {
    const alloc = std.testing.allocator;
    var t: Telemetry = .{ .gpa = alloc, .io = std.testing.io, .cfg = .{
        .traces_url = "",
        .metrics_url = "",
        .headers = &.{},
        .interval_ms = 0,
        .resource = "",
        .parent = null,
        .traces = true,
        .metrics = false,
    }, .client = undefined, .started_ns = 0, .root_id = .{ 1, 1, 1, 1, 1, 1, 1, 1 } };
    defer t.spans.deinit(alloc);
    defer t.span_scratch.deinit(alloc);
    // Hand-built here, as the tests above build it, so `start` never ran:
    // the hex is spelled the way `start` now spells it, and two spans must
    // carry those same 32 bytes rather than a re-hex of an id nobody kept.
    const spelling = "0af7651916cd43dd8448eb211c80319c";
    try std.testing.expectEqual(@as(usize, 32), spelling.len);
    @memcpy(t.trace_id_hex[0..spelling.len], spelling);
    const id: [8]u8 = .{ 0xb7, 0xad, 0x6b, 0x71, 0x69, 0x20, 0x33, 0x31 };
    t.record(id, t.root_id, "one", .internal, 0, &.{}, null);
    t.record(id, t.root_id, "two", .internal, 0, &.{}, null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, t.spans.items, spelling));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, t.spans.items, "b7ad6b7169203331"));
}

test "the root span is recorded once, by whichever caller reaches it first" {
    const alloc = std.testing.allocator;
    var t: Telemetry = .{ .gpa = alloc, .io = std.testing.io, .cfg = .{
        .traces_url = "",
        .metrics_url = "",
        .headers = &.{},
        .interval_ms = 0,
        .resource = "",
        .parent = null,
        .traces = true,
        .metrics = false,
    }, .client = undefined, .started_ns = 0, .root_id = .{ 1, 1, 1, 1, 1, 1, 1, 1 } };
    defer t.spans.deinit(alloc);
    defer t.span_scratch.deinit(alloc);
    // The tick on a signal and `finish` at exit both reach `endRoot`; called
    // one after the other here they are the two orderings of that race, and
    // recording the root twice is the interleaving the claim under `mutex`
    // refuses. One root, with the first failure standing.
    t.fail("StreamError");
    t.endRoot();
    t.endRoot();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, t.spans.items, "invoke_agent microagent"));
    try std.testing.expect(std.mem.indexOf(u8, t.spans.items, "StreamError") != null);
}

test "providers are named by a known host, and any other host as itself" {
    try std.testing.expectEqualStrings("openrouter", providerName("openrouter.ai"));
    try std.testing.expectEqualStrings("deepseek", providerName("api.deepseek.com"));
    try std.testing.expectEqualStrings("openai", providerName("api.openai.com"));
    try std.testing.expectEqualStrings("opencode", providerName("opencode.ai"));
    try std.testing.expectEqualStrings("opencode", providerName("OPENCODE.AI"));
    try std.testing.expectEqualStrings("127.0.0.1", providerName("127.0.0.1"));
    try std.testing.expectEqualStrings("notopenrouter.ai", providerName("notopenrouter.ai"));
    // A known host as a leading label of someone else's domain is not that provider.
    try std.testing.expectEqualStrings("openrouter.ai.evil.example", providerName("openrouter.ai.evil.example"));
}
