//! Interactive configuration using the same template and parser as an agent run.
const std = @import("std");
const build_options = @import("build_options");
const chat = @import("chat.zig");
const config = @import("config.zig");
const mcp = @import("mcp.zig");
const net = @import("net.zig");

pub const usage = chat.coldBytes(
    "usage: microagent setup [--config <file>]\n" ++
        "Create a missing config from the embedded template, then configure it interactively.\n" ++
        "Uses --config, MICROAGENT_CONFIG, or ~/.microagent/config.toml.\n" ++
        "Enter keeps the current value; '-' clears a text setting. EOF cancels edits.\n" ++
        "Questions appear on a terminal. With redirected stdin, supply the answers in order.\n" ++
        "  -h, --help     this text\n" ++
        "  -V, --version  version\n" ++
        "  -o, --output   auto, text, or json; json prints one result (changed, path)\n",
);

const template_extra = chat.coldBytes(blk: {
    @setEvalBranchQuota(200_000);
    const template = build_options.config_template;
    const key = "system_prompt_extra = '''";
    const at = std.mem.indexOf(u8, template, key) orelse break :blk "";
    const body = template[at + key.len ..];
    const end = std.mem.indexOf(u8, body, "'''") orelse break :blk "";
    const text = body[0..end];
    break :blk if (std.mem.startsWith(u8, text, "\n")) text[1..] else text;
});

/// The template's stock `system_prompt_extra`, as the literal block it is
/// spelled with in `config.example.toml`: the text between the opening
/// triple quotes and their closing triple quotes, leading newline
/// dropped, which is what the config reader takes for that spelling (a
/// literal multiline string: no escapes to decode). Reading it directly
/// keeps the wizard from parsing the whole embedded template -- every
/// list it declares, allocated only to reach one string -- when the
/// addendum is the one value asked of it; the test at the end of this
/// file pins the two spellings equal. No block, no addendum.
pub fn templateExtra() []const u8 {
    return template_extra;
}

pub fn configArg(argv: []const []const u8) ![]const u8 {
    if (argv.len == 0) return "";
    if (argv.len == 2 and std.mem.eql(u8, argv[0], "--config") and argv[1].len != 0) return argv[1];
    if (argv.len == 1 and std.mem.startsWith(u8, argv[0], "--config=") and argv[0].len > "--config=".len)
        return argv[0]["--config=".len..];
    return error.InvalidArguments;
}

// The empty answer is the caller asking for the default path, so it may come
// from no arguments and from nothing else: `--config=` or `--config ""` naming
// no file has to refuse, since answering `""` there would let `configSource`
// fall back to MICROAGENT_CONFIG or HOME and setup would edit that file while
// the operator believes they named one. Both spellings of a named file, the
// one-byte name beside the prefix, and every shape that names none or names
// one twice are pinned here because this module otherwise has no test at all
// and the CLI checks only reach the two happy spellings.
test "setup takes its config from no flag, or only from a named file" {
    try std.testing.expectEqualStrings("", try configArg(&.{}));
    try std.testing.expectEqualStrings("c.toml", try configArg(&.{ "--config", "c.toml" }));
    try std.testing.expectEqualStrings("c.toml", try configArg(&.{"--config=c.toml"}));
    try std.testing.expectEqualStrings("x", try configArg(&.{"--config=x"}));
    // A value that itself starts with the prefix is the file's name, whole.
    try std.testing.expectEqualStrings("--config=y", try configArg(&.{"--config=--config=y"}));
    // A value with a space in it is one argument, and is taken as spelled.
    try std.testing.expectEqualStrings("my config.toml", try configArg(&.{ "--config", "my config.toml" }));

    try std.testing.expectError(error.InvalidArguments, configArg(&.{""}));
    try std.testing.expectError(error.InvalidArguments, configArg(&.{"c.toml"}));
    try std.testing.expectError(error.InvalidArguments, configArg(&.{"--config"}));
    try std.testing.expectError(error.InvalidArguments, configArg(&.{ "--config", "" }));
    try std.testing.expectError(error.InvalidArguments, configArg(&.{"--config="}));
    try std.testing.expectError(error.InvalidArguments, configArg(&.{ "--config", "a.toml", "b.toml" }));
    try std.testing.expectError(error.InvalidArguments, configArg(&.{ "--config=a.toml", "b.toml" }));
    try std.testing.expectError(error.InvalidArguments, configArg(&.{ "--config", "a.toml", "--config=b.toml" }));
    try std.testing.expectError(error.InvalidArguments, configArg(&.{ "--conf", "a.toml" }));
    try std.testing.expectError(error.InvalidArguments, configArg(&.{"--configx=a.toml"}));
    try std.testing.expectError(error.InvalidArguments, configArg(&.{ "--unknown", "a.toml" }));
    try std.testing.expectError(error.InvalidArguments, configArg(&.{ "--confi", "a.toml" }));
}

/// The terminal settings `answer` saves while a secret is hidden, read by
/// `cancelKeyInput` when SIGINT/SIGTERM arrives. The ready flag is atomic and
/// is stored only after the copy is complete, so the handler never reads a
/// torn `termios` if the signal lands between the copy and the handler
/// install below: it sees either not-ready (nothing to restore yet -- ECHO is
/// untouched at that point) or the whole saved value. Copying a whole struct
/// through an atomic is not offered, so the plain slot is published by the
/// release/acquire pair on `key_terminal_ready`, the same way `select`
/// publishes `json_mode` in clispec.zig.
var key_terminal: std.posix.termios = undefined;
var key_terminal_ready: std.atomic.Value(bool) = .init(false);

fn cancelKeyInput(_: std.posix.SIG) callconv(.c) void {
    if (key_terminal_ready.load(.acquire)) std.posix.tcsetattr(std.Io.File.stdin().handle, .NOW, key_terminal) catch {};
    // `answer` blocks SIGINT/SIGTERM in this handler's mask, so a second
    // signal stays pending rather than re-entering this body while the
    // first is still restoring the terminal. On the shipped targets
    // `std.process.exit` is already a bare syscall exit here (no libc
    // on Linux, where it is `exit_group`; `_exit` on macOS), so this
    // call takes no lock the interrupted thread could hold.
    std.process.exit(130);
}

const Wizard = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    reader: *std.Io.Reader,
    interactive: bool,
    text: []const u8,

    fn answer(self: *Wizard, label: []const u8, current: []const u8, secret: bool) ![]const u8 {
        // Never echo a key at a terminal. Pipes need no terminal settings.
        const terminal = if (secret and self.interactive) std.posix.tcgetattr(std.Io.File.stdin().handle) catch |err| switch (err) {
            error.NotATerminal => null,
            else => return err,
        } else null;
        var old_int: std.posix.Sigaction = undefined;
        var old_term: std.posix.Sigaction = undefined;
        if (terminal) |saved| {
            key_terminal = saved;
            key_terminal_ready.store(true, .release);
            // Block both signals this handler serves for its duration:
            // with an empty mask a TERM arriving during the INT handler
            // (or a second INT) re-enters `cancelKeyInput` on the same
            // thread and restores/exits concurrently with the first
            // entry. Blocked, the second signal stays pending and is
            // discarded when the handler exits.
            var mask = std.posix.sigemptyset();
            std.posix.sigaddset(&mask, .INT);
            std.posix.sigaddset(&mask, .TERM);
            const action: std.posix.Sigaction = .{ .handler = .{ .handler = cancelKeyInput }, .mask = mask, .flags = 0 };
            std.posix.sigaction(.INT, &action, &old_int);
            std.posix.sigaction(.TERM, &action, &old_term);
        }
        defer if (terminal) |saved| {
            std.posix.tcsetattr(std.Io.File.stdin().handle, .NOW, saved) catch {};
            std.posix.sigaction(.INT, &old_int, null);
            std.posix.sigaction(.TERM, &old_term, null);
            key_terminal_ready.store(false, .release);
            net.writeErr(self.io, "\n");
        };
        if (terminal) |saved| {
            var hidden = saved;
            hidden.lflag.ECHO = false;
            try std.posix.tcsetattr(std.Io.File.stdin().handle, .NOW, hidden);
        }
        if (self.interactive) net.note(self.io, self.arena, "{s} [{s}]: ", .{ label, if (secret) (if (current.len == 0) "unset" else "set; hidden") else chat.safeTextAll(self.arena, current) });
        const line = (try self.reader.takeDelimiter('\n')) orelse return error.SetupCancelled;
        const value = net.trimEnvValue(line);
        if (!std.unicode.utf8ValidateSlice(value) or net.hasHeaderControlBytes(value)) return error.InvalidInput;
        return try self.arena.dupe(u8, value);
    }

    fn yes(self: *Wizard, label: []const u8, current: bool) !bool {
        while (true) {
            const value = try self.answer(label, if (current) "Y/n" else "y/N", false);
            if (value.len == 0) return current;
            if (std.ascii.eqlIgnoreCase(value, "y") or std.ascii.eqlIgnoreCase(value, "yes")) return true;
            if (std.ascii.eqlIgnoreCase(value, "n") or std.ascii.eqlIgnoreCase(value, "no")) return false;
            net.writeErr(self.io, "Answer yes or no.\n");
        }
    }

    fn set(self: *Wizard, table: []const u8, key: []const u8, value: ?[]const u8) !void {
        self.text = try config.setValue(self.arena, self.text, table, key, value);
    }

    fn string(self: *Wizard, table: []const u8, key: []const u8, label: []const u8, current: []const u8, url: bool, secret: bool) !void {
        while (true) {
            var value = try self.answer(label, current, secret);
            if (value.len == 0) return;
            if (std.mem.eql(u8, value, "-")) value = "";
            if (url and value.len != 0 and !mcp.validUrl(value)) {
                net.writeErr(self.io, "Use an HTTPS URL or HTTP on loopback, without embedded credentials.\n");
                continue;
            }
            if (std.mem.eql(u8, key, "api_key_env") and value.len != 0 and !mcp.validEnvName(value)) {
                net.writeErr(self.io, "Use an environment variable name containing letters, digits and underscores.\n");
                continue;
            }
            // JSON basic-string escapes are also accepted by the config reader.
            var quoted: std.Io.Writer.Allocating = .init(self.arena);
            try chat.writeJsonString(&quoted.writer, value);
            try self.set(table, key, quoted.written());
            return;
        }
    }

    fn listFeature(self: *Wizard, key: []const u8, label: []const u8, current: ?[]const []const u8) !void {
        const enabled = current == null or current.?.len != 0;
        const wanted = try self.yes(label, enabled);
        if (wanted != enabled) try self.set("", key, if (wanted) null else "[]");
    }

    fn questions(self: *Wizard, default_model: []const u8, cfg: config.Config) !void {
        try self.string("", "base_url", "Provider API base URL", cfg.base_url, true, false);
        try self.string("", "model", "Model", if (cfg.model.len == 0) default_model else cfg.model, false, false);
        if (self.interactive) net.writeErr(self.io, "API key is stored in this file; leave blank to keep it or use MICROAGENT_API_KEY.\n");
        try self.string("", "api_key", "API key", cfg.api_key, false, true);
        const style = cfg.system_prompt_extra.len != 0;
        if (try self.yes("Enable the system prompt addendum (template: terse prose, minimal code)?", style) != style) {
            const extra = templateExtra();
            var quoted: std.Io.Writer.Allocating = .init(self.arena);
            try chat.writeJsonString(&quoted.writer, if (style) "" else extra);
            try self.set("", "system_prompt_extra", quoted.written());
        }
        try self.listFeature("agents_files", "Read repository instructions?", cfg.agents_files);
        try self.listFeature("skills", "Enable skills?", cfg.skills);
        const sandbox = try self.yes("Enable workspace sandbox?", cfg.sandbox.enabled);
        if (sandbox != cfg.sandbox.enabled) try self.set("sandbox", "enabled", if (sandbox) "true" else "false");

        var disabled = cfg.disabled_tools;
        const tools = chat.tools();
        // Kept in step with `disabled` below, so the check inside the
        // loop reads a maintained count rather than recounting the set
        // on every answer, and the closing test reads the same figure.
        var disabled_count: isize = @intCast(disabled.count());
        const tools_len: isize = @intCast(tools.len);
        for (tools) |builtin_tool| {
            const was_disabled = disabled.contains(builtin_tool);
            const label = try self.arena.print("Enable {s} tool?", .{@tagName(builtin_tool)});
            const enabled = enabled: while (true) {
                const wanted = try self.yes(label, !was_disabled);
                if (!wanted and !was_disabled and disabled_count + 1 == tools_len) {
                    net.writeErr(self.io, "At least one built-in tool must stay enabled.\n");
                    continue;
                }
                break :enabled wanted;
            };
            if (enabled == was_disabled) {
                try self.set(try self.arena.print("tools.{s}", .{@tagName(builtin_tool)}), "enabled", if (enabled) "true" else "false");
                disabled.setPresent(builtin_tool, !enabled);
                disabled_count += if (enabled) -@as(isize, @intFromBool(was_disabled)) else @as(isize, 1);
            }
        }
        if (disabled_count == tools_len) return error.AllToolsDisabled;
        net.writeErr(self.io, "Remote tools send queries to their configured endpoints when called.\n");
        for (std.enums.values(mcp.Preset)) |preset| {
            const setting = cfg.presets.get(preset);
            const table = try self.arena.print("tools.{s}", .{@tagName(preset)});
            const label = try self.arena.print("Enable {s} remote tools?", .{@tagName(preset)});
            const enabled = try self.yes(label, setting.enabled);
            if (enabled != setting.enabled) try self.set(table, "enabled", if (enabled) "true" else "false");
            if (enabled) {
                try self.string(table, "url", "  API endpoint", if (setting.url.len != 0) setting.url else preset.url(), true, false);
                try self.string(table, "api_key_env", "  API key environment variable (optional)", setting.api_key_env, false, false);
            }
        }
    }
};

/// Two `microagent setup` processes saving the same config cannot both
/// pass the unchanged-file check and then overwrite each other: the reread
/// before the save is a compare, not a lock, and the window between that
/// reread and the rename that publishes the wizard's text is where a second
/// save's bytes (and the first save's `<path>.bak`, written from the same
/// `original`) would be lost without a trace. The reread-to-rename section
/// in `run` therefore runs under an exclusive advisory lock, held until the
/// rename and its directory flush are done, non-blocking so a second setup
/// refuses at once instead of waiting on a prompt the holder may never
/// answer. Advisory only: a writer that never takes it can still rename,
/// but every setup of this tool takes it, which is the race here. A crashed
/// holder loses the lock with its file descriptor, so a later setup is
/// never wedged by a stale lock.
///
/// The lock is taken on the config file itself, opened through the caller's
/// spelling, never on a sibling named from that spelling (`<path>.setup-lock`):
/// a sibling keys the lock to the name, not the file, so two setups naming
/// one config through different spellings -- a symlink and its target, a
/// relative and an absolute path -- take locks on different files, both
/// proceed past the reread, and the second rename silently replaces the
/// first. Opening the config follows the spelling to the one inode every
/// spelling names, so every setup of that file contends on one lock. The
/// holder saves by rename, which replaces the name while the lock stays on
/// the old inode: a setup that opens the name after that rename locks the
/// new inode uncontended, but its reread then compares against the bytes
/// the first save published and refuses, which is the same refusal the
/// contended path gives -- no save built on replaced bytes lands either way.
/// Keep one owner-only copy of the config a save replaces, beside it as
/// `<path>.bak`. Best-effort: a copy that cannot be kept costs the way back,
/// never the save, so failure is named on stderr and reported as `false`
/// rather than propagated. `writeFileAtomic` carries an existing
/// destination's mode over, so a loose pre-existing `.bak` is tightened
/// before the write and a fresh one is created owner-only first (and
/// tightened again after the write), the way the config itself is
/// tightened in `run`.
fn keepRollbackCopy(io: std.Io, arena: std.mem.Allocator, path: []const u8, original: []const u8) !bool {
    const bak = try arena.print("{s}.bak", .{path});
    var kept = true;
    // `writeFileAtomic` carries the destination's mode over, so a `bak` left by
    // an older save, a hand copy, or a umask-default create carries its old,
    // looser mode (0644 observed) onto bytes holding the previous api_key.
    // Tighten before the write, as the config itself is tightened in `run`, and
    // fail the copy (not the save) when the tighten fails: a readable rollback
    // is not kept as a way back. A first `bak` has no mode to tighten, and
    // the tighten after the write would leave the renamed copy readable
    // (0644) until it runs -- another local process can open it in that
    // window -- so create it owner-only first instead: the writer then
    // carries 0600 onto the first copy from the start, and this whole
    // section runs under the save lock in `run`, so no second setup races
    // the create.
    {
        var placeholder = std.Io.Dir.cwd().createFile(io, bak, .{ .read = true, .truncate = false, .permissions = .fromMode(0o600) }) catch |err| blk: {
            net.note(io, arena, "microagent: the previous config could not be kept beside {s} ({s}); no rollback copy\n", .{ chat.safeTextAll(arena, path), @errorName(err) });
            kept = false;
            break :blk null;
        };
        if (placeholder) |*file| file.close(io);
    }
    if (kept) std.Io.Dir.cwd().setFilePermissions(io, bak, .fromMode(0o600), .{}) catch |err| {
        net.note(io, arena, "microagent: the previous config could not be kept beside {s} ({s}); no rollback copy\n", .{ chat.safeTextAll(arena, path), @errorName(err) });
        kept = false;
    };
    if (kept) net.writeFileAtomic(io, std.Io.Dir.cwd(), bak, original) catch |err| {
        net.note(io, arena, "microagent: the previous config could not be kept beside {s} ({s}); no rollback copy\n", .{ chat.safeTextAll(arena, path), @errorName(err) });
        kept = false;
    };
    // The pre-create above already tightens a first `bak` before the
    // writer can publish it; tighten again after the write, so a copy
    // whose writer carried a looser mode over is still refused a readable
    // rollback rather than kept as one.
    if (kept) std.Io.Dir.cwd().setFilePermissions(io, bak, .fromMode(0o600), .{}) catch |err| {
        net.note(io, arena, "microagent: the previous config beside {s} could not be kept private ({s}); no rollback copy\n", .{ chat.safeTextAll(arena, path), @errorName(err) });
        kept = false;
    };
    if (kept) net.note(io, arena, "Previous config kept beside it: {s}\n", .{chat.safeTextAll(arena, bak)});
    return kept;
}

pub fn run(io: std.Io, arena: std.mem.Allocator, path: []const u8, default_model: []const u8, max_bytes: usize) !bool {
    const original = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_bytes));
    // Parsed once here and handed to the wizard, whose questions read the
    // same value: parsing the same bytes a second time in `questions`
    // re-read every line and re-allocated every list the first parse had
    // already built, for a value that had not moved between the two.
    const cfg = config.parse(arena, original);
    if (cfg.problem != null or cfg.tool_problem != null) return error.InvalidConfig;
    const interactive = std.Io.File.stdin().isTty(io) catch false;
    if (interactive) net.note(io, arena, "Config: {s}\nEnter keeps current values; '-' clears text. EOF cancels edits.\n", .{chat.safeTextAll(arena, path)});
    var buffer: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(io, &buffer);
    var wizard: Wizard = .{ .io = io, .arena = arena, .reader = &input.interface, .interactive = interactive, .text = original };
    try wizard.questions(default_model, cfg);
    const result = config.parse(arena, wizard.text);
    if (result.problem != null or result.tool_problem != null or wizard.text.len > max_bytes) return error.InvalidConfig;
    // The final reread-and-save section, under the lock on the config
    // itself above: without it two setups answering the same questions
    // read the same file, reread the same file, and rename over each
    // other, the second save silently replacing the first and both
    // `<path>.bak` copies holding the bytes neither save replaced.
    // Non-blocking, so a second setup refuses at once instead of waiting
    // on a lock whose holder is saving for the same seconds it is: the
    // operator re-runs it against the config the first save left, which is
    // the answer the reread below gives for a save that already landed.
    // Opening the config follows any spelling -- symlink, relative, hard
    // link -- to the one inode every setup of this file contends on, where
    // a `<path>.setup-lock` sibling would give each spelling its own
    // uncontended lock file.
    var setup_lock = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch |err| switch (err) {
        error.FileNotFound => return error.ConfigChangedDuringSetup,
        else => |e| return e,
    };
    defer setup_lock.close(io);
    const locked = setup_lock.tryLock(io, .exclusive) catch return error.ConfigChangedDuringSetup;
    if (!locked) return error.ConfigChangedDuringSetup;
    // The lock is on the inode this descriptor opened, but the reread and
    // the save below name the path: a rename over `path` between that open
    // and this reread (a first setup's save, an editor's atomic save)
    // leaves this lock on an inode no name reaches, so a second setup
    // locking the new inode is uncontended past it. When the replacement
    // carries the same bytes the reread alone cannot tell, and both saves
    // would land on the same `original`, the second silently replacing
    // the first. Refuse when the locked inode is no longer the file the
    // path names, the same check the session prune makes before it
    // unlinks a name it locked.
    const locked_stat = setup_lock.stat(io) catch return error.ConfigChangedDuringSetup;
    const named_stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return error.ConfigChangedDuringSetup;
    if (locked_stat.inode != named_stat.inode) return error.ConfigChangedDuringSetup;
    const latest = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_bytes));
    if (!std.mem.eql(u8, latest, original)) return error.ConfigChangedDuringSetup;
    var changed = false;
    if (!std.mem.eql(u8, wizard.text, original)) {
        try std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(0o600), .{});
        // One copy of the config this save replaces, beside it as `<path>.bak`
        // (0600, through the same atomic writer), so a wizard save that turns
        // out wrong rolls back by copying it back over `path` with no network
        // and no re-answering every question. One copy, refreshed on each save
        // that changes anything, the way `update` keeps one `<path>.prev`: it
        // covers a bad save, not a deleted directory, and it is named below so
        // the operator knows where the way back is. Best-effort only: a copy
        // that cannot be kept costs the way back, never the save, so it is
        // named on stderr and the save goes on.
        _ = try keepRollbackCopy(io, arena, path, original);
        try net.writeFileAtomic(io, std.Io.Dir.cwd(), path, wizard.text);
        changed = true;
    }
    net.note(io, arena, "Saved config: {s}\n", .{chat.safeTextAll(arena, path)});
    return changed;
}

/// Drives one `run` against `path` (relative to `tmp`, which the caller has
/// already entered and stocked) with blank answers on stdin, restoring both
/// the cwd and fd 0 afterwards. `run` reads the wizard's answers from stdin
/// whatever the terminal and spells its path relative to the cwd, so a test
/// of its save lock has to feed it a full set of keep-current answers
/// through a pipe swapped onto fd 0 and run it from inside its directory.
/// Enough blanks for every question, with slack for one added later; the
/// pipe is closed after the writes, so a short count fails as
/// SetupCancelled rather than hanging. Linux only here: pipe/dup2 are
/// spelled through the raw syscalls other Linux-only tests use.
fn runWithBlankAnswers(io: std.Io, arena: std.mem.Allocator, saved_cwd: []const u8, path: []const u8) !bool {
    // Restored even on the skip below: the caller has already moved the
    // process into its temp directory, and a skip that left it there
    // would run every later test from a directory about to be deleted.
    // A failed restore is loud, not swallowed: `catch {}` left those
    // later tests resolving relative paths under a deleted directory,
    // which is the pollution `CwdFixture` in tool.zig already panics on.
    defer std.process.setCurrentPath(io, saved_cwd) catch |err| {
        std.debug.panic("could not restore the working directory: {s}", .{@errorName(err)});
    };
    if (@import("builtin").os.tag != .linux) {
        std.debug.print("\nskipped: not Linux, so no pipe to feed the wizard's answers here\n", .{});
        return error.SkipZigTest;
    }
    const linux = std.os.linux;
    var pipe_fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe(&pipe_fds)) != .SUCCESS) {
        // Named, like every other skip here: run-test.sh counts a leading
        // `skipped: ` line, and a bare SkipZigTest passes in silence.
        std.debug.print("\nskipped: pipe would not open here, so the wizard's answers are not fed by pipe in this test\n", .{});
        return error.SkipZigTest;
    }
    defer _ = linux.close(pipe_fds[0]);
    const saved_stdin = linux.dup(0);
    if (linux.errno(saved_stdin) != .SUCCESS) {
        std.debug.print("\nskipped: stdin could not be duplicated here, so the wizard's answers are not fed by pipe in this test\n", .{});
        return error.SkipZigTest;
    }
    defer {
        _ = linux.dup2(@as(i32, @intCast(saved_stdin)), 0);
        _ = linux.close(@as(linux.fd_t, @intCast(saved_stdin)));
    }
    var blank: [256]u8 = @splat('\n');
    _ = linux.write(pipe_fds[1], &blank, blank.len);
    _ = linux.close(pipe_fds[1]);
    _ = linux.dup2(pipe_fds[0], 0);
    return run(io, arena, path, "test/model", 1024 * 1024);
}

test "a second setup is refused the save lock while one is held" {
    // The lock `run` holds from the final reread through the rename is
    // what makes that reread a lock rather than a compare: without it two
    // setups answering the same questions reread the same file and rename
    // over each other, the second save silently replacing the first. A
    // non-blocking exclusive attempt is refused while one is held, so the
    // second setup reports the conflict the reread reports for a save that
    // already landed instead of waiting on the first one's seconds.
    //
    // Driven through `run` itself, not a second descriptor re-enacting
    // the flock: a tryLock on a sibling proves only that flock excludes,
    // which the kernel guarantees regardless of this code. If `run`'s
    // tryLock were deleted, or its refusal swallowed, the call below
    // would save over the held config and return `changed`; asserting
    // `error.ConfigChangedDuringSetup` and the untouched bytes is what
    // fails then. `run` reads its answers from stdin whatever the
    // terminal, so the test feeds blank lines (keep every current value)
    // through a pipe swapped onto fd 0, and runs `run` from inside the
    // temp directory it names, as the rollback test below does, because
    // `run` spells its path relative to the cwd.
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.writeFile(io, .{ .sub_path = "config.toml", .data = "model = \"x\"\n" });
    var held = try dir.createFile(io, "config.toml", .{ .read = true, .truncate = false, .lock = .exclusive });
    defer held.close(io);

    const saved_cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    const tmp_rel = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const tmp_path = try std.Io.Dir.cwd().realPathFileAlloc(io, tmp_rel, arena);
    try std.process.setCurrentPath(io, tmp_path);
    // Blank answers keep every current value, so the wizard changes
    // nothing and a lock-free `run` would reach the save with `changed`
    // false -- the refusal below is the only thing standing between the
    // held lock and a silent success.
    // The helper skips off Linux; `expectError` would read that skip as a wrong error.
    if (runWithBlankAnswers(io, arena, saved_cwd, "config.toml")) |_| return error.TestExpectedError else |err| {
        if (err == error.SkipZigTest) return err;
        try std.testing.expectEqual(error.ConfigChangedDuringSetup, err);
    }
    try std.testing.expectEqualStrings("model = \"x\"\n", try dir.readFileAlloc(io, "config.toml", arena, .limited(1024)));
    try std.testing.expectError(error.FileNotFound, dir.access(io, "config.toml.bak", .{}));
}

test "a second setup through a symlink is refused the save lock" {
    // `run` locks the config the caller's spelling opens, not a sibling
    // named from that spelling: a `<path>.setup-lock` file would key the
    // lock to the name, so a setup naming the config through a symlink (or
    // a relative path, or a hard link) would take a different, uncontended
    // lock file past a holder using the target's own name, both rereads
    // would pass, and the second save would replace the first without a
    // trace. Opening the spelled path follows the link to the one inode
    // every spelling names, so the attempt through the link is refused
    // while the target itself holds the lock -- the same refusal `run`
    // gives a setup that arrives while another is saving.
    //
    // Driven through `run` naming the link, for the same reason as the
    // test above: a tryLock on a descriptor opened through the link
    // proves only that the kernel resolves the link to one inode. If
    // `run` locked a sibling named from the link's spelling, it would
    // take that fresh, uncontended file, save through the link, and
    // return normally here; the refusal and the untouched target are
    // what fail then.
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.writeFile(io, .{ .sub_path = "config.toml", .data = "model = \"x\"\n" });
    try dir.symLink(io, "config.toml", "link.toml", .{});
    var held = try dir.openFile(io, "config.toml", .{ .mode = .read_only });
    defer held.close(io);
    try std.testing.expect(try held.tryLock(io, .exclusive));

    const saved_cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    const tmp_rel = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const tmp_path = try std.Io.Dir.cwd().realPathFileAlloc(io, tmp_rel, arena);
    try std.process.setCurrentPath(io, tmp_path);

    // The helper skips off Linux; `expectError` would read that skip as a wrong error.
    if (runWithBlankAnswers(io, arena, saved_cwd, "link.toml")) |_| return error.TestExpectedError else |err| {
        if (err == error.SkipZigTest) return err;
        try std.testing.expectEqual(error.ConfigChangedDuringSetup, err);
    }
    try std.testing.expectEqualStrings("model = \"x\"\n", try dir.readFileAlloc(io, "config.toml", arena, .limited(1024)));
    try std.testing.expectError(error.FileNotFound, dir.access(io, "config.toml.bak", .{}));
    try std.testing.expectError(error.FileNotFound, dir.access(io, "link.toml.setup-lock", .{}));
}

test "a setup rollback copy for a readable config is kept owner-only" {
    // A config a wizard save replaces may hold an api_key. The rollback copy
    // is written through the atomic writer, which carries an existing
    // destination's mode over -- so a loose pre-existing .bak would publish
    // the previous key at 0644, and a fresh .bak takes the default mode.
    // `run` tightens both cases through `keepRollbackCopy`; driving that
    // helper (rather than re-enacting its chmod calls here) is what keeps
    // this test honest: deleting either tighten from the helper fails it.
    if (@import("builtin").os.tag == .windows) {
        std.debug.print("\nskipped: Windows, where the owner-only mode this test holds has no meaning\n", .{});
        return error.SkipZigTest;
    }
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    // `keepRollbackCopy` works relative to the cwd, as `run` does; run this
    // test from inside its directory and restore the cwd on the way out.
    const saved_cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    const tmp_rel = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const tmp_path = try std.Io.Dir.cwd().realPathFileAlloc(io, tmp_rel, arena);
    // See `runWithBlankAnswers`: a swallowed restore failure leaves every
    // later test in this directory after `tmp.cleanup()` deletes it.
    defer std.process.setCurrentPath(io, saved_cwd) catch |err| {
        std.debug.panic("could not restore the working directory: {s}", .{@errorName(err)});
    };
    try std.process.setCurrentPath(io, tmp_path);
    // Existing loose destination: the writer alone would keep 0644.
    try dir.writeFile(io, .{ .sub_path = "config.toml.bak", .data = "stale" });
    try dir.setFilePermissions(io, "config.toml.bak", .fromMode(0o644), .{});
    try std.testing.expect(try keepRollbackCopy(io, arena, "config.toml", "api_key = \"sk-old\"\n"));
    try std.testing.expectEqual(@as(u16, 0o600), (try dir.statFile(io, "config.toml.bak", .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqualStrings("api_key = \"sk-old\"\n", try dir.readFileAlloc(io, "config.toml.bak", arena, .limited(1024)));
    // Fresh destination: no pre-existing .bak to tighten before the write.
    try std.testing.expect(try keepRollbackCopy(io, arena, "fresh.toml", "api_key = \"sk-old\"\n"));
    try std.testing.expectEqual(@as(u16, 0o600), (try dir.statFile(io, "fresh.toml.bak", .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqualStrings("api_key = \"sk-old\"\n", try dir.readFileAlloc(io, "fresh.toml.bak", arena, .limited(1024)));
}

test "the template addendum extraction equals the parsed template value" {
    // `questions` reads the stock addendum out of the embedded template
    // without parsing the whole file: parsing it allocated every list
    // the file declares for one string slice. The extraction is the
    // literal block the reader takes for `'''...'''` (leading newline
    // dropped, no escapes), so the two agree byte for byte; a template
    // that spells the value any other way reads as no block here and
    // this test fails beside the questions call.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = config.parse(arena, build_options.config_template).system_prompt_extra;
    try std.testing.expect(parsed.len != 0);
    try std.testing.expectEqualStrings(parsed, templateExtra());
}
