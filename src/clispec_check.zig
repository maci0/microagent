//! Drives the microagent binary. The unit tests cannot supply a real argv to
//! `main`, so this is the check that schema, `-o json`, and a JSON-mode failure
//! go through the entry point.

const std = @import("std");
const builtin = @import("builtin");

pub fn main(minimal: std.process.Init.Minimal) !void {
    const gpa = std.heap.smp_allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded: std.Io.Threaded = .init(gpa, .{
        .argv0 = .init(minimal.args),
        .environ = minimal.environ,
    });
    defer threaded.deinit();
    const io = threaded.io();

    var it = minimal.args.iterate();
    _ = it.next();
    const bin = it.next() orelse {
        std.debug.print("clispec_check: missing microagent path\n", .{});
        return error.MissingBinary;
    };

    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");

    const schema = try run(gpa, io, bin, &.{"schema"}, &env);
    try expectExit(schema, 0);
    const root = try parseObject(arena, schema.stdout);
    try expectStr(root, "clispec", "0.3");
    try expectStr(root, "name", "microagent");
    const version = try fieldStr(root, "version");
    const output = try fieldObj(root, "output");
    try expectStr(output, "tty", "text");
    try expectStr(output, "piped", "text");
    try expectOutputArg(root);
    const commands = try fieldArr(root, "commands");
    if (commands.items.len == 0) return error.EmptyCommands;
    try expectErrors(root);

    for ([_][]const u8{ "update", "upgrade" }) |name| {
        const filtered = try run(gpa, io, bin, &.{ "schema", name }, &env);
        try expectExit(filtered, 0);
        const one = try parseObject(arena, filtered.stdout);
        const one_cmds = try fieldArr(one, "commands");
        if (one_cmds.items.len != 1) return error.FilterMissed;
        const update_cmd = switch (one_cmds.items[0]) {
            .object => |o| o,
            else => return error.NotObject,
        };
        try expectStr(update_cmd, "name", name);
    }

    const update_help = try run(gpa, io, bin, &.{ "update", "--help" }, &env);
    try expectExit(update_help, 0);
    for ([_][]const []const u8{ &.{ "upgrade", "--help" }, &.{ "help", "upgrade" } }) |args| {
        const alias_help = try run(gpa, io, bin, args, &env);
        try expectExit(alias_help, 0);
        if (!std.mem.eql(u8, update_help.stdout, alias_help.stdout)) return error.UpdateAliasHelp;
    }

    const missing = try run(gpa, io, bin, &.{ "schema", "nope" }, &env);
    try expectExit(missing, 2);
    if (startsJson(lastLine(missing.stderr))) return error.TextModeWasJson;

    const version_text = try run(gpa, io, bin, &.{ "-o", "text", "--version" }, &env);
    try expectExit(version_text, 0);
    // The text line names the build mode: a figure taken from this binary is
    // comparable only once the mode that produced it travels with it.
    const mode_text = switch (builtin.mode) {
        .debug => "Debug",
        .small => "ReleaseSmall",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
    };
    const want = try arena.print("microagent {s} ({s})\n", .{ version, mode_text });
    if (!std.mem.eql(u8, version_text.stdout, want)) return error.TextVersion;
    if (startsJson(version_text.stdout)) return error.TextModeWasJson;

    const version_json = try run(gpa, io, bin, &.{ "--output=json", "--version" }, &env);
    try expectExit(version_json, 0);
    const ver = try parseObject(arena, version_json.stdout);
    try expectStr(ver, "name", "microagent");
    try expectStr(ver, "version", version);
    try expectStr(ver, "optimize", mode_text);
    if (ver.get("items") != null) return error.VersionWasCollection;

    const acp_help = try run(gpa, io, bin, &.{ "acp", "--help" }, &env);
    try expectExit(acp_help, 0);
    const global_help = try run(gpa, io, bin, &.{ "-o", "json", "help", "acp" }, &env);
    try expectExit(global_help, 0);
    if (!std.mem.eql(u8, acp_help.stdout, global_help.stdout)) return error.AcpHelp;
    if (std.mem.indexOfScalar(u8, global_help.stdout, 0x1b) != null) return error.AnsiInPipedHelp;

    for ([_][]const []const u8{
        &.{ "-o", "json", "acp", "--version" },
        &.{ "-o", "json", "setup", "--version" },
    }) |args| {
        const result = try run(gpa, io, bin, args, &env);
        try expectExit(result, 0);
        if (!std.mem.eql(u8, result.stdout, version_json.stdout)) return error.VersionMismatch;
    }

    for ([_][]const []const u8{
        &.{ "-o", "json", "--nope" },
        &.{ "-o", "json", "acp", "--nope" },
        &.{ "-o", "json", "setup", "--nope" },
        &.{ "-o", "json", "update", "--nope" },
        &.{ "-o", "json", "upgrade", "--nope" },
        &.{ "-o", "json", "schema", "nope" },
        &.{ "-o", "json", "--output=invalid" },
    }) |args| {
        const bad = try run(gpa, io, bin, args, &env);
        try expectExit(bad, 2);
        if (bad.stdout.len != 0) return error.ErrorOnStdout;
        const envelope = try parseObject(arena, lastLine(bad.stderr));
        const err_obj = try fieldObj(envelope, "error");
        try expectStr(err_obj, "kind", "usage");
        if ((try fieldStr(err_obj, "message")).len == 0) return error.EmptyMessage;
    }

    // A configuration error's hint names the option the message says is wrong,
    // not the API key every config error used to point at.
    for ([_][]const []const u8{
        &.{ "-o", "json", "--api-key", "k", "--base-url", "not a url", "hi" },
        &.{ "-o", "json", "--api-key", "k", "hi" },
    }) |args| {
        const bad = try run(gpa, io, bin, args, &env);
        try expectExit(bad, 2);
        if (bad.stdout.len != 0) return error.ErrorOnStdout;
        const envelope = try parseObject(arena, lastLine(bad.stderr));
        const err_obj = try fieldObj(envelope, "error");
        try expectStr(err_obj, "kind", "config");
        if (std.mem.indexOf(u8, try fieldStr(err_obj, "hint"), "base url") == null) return error.WrongHint;
    }
}

fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    bin: []const u8,
    args: []const []const u8,
    env: *const std.process.Environ.Map,
) !std.process.RunResult {
    // One allocation sized for bin+args, instead of append/appendSlice
    // growing (and reallocating) from empty on every spawned check.
    const argv = try gpa.alloc([]const u8, args.len + 1);
    defer gpa.free(argv);
    argv[0] = bin;
    @memcpy(argv[1..], args);
    return std.process.run(gpa, io, .{
        .argv = argv,
        .environ_map = env,
    });
}

fn expectExit(result: std.process.RunResult, code: u8) !void {
    if (result.term != .exited or result.term.exited != code) {
        std.debug.print("exit {any}, want {d}\nstdout: {s}\nstderr: {s}\n", .{ result.term, code, result.stdout, result.stderr });
        return error.Exit;
    }
}

fn parseObject(arena: std.mem.Allocator, bytes: []const u8) !std.json.ObjectMap {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return error.NotJson;
    return switch (value) {
        .object => |o| o,
        else => error.NotObject,
    };
}

fn fieldStr(obj: std.json.ObjectMap, name: []const u8) ![]const u8 {
    return switch (obj.get(name) orelse return error.MissingField) {
        .string => |s| s,
        else => error.NotString,
    };
}

fn expectStr(obj: std.json.ObjectMap, name: []const u8, want: []const u8) !void {
    const got = try fieldStr(obj, name);
    if (!std.mem.eql(u8, got, want)) return error.Field;
}

fn fieldObj(obj: std.json.ObjectMap, name: []const u8) !std.json.ObjectMap {
    return switch (obj.get(name) orelse return error.MissingField) {
        .object => |o| o,
        else => error.NotObject,
    };
}

fn fieldArr(obj: std.json.ObjectMap, name: []const u8) !std.json.Array {
    return switch (obj.get(name) orelse return error.MissingField) {
        .array => |a| a,
        else => error.NotArray,
    };
}

fn expectOutputArg(root: std.json.ObjectMap) !void {
    const args = try fieldArr(root, "global_args");
    for (args.items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const name = fieldStr(obj, "name") catch continue;
        if (!std.mem.eql(u8, name, "--output")) continue;
        try expectStr(obj, "default", "auto");
        const values = try fieldArr(obj, "enum");
        var saw_json = false;
        for (values.items) |value| {
            if (value == .string and std.mem.eql(u8, value.string, "json")) saw_json = true;
        }
        if (!saw_json) return error.OutputEnum;
        return;
    }
    return error.MissingOutput;
}

fn expectErrors(root: std.json.ObjectMap) !void {
    const errs = try fieldArr(root, "errors");
    var usage = false;
    var failure = false;
    for (errs.items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => return error.NotObject,
        };
        const kind = try fieldStr(obj, "kind");
        const code = switch (obj.get("exit_code") orelse return error.MissingField) {
            .integer => |n| n,
            else => return error.NotInteger,
        };
        if (std.mem.eql(u8, kind, "usage")) {
            usage = true;
            if (code != 2) return error.UsageCode;
        }
        if (std.mem.eql(u8, kind, "failure")) {
            failure = true;
            if (code != 1) return error.FailureCode;
        }
    }
    if (!usage or !failure) return error.MissingKind;
}

fn lastLine(s: []const u8) []const u8 {
    var t = s;
    while (t.len > 0 and (t[t.len - 1] == '\n' or t[t.len - 1] == '\r')) t = t[0 .. t.len - 1];
    if (std.mem.lastIndexOfScalar(u8, t, '\n')) |i| return t[i + 1 ..];
    return t;
}

fn startsJson(s: []const u8) bool {
    return s.len > 0 and s[0] == '{';
}
