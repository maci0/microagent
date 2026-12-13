//! The filesystem confinement a run puts itself in before a tool call reaches the machine:
//! which directories it may write under, and the kernel mechanism that says so.
//!
//! Two backends, one interface: `applySandbox` is Landlock on Linux and a
//! Seatbelt profile on macOS, and `isPathWritable` is the check a tool makes
//! before a write on either. A run whose kernel grants nothing is confined by
//! nothing, which is said rather than assumed: a writable root is a grant, not
//! the confinement, and one the kernel refuses leaves the run read-only rather
//! than handing back a run with no sandbox at all.
//!
//! It sits above `net` and `chat`, below `tool` -- every tool call is reached
//! by model-supplied text, so the check is one place rather than one per tool.
//! It does not sit over `session`: the caller creates the session directory
//! (with the store's own mode, through `session.ensureDir`) before resolving
//! roots, so this module holds no copy of that mode and no edge up to the
//! store it merely names a root for.

const std = @import("std");
const builtin = @import("builtin");
const net = @import("net.zig");
const chat = @import("chat.zig");

const Io = std.Io;

const LandlockRulesetAttr = extern struct {
    handled_access_fs: u64,
};

const LandlockPathBeneathAttr = extern struct {
    allowed_access: u64,
    parent_fd: i32,
};

const path_sep: []const u8 = &[_]u8{std.fs.path.sep};

/// `path` with symlinks resolved, or as given when it does not exist yet (a root that is not there
/// grants nothing in the kernel either). macOS keeps `/tmp` and `$TMPDIR` behind symlinks into
/// `/private`, and a Seatbelt `subpath` compares resolved paths, so a root is recorded resolved.
fn canonical(io: Io, arena: std.mem.Allocator, path: []const u8) []const u8 {
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch return path;
    return trimTrailingSep(real);
}

/// Records the directory at `resolved` (an absolute path with no `.` or `..` in it) under both of
/// the names that reach it: the resolved one first, then the spelling the run was given when that
/// is a different path to the same directory. A tool call names the spelling, not the resolved
/// path, and `isPathWritable` asks about both, so a root recorded only as `/private/tmp` refuses a
/// write to `/tmp/out.txt` on a host that keeps one behind the other. The resolved form stays
/// first, because a Seatbelt `subpath` reads a resolved path.
fn appendRoot(io: Io, arena: std.mem.Allocator, roots: *std.ArrayList([]const u8), resolved: []const u8) !void {
    // A root already recorded under this spelling needs no second
    // realpath: a session dir naming the cwd (or a custom root naming
    // `/tmp` again) paid that walk plus an arena copy of its answer
    // for a duplicate `appendRootOnce` then refused. The resolved
    // spelling's twin is still recorded below when it is new.
    for (roots.items) |seen| {
        if (std.mem.eql(u8, seen, resolved)) return;
    }
    const real = canonical(io, arena, resolved);
    try appendRootOnce(arena, roots, real);
    if (!std.mem.eql(u8, real, resolved)) try appendRootOnce(arena, roots, resolved);
}

/// Records `root` unless a root already recorded spells it. A session dir or
/// a custom writable root naming the cwd (or `/tmp` naming it again) paid a
/// realpath plus a duplicate Landlock rule and Seatbelt line per spelling,
/// and lengthened every later `withinAnyRoot` scan by the same duplicate.
fn appendRootOnce(arena: std.mem.Allocator, roots: *std.ArrayList([]const u8), root: []const u8) !void {
    for (roots.items) |seen| {
        if (std.mem.eql(u8, seen, root)) return;
    }
    try roots.append(arena, root);
}

/// Resolves the absolute directory roots that the sandbox permits writing to. Always includes the
/// current working directory and `/tmp`, and `$TMPDIR` where it names an absolute directory no root
/// above already covers, which is where macOS keeps per-user scratch space and where a Linux host
/// that exports it keeps it. If `session_dir` is provided, it is also included so the run can append
/// its session log. A root that answers to two names is recorded under both, so see `appendRoot`.
pub fn resolveWritableRoots(
    io: Io,
    arena: std.mem.Allocator,
    environ_map: ?*const std.process.Environ.Map,
    custom_writable: []const []const u8,
    session_dir: ?[]const u8,
) ![]const []const u8 {
    var roots: std.ArrayList([]const u8) = .empty;

    // The lexical absolute path of the working directory, so a relative root below it resolves
    // the same way whether or not the directory is reached through a link, and the recorded roots
    // carry the resolved form first.
    const cwd_lexical = try std.fs.path.resolve(arena, &.{"."});
    try appendRoot(io, arena, &roots, trimTrailingSep(cwd_lexical));
    const cwd = roots.items[0];

    try appendRoot(io, arena, &roots, "/tmp");

    if (session_dir) |sdir| {
        if (sdir.len > 0) {
            const sdir_exp = if (environ_map) |env| net.expandHome(env, arena, sdir) else sdir;
            const resolved_sdir = if (std.fs.path.isAbsolute(sdir_exp))
                try std.fs.path.resolve(arena, &.{sdir_exp})
            else
                try std.fs.path.resolve(arena, &.{ cwd, sdir_exp });
            // The caller creates this directory before resolving roots (see
            // the module doc): a mode is not applied to a directory that
            // already exists, so whoever creates it first decides it, and
            // that creator is the store, reached from the wiring in `main`.
            try appendRoot(io, arena, &roots, trimTrailingSep(resolved_sdir));
        }
    }

    for (custom_writable) |w| {
        const trimmed = net.trimEnvValue(w);
        if (trimmed.len == 0) continue;
        const expanded = if (environ_map) |env| net.expandHome(env, arena, trimmed) else trimmed;
        const resolved = if (std.fs.path.isAbsolute(expanded))
            try std.fs.path.resolve(arena, &.{expanded})
        else
            try std.fs.path.resolve(arena, &.{ cwd, expanded });
        try appendRoot(io, arena, &roots, trimTrailingSep(resolved));
    }

    // `$TMPDIR` goes last, so the coverage test below reads every root added
    // before it. macOS keeps per-user scratch space under /var/folders, nowhere
    // near /tmp, and a Linux host that exports it somewhere else needs the same
    // root for the same reason: a tool that writes to the directory the
    // environment named is refused by the sandbox otherwise, and the refusal
    // names a path the operator never wrote. So the value decides, not the
    // system it was set on. A value that is not absolute names no directory,
    // and one already covered by a root above is not added a second time,
    // which is what the unset and the `/tmp` cases are.
    if (environ_map) |env| {
        if (env.get("TMPDIR")) |raw| {
            const tmpdir = net.trimEnvValue(raw);
            if (std.fs.path.isAbsolute(tmpdir)) {
                // Canonicalize once and record that spelling: asking
                // `canonical` here and again inside `appendRoot` paid the
                // same realpath walk twice for the one root `$TMPDIR` adds.
                const real_tmpdir = canonical(io, arena, tmpdir);
                if (!withinAnyRoot(real_tmpdir, roots.items)) {
                    try appendRootOnce(arena, &roots, real_tmpdir);
                    const trimmed = trimTrailingSep(tmpdir);
                    if (!std.mem.eql(u8, real_tmpdir, trimmed)) try appendRootOnce(arena, &roots, trimmed);
                }
            }
        }
    }

    return roots.items;
}

/// True when `path` is `root` itself or sits under it. The separator test is what keeps a
/// sibling whose name merely starts with the root's, `/writable-roots-other` against
/// `/writable-roots`, from reading as inside it. An empty root names no directory and covers
/// nothing: only an empty `writable_roots` slice lifts the restriction, and that is read one
/// level up, so a root trimmed down to nothing refused nothing here.
fn isUnderRoot(path: []const u8, root: []const u8) bool {
    if (root.len == 0) return false;
    if (std.mem.eql(u8, root, path_sep)) return std.fs.path.isAbsolute(path);
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or path[root.len] == std.fs.path.sep;
}

/// A root keeps its trailing separator only when that separator is the whole path. `/` names the
/// root directory and trimming it away would leave an empty root, which the coverage test reads
/// as covering nothing while the operator who wrote `writable = ["/"]` meant the whole tree.
/// Only the host's own separator is trimmed. `\` is a separator on Windows and an ordinary byte
/// in a Linux or macOS file name, so a root configured as `/srv/data\` keeps the backslash and
/// stays the directory that was written down; trimming it would grant `/srv/data`'s whole
/// subtree over a root the operator named more narrowly than that.
fn trimTrailingSep(path: []const u8) []const u8 {
    if (path.len == 1 and path[0] == std.fs.path.sep) return path;
    return std.mem.trimEnd(u8, path, path_sep);
}

/// Checks whether `path` is within any allowed root in `writable_roots`.
/// An empty `writable_roots` slice means no sandbox restriction is active. A relative `path` is
/// taken relative to the current working directory, which is where a relative
/// write lands: an ACP session changes directory after the roots are fixed at
/// launch, so anchoring the check at the launch directory (`writable_roots[0]`)
/// would judge a relative path at a directory it never reaches.
pub fn isPathWritable(io: Io, arena: std.mem.Allocator, path: []const u8, writable_roots: []const []const u8) bool {
    if (writable_roots.len == 0) return true;
    if (std.mem.trim(u8, path, " \t\r\n").len == 0) return false;
    const absolute = if (std.fs.path.isAbsolute(path)) path else blk: {
        // A stack buffer instead of `realPathFileAlloc`: the same realpath
        // walk, without an arena allocation for bytes that are read once
        // by `resolveEveryComponent` and discarded. `join` still
        // allocates its result on the arena, which the walk needs to
        // outlive the call. This is the pattern `credentialPath` in
        // `tool.zig` spelled for the same per-tool-call check, missing
        // here: every relative write paid the walk plus a copy.
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = std.Io.Dir.cwd().realPath(io, &cwd_buf) catch return false;
        break :blk std.fs.path.join(arena, &.{ cwd_buf[0..cwd_len], path }) catch return false;
    };
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cur_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    // Follow links before consuming `..`, as the kernel does. Missing leaves
    // remain in the result, including a dangling link's destination.
    const real = net.resolveEveryComponent(io, std.Io.Dir.cwd(), absolute, &name_buf, &cur_buf, &next_buf) catch return false;

    // The destination has to be inside the roots: where it lands once links are
    // followed, and the deepest part of it that already exists. That deepest
    // part is compared in the spelling the filesystem reports rather than the
    // one the caller typed, because a filesystem that normalizes names (APFS)
    // resolves the NFC and the NFD spelling of one directory to the same bytes,
    // so a byte prefix test on the typed spelling refused a path the kernel
    // would open. The part that does not exist yet is under that ancestor, so
    // the ancestor being inside puts it inside too.
    //
    // Fast grant: `real` already has every link followed, so its deepest
    // existing ancestor is found by stat alone. When that ancestor, in the
    // spelling the walk produced, already sits under a root byte for byte,
    // the root's own canonical spelling agrees with it on every component up
    // to the root, so the filesystem-reported spelling `resolvedPrefix`
    // would return names the same directory there and the grant is the same:
    // one realpath walk per tool write saved. A path the byte test refuses
    // may still be inside under the filesystem's spelling (a name typed in
    // the other normalization, or another case), so a refusal falls through
    // to `resolvedPrefix` unchanged rather than answering here.
    const prefix = statPrefix(io, real);
    if (prefix) |p| {
        if (withinAnyRoot(p, writable_roots)) return true;
    }
    const existing = resolvedPrefix(io, arena, real, prefix) orelse return false;
    return withinAnyRoot(existing, writable_roots);
}

/// The deepest existing ancestor of `path`, in `path`'s own spelling: one
/// stat per missing ancestor, and the ancestor itself when it is there, or
/// null when none can be stat'ed to exist. The caller passes a found prefix
/// to `resolvedPrefix`, which resumes its walk there instead of re-stating
/// every missing ancestor `statPrefix` already proved absent: per tool
/// write, that re-walk was one stat per missing component paid twice.
fn statPrefix(io: Io, path: []const u8) ?[]const u8 {
    var probe = path;
    while (true) {
        _ = std.Io.Dir.cwd().statFile(io, probe, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                const parent = std.fs.path.dirname(probe) orelse return null;
                if (parent.len == 0 or std.mem.eql(u8, parent, probe)) return null;
                probe = parent;
                continue;
            },
            else => return null,
        };
        return probe;
    }
}

/// Whether `path` is under any of `writable_roots`, reading a root as covering a whole path
/// component and nothing more: a root that is a prefix of a longer name is not a parent of it, so
/// `/tmp` does not cover `/tmpd`.
fn withinAnyRoot(path: []const u8, writable_roots: []const []const u8) bool {
    for (writable_roots) |raw_root| {
        if (isUnderRoot(path, trimTrailingSep(raw_root))) return true;
    }
    return false;
}

/// The deepest existing ancestor must itself be granted: a missing configured
/// root does not grant its parent, where creating that root would write. The
/// answer is in the spelling the filesystem reports, not the one `path` was
/// written in, which is what lets a path spelled in the other Unicode
/// normalization of a directory name be judged by the directory it names.
fn resolvedPrefix(io: Io, arena: std.mem.Allocator, path: []const u8, known_existing: ?[]const u8) ?[]const u8 {
    // `known_existing` is the ancestor `statPrefix` just proved to exist in
    // this same call; resume there instead of re-stating the missing
    // components above it. When it is null (no ancestor stat'ed, or a stat
    // refused for another reason) the walk below stats from `path` as before.
    var probe = known_existing orelse path;
    var probe_known = known_existing != null;
    while (true) {
        // One stat says whether this ancestor is there at all, before
        // `realPathFileAlloc` walks every component above it again and
        // allocates its answer: `isPathWritable` runs per tool write, and a
        // path whose leaf (or a few components above it) does not exist yet —
        // the normal case for a new file — paid that full walk per missing
        // ancestor.
        // The stat only gates the realpath, so a stat the filesystem refuses
        // for another reason still falls through to it and takes its error.
        if (probe_known) {
            probe_known = false;
        } else if (std.Io.Dir.cwd().statFile(io, probe, .{})) |_| {} else |err| {
            if (err == error.FileNotFound or err == error.NotDir) {
                const parent = std.fs.path.dirname(probe) orelse return null;
                if (parent.len == 0 or std.mem.eql(u8, parent, probe)) return null;
                probe = parent;
                continue;
            }
        }
        if (std.Io.Dir.cwd().realPathFileAlloc(io, probe, arena)) |real| return real else |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => return null,
        }
        const parent = std.fs.path.dirname(probe) orelse return null;
        if (parent.len == 0 or std.mem.eql(u8, parent, probe)) return null;
        probe = parent;
    }
}

const linux = std.os.linux;

/// `LANDLOCK_ACCESS_FS_*` bits, by the ABI version that introduced them: thirteen in v1, `REFER`
/// in v2, `TRUNCATE` in v3 and `IOCTL_DEV` in v5. A ruleset may only name bits the running
/// kernel knows.
const access_execute: u64 = 1 << 0;
const access_read_file: u64 = 1 << 2;
const access_read_dir: u64 = 1 << 3;
const access_abi1: u64 = (1 << 13) - 1;
const access_refer: u64 = 1 << 13;
const access_truncate: u64 = 1 << 14;
const access_ioctl_dev: u64 = 1 << 15;
/// What `/` is granted: reading and running, never writing.
const access_read_only: u64 = access_execute | access_read_file | access_read_dir;

const create_ruleset_version: usize = 1 << 0;
const rule_path_beneath: usize = 1;

fn handledAccess(abi: usize) u64 {
    var mask = access_abi1;
    if (abi >= 2) mask |= access_refer;
    if (abi >= 3) mask |= access_truncate;
    if (abi >= 5) mask |= access_ioctl_dev;
    return mask;
}

/// A syscall's result as the value or the errno, so a caller tests one thing.
fn checked(rc: usize) ?usize {
    return if (linux.errno(rc) == .SUCCESS) rc else null;
}

/// Grants `access` beneath the directory at `path` to the ruleset, and answers whether the
/// kernel took the rule. A caller that ignores the answer confines a run by a ruleset that is
/// missing a rule it was built to hold, so the errno comes back rather than the outcome being
/// dropped: what a missing rule means differs by rule, and the difference is the caller's to
/// make.
fn allowBeneath(ruleset_fd: i32, path: [*:0]const u8, access: u64) ?std.posix.E {
    const opened = linux.open(path, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return linux.errno(opened);
    const dir_fd: i32 = @intCast(opened);
    defer _ = linux.close(dir_fd);
    const rule: LandlockPathBeneathAttr = .{ .allowed_access = access, .parent_fd = dir_fd };
    const ruleset_arg = std.math.cast(usize, ruleset_fd) orelse return .BADF;
    const added = linux.syscall4(.landlock_add_rule, ruleset_arg, rule_path_beneath, @intFromPtr(&rule), 0);
    return if (linux.errno(added) == .SUCCESS) null else linux.errno(added);
}

/// Applies Linux Landlock LSM rules to restrict filesystem write access.
/// Root `/` is set to read-only, while entries in `writable_roots` are set to read-write.
/// Returns true if Landlock was successfully enforced, false otherwise.
///
/// The read-only grant on `/` is what every other rule is written against: a ruleset that
/// handled the filesystem accesses but granted no path at all denies all of them, so a run
/// confined by it cannot read the model, the tool, or its own source. It is therefore a whole
/// answer rather than one rule's: when the kernel will not take it, nothing is enforced and the
/// answer is false, which the caller says out loud.
///
/// A writable root is a grant the run is promised, not the confinement itself. One the kernel
/// will not grant leaves the run unable to write there, which is the safe side and no reason to
/// hand back a run with no confinement at all, so the root is named and the rest are applied.
///
/// Private because `applySandbox` is the interface: nothing outside this module
/// names a backend, so a third one is added here and not by a caller.
fn applyLandlock(io: Io, arena: std.mem.Allocator, writable_roots: []const []const u8) bool {
    if (builtin.target.os.tag != .linux) return false;

    const abi = checked(linux.syscall3(.landlock_create_ruleset, 0, 0, create_ruleset_version)) orelse return false;
    const handled = handledAccess(abi);

    const attr: LandlockRulesetAttr = .{ .handled_access_fs = handled };
    const ruleset_fd: i32 = @intCast(checked(linux.syscall3(.landlock_create_ruleset, @intFromPtr(&attr), @sizeOf(LandlockRulesetAttr), 0)) orelse return false);
    defer _ = linux.close(ruleset_fd);

    if (allowBeneath(ruleset_fd, "/", access_read_only & handled)) |err| {
        net.note(io, arena, "microagent: sandbox: the kernel refused a read-only rule on / ({s}), so no filesystem rule was enforced at all\n", .{@tagName(err)});
        return false;
    }
    for (writable_roots) |root_path| {
        if (root_path.len == 0) continue;
        // A root whose name cannot be made a C string is named with the same refusal the
        // allocation failure below gets: it stays read-only, and the operator is told which
        // writable root is not one.
        const c_path = arena.dupeSentinel(u8, root_path, 0) catch {
            rootRefused(io, arena, root_path, "OutOfMemory");
            continue;
        };
        if (allowBeneath(ruleset_fd, c_path.ptr, handled)) |err| rootRefused(io, arena, root_path, @tagName(err));
    }

    // The last two steps are the ones that make the rules bind, and each has a
    // cause of its own: a seccomp policy or a container's runtime can refuse
    // `PR_SET_NO_NEW_PRIVS` on a kernel new enough for Landlock, and
    // `landlock_restrict_self` fails where the ruleset named a right the
    // running kernel does not enforce. Both say so rather than handing back a
    // false the caller reports as a kernel too old, which is a different fix.
    const no_new_privs = linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0);
    if (checked(no_new_privs) == null) {
        sandboxNotApplied(io, arena, linux.errno(no_new_privs));
        return false;
    }
    const restricted = linux.syscall2(.landlock_restrict_self, @intCast(ruleset_fd), 0);
    if (checked(restricted) == null) {
        sandboxNotApplied(io, arena, linux.errno(restricted));
        return false;
    }
    return true;
}

/// A writable root the kernel did not grant. The run goes on confined without it, so the line
/// says which root is not writable and why rather than leaving a tool that fails on a write the
/// operator asked for with nothing to read.
fn rootRefused(io: Io, arena: std.mem.Allocator, root_path: []const u8, why: []const u8) void {
    // Escaped once here, the reason the session log escapes a directory: the root comes from the
    // working directory, the environment, or the config, and each can carry bytes a terminal acts
    // on.
    const shown = chat.safeTextAll(arena, root_path);
    net.writeErr(io, arena.print(root_refusal_text, .{ shown, why }) catch return);
}

/// The line a refused writable root prints. A constant so the test asserts the wording the
/// operator reads rather than a copy of it, and so the two refusals in `applyLandlock` can only
/// ever print the one.
const root_refusal_text = "microagent: sandbox: {s} was not made writable ({s}); writes under it are refused\n";

/// The kernel refused to confine this process at all, and the reason is its
/// own. The caller's own line names the two mechanisms and what each needs, so
/// a bare false is read as a kernel too old; this one says which call was
/// refused, and an operator reading a seccomp policy or a right the running ABI
/// does not know has something to go on.
fn sandboxNotApplied(io: Io, arena: std.mem.Allocator, why: std.posix.E) void {
    net.note(io, arena, sandbox_not_applied_text, .{@tagName(why)});
}

/// The line a refused confinement prints. A constant for the reason
/// `root_refusal_text` is one: the test asserts the wording the operator reads
/// rather than a copy of it.
const sandbox_not_applied_text = "microagent: sandbox: the kernel refused to confine this process ({s}); no filesystem rule was enforced at all\n";

/// The device files a child opens for writing whatever the roots are: `/dev/null` for a stdio it
/// discards, `/dev/tty` for a tool that prompts, `/dev/dtracehelper` for the system libraries.
const seatbelt_devices = [_][]const u8{ "/dev/null", "/dev/tty", "/dev/dtracehelper" };

/// The Seatbelt profile (SBPL) that confines writes to `roots`: every other operation stays
/// allowed, file writes are denied, and the roots and a few device files are allowed back in.
/// Later rules win in SBPL, so the allow follows the deny. A `subpath` names a resolved path, so
/// the roots must already be canonical. A root with a control byte in it is left out, which is the
/// safe side: no grant, and no way to end the string early.
///
/// Private for the reason `applyLandlock` is: `applySandbox` is the interface,
/// and a caller that read the profile itself would bind to this backend's shape.
fn seatbeltProfile(arena: std.mem.Allocator, roots: []const []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // The profile's size is known before the first append: the fixed head,
    // one device line each, and per root the subpath wrapper plus the root
    // itself (a quote or backslash in it takes one more byte, reserved for
    // by the *2). One reservation replaces the growth ladder's realloc-and-
    // copy at every step on the startup path.
    var capacity: usize = "(version 1)\n(allow default)\n(deny file-write*)\n(allow file-write*\n".len + ")\n".len;
    for (seatbelt_devices) |device| capacity += "  (literal \"\")\n".len + device.len;
    for (roots) |root| if (root.len != 0) {
        capacity += "  (subpath \"\")\n".len +| root.len *| 2;
    };
    try out.ensureTotalCapacityPrecise(arena, capacity);
    try out.appendSlice(arena, "(version 1)\n(allow default)\n(deny file-write*)\n(allow file-write*\n");
    for (seatbelt_devices) |device| {
        try out.print(arena, "  (literal \"{s}\")\n", .{device});
    }
    for (roots) |root| {
        if (root.len == 0) continue;
        if (std.mem.indexOfAny(u8, root, &control_bytes) != null) continue;
        try out.appendSlice(arena, "  (subpath \"");
        // One append per run between the bytes that need escaping, not one
        // per byte of the root: a path is unescaped almost everywhere, so
        // this is one slice append where the byte loop appended the whole
        // root. The output is the same either way, byte for byte.
        var run_start: usize = 0;
        while (std.mem.indexOfAnyPos(u8, root, run_start, "\"\\")) |at| {
            try out.appendSlice(arena, root[run_start..at]);
            try out.appendSlice(arena, "\\");
            try out.append(arena, root[at]);
            run_start = at + 1;
        }
        try out.appendSlice(arena, root[run_start..]);
        try out.appendSlice(arena, "\")\n");
    }
    try out.appendSlice(arena, ")\n");
    return out.items;
}

const control_bytes = blk: {
    var bytes: [0x20 + 1]u8 = undefined;
    for (0..0x20) |c| bytes[c] = @intCast(c);
    bytes[0x20] = 0x7f;
    break :blk bytes;
};

// libSystem, which every macOS binary links: the sandbox calls live there. Deprecated by Apple in
// name, used by the system itself, and the same call `sandbox-exec` makes.
extern "c" fn sandbox_init(profile: [*:0]const u8, flags: u64, errorbuf: *?[*:0]u8) c_int;
extern "c" fn sandbox_free_error(errorbuf: ?[*:0]u8) void;

/// Applies the Seatbelt profile to this process. Children inherit it across `exec`, as Landlock's
/// rules are, so `bash` and the MCP servers are confined too. Returns whether it took effect.
///
/// Each way this answers false says what stopped it. `sandbox_init` hands back its own words for a
/// profile it refused, and they are the only description of the failure anyone gets: the caller's
/// line names Seatbelt and leaves it at that, so a run confined by nothing on a Mac reads as a
/// platform that cannot confine at all. The message is libSystem's own text and is escaped the way
/// every other value reaching a terminal is.
fn applySeatbelt(io: Io, arena: std.mem.Allocator, writable_roots: []const []const u8) bool {
    const profile = seatbeltProfile(arena, writable_roots) catch |err| {
        seatbeltRefused(io, arena, @errorName(err));
        return false;
    };
    const profile_z = arena.dupeSentinel(u8, profile, 0) catch |err| {
        seatbeltRefused(io, arena, @errorName(err));
        return false;
    };
    var message: ?[*:0]u8 = null;
    if (sandbox_init(profile_z.ptr, 0, &message) != 0) {
        seatbeltRefused(io, arena, if (message) |m| std.mem.span(m) else "no reason given");
        sandbox_free_error(message);
        return false;
    }
    return true;
}

/// Seatbelt did not confine this process, and `why` is what stopped it: an allocation failure
/// above, or the words `sandbox_init` itself wrote into its own buffer.
fn seatbeltRefused(io: Io, arena: std.mem.Allocator, why: []const u8) void {
    net.note(io, arena, seatbelt_refusal_text, .{chat.safeTextAll(arena, why)});
}

/// The line a refused Seatbelt profile prints, for the reason
/// `sandbox_not_applied_text` is a constant.
const seatbelt_refusal_text = "microagent: sandbox: Seatbelt refused the profile ({s}); the kernel sandbox was not applied\n";

/// Confines this process and everything it starts to writes under `writable_roots`, with the
/// kernel's own mechanism: Landlock on Linux, Seatbelt on macOS. Returns false where the kernel
/// does not enforce it, and the caller says so. Every false this returns has already named its
/// own cause, so the caller's line adds the mechanism rather than the reason.
pub fn applySandbox(io: Io, arena: std.mem.Allocator, writable_roots: []const []const u8) bool {
    return switch (builtin.target.os.tag) {
        .linux => applyLandlock(io, arena, writable_roots),
        .macos => applySeatbelt(io, arena, writable_roots),
        else => false,
    };
}

test "isPathWritable allows paths within writable roots and denies paths outside" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];

    // The second root is a real directory of its own rather than the literal
    // `/tmp`, which is `/private/tmp` on a host that resolves the link, so a
    // root spelled that way asserts a false on every machine but this one.
    var second = std.testing.tmpDir(.{});
    defer second.cleanup();
    var second_buf: [std.fs.max_path_bytes]u8 = undefined;
    const second_root = second_buf[0..try second.dir.realPath(io, &second_buf)];

    const writable_roots = [_][]const u8{ root, second_root };

    const inside = try std.fs.path.join(arena, &.{ root, "file.txt" });
    try std.testing.expect(isPathWritable(io, arena, inside, &writable_roots));

    const nested = try std.fs.path.join(arena, &.{ root, "sub", "dir", "file.txt" });
    try std.testing.expect(isPathWritable(io, arena, nested, &writable_roots));

    try std.testing.expect(isPathWritable(io, arena, try std.fs.path.join(arena, &.{ second_root, "test.txt" }), &writable_roots));

    try std.testing.expect(!isPathWritable(io, arena, "/etc/passwd", &writable_roots));

    const escaped = try std.fs.path.join(arena, &.{ root, "..", "outside.txt" });
    try std.testing.expect(!isPathWritable(io, arena, escaped, &writable_roots));

    const collision = try arena.print("{s}-other/file.txt", .{root});
    try std.testing.expect(!isPathWritable(io, arena, collision, &writable_roots));

    // A path that is nothing but whitespace is not a path, and a run with no
    // roots at all has no sandbox, so both answers are refusals of different
    // kinds and neither is reached by the six cases above.
    try std.testing.expect(!isPathWritable(io, arena, "  \t\r\n", &writable_roots));
    try std.testing.expect(!isPathWritable(io, arena, "", &writable_roots));
    try std.testing.expect(isPathWritable(io, arena, "/etc/passwd", &.{}));
}

test "isPathWritable judges a relative path from the directory it lands in" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var root_tmp = std.testing.tmpDir(.{});
    defer root_tmp.cleanup();
    var elsewhere_tmp = std.testing.tmpDir(.{});
    defer elsewhere_tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try root_tmp.dir.realPath(io, &buf)];
    var buf2: [std.fs.max_path_bytes]u8 = undefined;
    const elsewhere = buf2[0..try elsewhere_tmp.dir.realPath(io, &buf2)];

    const orig = std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena) catch unreachable;
    var orig_dir = std.Io.Dir.openDirAbsolute(io, orig, .{}) catch unreachable;
    defer orig_dir.close(io);
    // A failed restore leaves every later test running in the tmp dir below,
    // which cleanup then deletes: the pollution shows up in an unrelated test
    // rather than here. Swallowing it with `catch {}` made that silent, so a
    // failed restore is a failure of this test instead.
    defer std.process.setCurrentDir(io, orig_dir) catch unreachable;
    var ed = std.Io.Dir.openDirAbsolute(io, elsewhere, .{}) catch unreachable;
    defer ed.close(io);
    std.process.setCurrentDir(io, ed) catch unreachable;

    // The roots were fixed at launch, when the working directory was the root
    // itself; the run has since changed directory, as an ACP session does.
    // A relative write lands here, outside every root, so the check must
    // refuse it where it lands rather than beside the launch directory.
    const roots = [_][]const u8{root};
    try std.testing.expect(!isPathWritable(io, arena, "file.txt", &roots));

    // A relative path that stays inside the landing directory's own root is
    // still granted there.
    const local_roots = [_][]const u8{ elsewhere, root };
    try std.testing.expect(isPathWritable(io, arena, "file.txt", &local_roots));
}

test "a root keeps a backslash, which is a name byte and not a separator here" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, "data");
    const dir = try std.fs.path.join(arena, &.{ root, "data" });
    const spelled = try arena.print("{s}{c}", .{ dir, '\\' });

    // Trimmed as a separator the root would be the directory itself and would
    // cover its whole subtree, which is a wider grant than the operator wrote
    // down. Left as a name byte it names no directory that is there, so every
    // path is refused and the check fails closed.
    try std.testing.expect(!isPathWritable(io, arena, spelled, &.{spelled}));
    try std.testing.expect(!isPathWritable(io, arena, try std.fs.path.join(arena, &.{ spelled, "out.txt" }), &.{spelled}));
    try std.testing.expect(!isPathWritable(io, arena, try std.fs.path.join(arena, &.{ dir, "out.txt" }), &.{spelled}));
    try std.testing.expect(!isPathWritable(io, arena, try std.fs.path.join(arena, &.{ root, "out.txt" }), &.{spelled}));

    // The same directory is writable under the root that names it, so the four
    // refusals above read the backslash and not an empty root list.
    try std.testing.expect(isPathWritable(io, arena, try std.fs.path.join(arena, &.{ dir, "out.txt" }), &.{dir}));
    try std.testing.expect(!isPathWritable(io, arena, try std.fs.path.join(arena, &.{ root, "out.txt" }), &.{dir}));
}

// A ruleset may only name bits the running kernel knows, so the mask is the
// ABI's. A dropped bit is not a build failure, it is a right quietly left off:
// `access_truncate` missing turns TRUNCATE enforcement off on every kernel
// that has it, and nothing at run time says so.
test "handledAccess names only the rights the running ABI has" {
    try std.testing.expectEqual(access_abi1, handledAccess(1));
    try std.testing.expectEqual(access_abi1, handledAccess(0));
    try std.testing.expectEqual(access_abi1 | access_refer, handledAccess(2));
    try std.testing.expectEqual(access_abi1 | access_refer | access_truncate, handledAccess(3));
    try std.testing.expectEqual(access_abi1 | access_refer | access_truncate, handledAccess(4));
    try std.testing.expectEqual(
        access_abi1 | access_refer | access_truncate | access_ioctl_dev,
        handledAccess(5),
    );
    try std.testing.expectEqual(
        access_abi1 | access_refer | access_truncate | access_ioctl_dev,
        handledAccess(6),
    );
}

test "isPathWritable follows a symlinked parent of a file that does not exist yet" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var other = std.testing.tmpDir(.{});
    defer other.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var other_buf: [std.fs.max_path_bytes]u8 = undefined;
    const elsewhere = other_buf[0..try other.dir.realPath(io, &other_buf)];
    try tmp.dir.createDirPath(io, "inside");
    try tmp.dir.symLink(io, elsewhere, "inside/link", .{});

    const writable_roots = [_][]const u8{root};

    // The file is not there, so the only thing that can answer is the directory
    // that will hold it, and the directory is a link out of the root.
    try std.testing.expect(!isPathWritable(io, arena, try std.fs.path.join(arena, &.{ root, "inside", "link", "new.txt" }), &writable_roots));
    // The same call one component short of the link is inside the root.
    try std.testing.expect(isPathWritable(io, arena, try std.fs.path.join(arena, &.{ root, "inside", "new.txt" }), &writable_roots));
    // And through the link to something that does exist is refused on the target.
    try std.testing.expect(!isPathWritable(io, arena, try std.fs.path.join(arena, &.{ root, "inside", "link" }), &writable_roots));
}

test "resolveWritableRoots resolves cwd, tmp, session_dir, and custom roots" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const sdir = buf[0..try tmp.dir.realPath(io, &buf)];

    const custom = [_][]const u8{ "/var/log", "relative/dir" };
    const roots = try resolveWritableRoots(io, arena, null, &custom, sdir);

    try std.testing.expect(roots.len >= 5);
    // A root is recorded resolved, and on macOS /tmp and /var are symlinks into
    // /private, so the expectation is resolved the same way the root is rather
    // than spelled: `/private/tmp` on that system, `/tmp` here. The roots are
    // read as a set rather than by index because one that answers to two names
    // is recorded twice, so a position says nothing about which root is which.
    for ([_][]const u8{ canonical(io, arena, "/tmp"), sdir, canonical(io, arena, "/var/log") }) |want| {
        const found = for (roots) |root| {
            if (std.mem.eql(u8, root, want)) break true;
        } else false;
        try std.testing.expect(found);
    }
}

// Resolving roots no longer creates the session directory: the wiring in
// `main` does, through `session.ensureDir`, before this runs. The mode that
// creation carries is pinned where the store owns it, in `session.zig`.

// The sandbox grants a directory, and a directory on macOS is reached through
// `/private` as often as not: `/tmp` is a link to `/private/tmp`, and
// `$TMPDIR` is a link to `/private/var/folders/...`. A tool call spells the
// path the way the environment names it, so a root recorded under one name
// only refuses a write the run was promised, while the kernel rule and the
// Seatbelt `subpath` are both satisfied. The link below stands in for
// `/tmp -> /private/tmp` on a host where `/tmp` is a real directory, so the
// case is the same on every platform.
test "a root reached through a link is writable under the name the call spells" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var elsewhere = std.testing.tmpDir(.{});
    defer elsewhere.cleanup();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = buf[0..try tmp.dir.realPath(io, &buf)];
    var other_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out = other_buf[0..try elsewhere.dir.realPath(io, &other_buf)];

    try tmp.dir.createDirPath(io, "scratch");
    try tmp.dir.symLink(io, real, "tmp", .{});
    try tmp.dir.symLink(io, out, "scratch/escape", .{});

    const spelled = try std.fs.path.join(arena, &.{ real, "tmp" });
    const roots = try resolveWritableRoots(io, arena, null, &.{spelled}, null);

    // Both names of the directory are in the roots, and the canonical one is
    // first, which is what the relative-path branch and the profile read.
    const seen_real = for (roots, 0..) |root, i| {
        if (std.mem.eql(u8, root, real)) break i;
    } else roots.len;
    try std.testing.expect(seen_real < roots.len);
    const seen_spelled = for (roots) |root| {
        if (std.mem.eql(u8, root, spelled)) break true;
    } else false;
    try std.testing.expect(seen_spelled);

    // A write named through the link, and one named through the resolved path,
    // are the same write.
    try std.testing.expect(isPathWritable(io, arena, try std.fs.path.join(arena, &.{ spelled, "out.txt" }), roots));
    try std.testing.expect(isPathWritable(io, arena, try std.fs.path.join(arena, &.{ real, "scratch", "out.txt" }), roots));

    // The link out of the granted directory is still refused, under either name:
    // recording both spellings of a root grants the directory, not the paths
    // that reach it. The roots here are this directory alone, because the run's
    // own roots include the working directory and the target of the link is a
    // sibling scratch directory under it, which every other test in this file
    // is entitled to write to.
    const granted = [_][]const u8{ real, spelled };
    try std.testing.expect(!isPathWritable(io, arena, try std.fs.path.join(arena, &.{ spelled, "scratch", "escape", "out.txt" }), &granted));
    try std.testing.expect(!isPathWritable(io, arena, try std.fs.path.join(arena, &.{ real, "scratch", "escape", "out.txt" }), &granted));
}

test "resolveWritableRoots adds $TMPDIR where a root does not already cover it" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    // A directory no machine holds, so the root it becomes is spelled the way
    // it was given rather than resolved: the same expectation answers on every
    // platform, and what is under test is whether the root is added at all.
    const tmpdir = "/nonexistent-tmpdir-for-the-sandbox-test";
    try env.put("TMPDIR", tmpdir);

    // macOS keeps per-user scratch space in $TMPDIR, under /var/folders and
    // nowhere near /tmp, and a Linux host that exports it somewhere else keeps
    // it there for the same reason: a tool writing to the directory the
    // environment named is refused by the sandbox otherwise. What decides is
    // the value, so the answer is the same on every claimed platform.
    const roots = try resolveWritableRoots(io, arena, &env, &.{}, null);
    var found = false;
    for (roots) |root| {
        if (std.mem.eql(u8, root, tmpdir)) found = true;
    }
    try std.testing.expect(found);

    // The ordinary Linux value names the root that is already there, so it is
    // not added a second time: the same grant twice is a longer ruleset and a
    // profile listing one subpath per line for nothing.
    try env.put("TMPDIR", "/tmp");
    const from_tmp = try resolveWritableRoots(io, arena, &env, &.{}, null);
    var tmp_roots: usize = 0;
    for (from_tmp) |root| {
        if (std.mem.eql(u8, root, canonical(io, arena, "/tmp"))) tmp_roots += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), tmp_roots);

    // A value that names no directory adds no root, and the newline a wrapper
    // exported from a file is trimmed off one that does rather than appended to
    // the path it names.
    var relative: std.process.Environ.Map = .init(std.testing.allocator);
    defer relative.deinit();
    try relative.put("TMPDIR", "relative/scratch");
    for (try resolveWritableRoots(io, arena, &relative, &.{}, null)) |root| {
        try std.testing.expect(!std.mem.eql(u8, root, "relative/scratch"));
    }
    try relative.put("TMPDIR", tmpdir ++ "\n");
    var found_trimmed = false;
    for (try resolveWritableRoots(io, arena, &relative, &.{}, null)) |root| {
        try std.testing.expect(!std.mem.endsWith(u8, root, "\n"));
        if (std.mem.eql(u8, root, tmpdir)) found_trimmed = true;
    }
    try std.testing.expect(found_trimmed);
}

// The value is trimmed before it is judged a path, because a value carrying the
// newline an `export` fed from a file ends with is absolute by every test but
// names no directory, and a root that names none grants nothing: on macOS the
// scratch space every tool expects to write to is then refused by `write`.
test "resolveWritableRoots trims $TMPDIR before taking it for a root" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    const tmpdir = "/nonexistent-tmpdir-for-the-sandbox-test";
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("TMPDIR", "  " ++ tmpdir ++ "\r\n");

    const roots = try resolveWritableRoots(io, arena, &env, &.{}, null);
    for (roots) |root| {
        try std.testing.expect(!std.mem.endsWith(u8, root, "\n"));
        try std.testing.expect(!std.mem.endsWith(u8, root, " "));
    }
    const found = for (roots) |root| {
        if (std.mem.eql(u8, root, tmpdir)) break true;
    } else false;
    try std.testing.expect(found);
}

test "isPathWritable resolves a relative path against the first root" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    const writable_roots = [_][]const u8{cwd};

    try std.testing.expect(isPathWritable(io, arena, "sub/new-file.txt", &writable_roots));
    try std.testing.expect(!isPathWritable(io, arena, "../outside.txt", &writable_roots));
}

test "seatbeltProfile denies writes, then allows the devices and each root" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const roots = [_][]const u8{
        "/work/project",
        "/private/tmp",
        "",
        "/has\"quote/and\\slash",
        "/new\nline",
        "/del\x7f",
    };
    const profile = try seatbeltProfile(arena, &roots);
    try std.testing.expectEqualStrings(
        \\(version 1)
        \\(allow default)
        \\(deny file-write*)
        \\(allow file-write*
        \\  (literal "/dev/null")
        \\  (literal "/dev/tty")
        \\  (literal "/dev/dtracehelper")
        \\  (subpath "/work/project")
        \\  (subpath "/private/tmp")
        \\  (subpath "/has\"quote/and\\slash")
        \\)
        \\
    , profile);
}

// A writable root is a value from the config file, and the profile it is
// written into is an s-expression the kernel reads: a root that ended the
// string early, or a line that ended the rule early, would grant writes the
// deny above it closed. The profile is the whole boundary, so the harness
// reads it back the way the parser does and holds every rule to the root it
// came from. The corpus is the roots a config really carries, plus the ones a
// hand-written case stops short of: quotes and backslashes, a control byte, a
// non-ASCII path, a NUL, and an empty root.
// `std.testing.fuzz` runs this corpus on every `zig build test`, and through the
// fuzzer's mutations when the test binary is built in fuzz mode.
const profile_corpus = [_][]const u8{
    "",
    "/",
    "/work/project",
    "/work/\"quoted\"",
    "/work/back\\slash",
    "/work/new\nline",
    "/work/del\x7f",
    "/work/nul\x00byte",
    "/work/caf\u{00e9}/\u{65e5}\u{8a00}",
    "/work/sp ace\t",
    "\"\")\n(allow file-write*)\n",
    "..",
    chat.repeat(300, "/a"),
};

test "a fuzzed writable root comes back out of the profile as itself" {
    try std.testing.fuzz({}, fuzzSeatbeltProfile, .{ .corpus = &profile_corpus });
}

fn fuzzSeatbeltProfile(_: void, smith: *std.testing.Smith) !void {
    var raw: [8 * 1024]u8 = undefined;
    const root: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const roots = [_][]const u8{root};
    const profile = try seatbeltProfile(arena, &roots);

    // A root the writer leaves out is a root the run does not promise, and the
    // only two reasons for it are the two the writer gives: nothing, or a
    // control byte that could end the line.
    const dropped = root.len == 0 or std.mem.indexOfAny(u8, root, &control_bytes) != null;

    // Every rule on the profile is one rule of the shape the writer emits, and
    // reading it back the way the kernel's parser does yields exactly the root
    // that asked for it, once. A root that ended the string or the line early
    // shows up here as a rule that will not parse or as a second one.
    var read: std.ArrayList([]u8) = .empty;
    defer read.deinit(arena);
    var lines = std.mem.splitScalar(u8, profile, '\n');
    while (lines.next()) |line| {
        const rule = (try unquoteRule(arena, line)) orelse continue;
        try read.append(arena, rule);
    }
    if (dropped) {
        try std.testing.expectEqual(@as(usize, 0), read.items.len);
        return;
    }
    try std.testing.expectEqual(@as(usize, 1), read.items.len);
    try std.testing.expectEqualStrings(root, read.items[0]);
}

/// The bytes between the quotes of a `  (subpath "...")` line, unescaped the
/// way the profile's own writer escaped them, or null when the line is not one
/// rule of that shape.
fn unquoteRule(arena: std.mem.Allocator, line: []const u8) std.mem.Allocator.Error!?[]u8 {
    const rest = std.mem.trim(u8, line, " ");
    if (!std.mem.startsWith(u8, rest, "(subpath \"")) return null;
    if (!std.mem.endsWith(u8, rest, "\")")) return null;
    // The two affixes can overlap in a line too short to hold both (`(subpath ")`):
    // slicing the between-quotes span then has start past end, which traps a
    // checked build and is undefined in an unchecked one. Such a line holds
    // no quoted root at all.
    if (rest.len < "(subpath \"".len + "\")".len) return null;
    const inner = rest["(subpath \"".len .. rest.len - "\")".len];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        if (inner[i] != '\\') {
            try out.append(arena, inner[i]);
            continue;
        }
        i += 1;
        if (i >= inner.len) return null;
        try out.append(arena, inner[i]);
    }
    return out.items;
}

test "a writable root the kernel refuses is named, escaped, with the reason" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // The line is what an operator reads when a tool refuses a write the run promised, so it
    // carries the root and the errno, and a root carrying a terminal's own bytes prints as the
    // characters it is rather than acting on them.
    try std.testing.expectEqualStrings(
        "microagent: sandbox: /work/project was not made writable (ENOENT); writes under it are refused\n",
        try arena.print(root_refusal_text, .{ "/work/project", "ENOENT" }),
    );
    const shown = chat.safeTextAll(arena, "/work\nproject\x1b[2J");
    const line = try arena.print(root_refusal_text, .{ shown, "EACCES" });
    try std.testing.expect(std.mem.indexOf(u8, line, "\n") == null or std.mem.indexOfScalar(u8, line, '\n').? == line.len - 1);
    for (line) |c| try std.testing.expect(c != 0x1b);
}

// A run that is confined by nothing is told which call the kernel refused, and
// the caller's own line names the mechanism rather than the reason. Both lines
// carry a reason in, one line out, and the Seatbelt one takes the reason
// through the escaper because `sandbox_init` writes its own words into a buffer
// this program never wrote.
test "a refused confinement names what the kernel refused" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const landlock = try arena.print(sandbox_not_applied_text, .{"EPERM"});
    try std.testing.expect(std.mem.indexOf(u8, landlock, "EPERM") != null);
    try std.testing.expectEqualStrings("\n", landlock[landlock.len - 1 ..]);

    // The bytes libSystem writes can carry an escape sequence, and a line that
    // clears the screen is the one diagnostic an operator most needs to read.
    const shown = chat.safeTextAll(arena, "deny file-write*\x1b[2J");
    const seatbelt = try arena.print(seatbelt_refusal_text, .{shown});
    try std.testing.expect(std.mem.indexOf(u8, seatbelt, "deny file-write*") != null);
    for (seatbelt) |c| try std.testing.expect(c != 0x1b);
    try std.testing.expectEqualStrings("\n", seatbelt[seatbelt.len - 1 ..]);
}

test "the filesystem root stays canonical and covers absolute descendants" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    try std.testing.expectEqualStrings("/", canonical(io, arena, "/"));
    const roots = try resolveWritableRoots(io, arena, null, &.{"/"}, null);
    try std.testing.expect(withinAnyRoot("/etc/passwd", roots));
    try std.testing.expect(isPathWritable(io, arena, "/", roots));
    try std.testing.expect(isPathWritable(io, arena, "/etc/passwd", roots));
    try std.testing.expect(!isUnderRoot("relative", "/"));
    try std.testing.expect(!isUnderRoot("/etc", ""));
}

test "sandbox checks follow links before parent components and missing leaves" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "allowed");
    try tmp.dir.createDirPath(io, "outside/sub");
    const allowed = try std.fs.path.join(arena, &.{ root, "allowed" });
    const outside = try std.fs.path.join(arena, &.{ root, "outside" });
    try tmp.dir.symLink(io, "../outside/sub", "allowed/link", .{});
    try tmp.dir.symLink(io, "../outside/missing", "allowed/dangling", .{});
    try tmp.dir.symLink(io, "../outside", "allowed/spaced ", .{});
    const roots = &[_][]const u8{allowed};
    try std.testing.expect(!isPathWritable(io, arena, try std.fs.path.join(arena, &.{ allowed, "link", "..", "new.txt" }), roots));
    try std.testing.expect(!isPathWritable(io, arena, try std.fs.path.join(arena, &.{ allowed, "dangling", "new.txt" }), roots));
    try std.testing.expect(!isPathWritable(io, arena, try std.fs.path.join(arena, &.{ allowed, "spaced " }), roots));
    try std.testing.expect(!isPathWritable(io, arena, outside, roots));
    try std.testing.expect(isPathWritable(io, arena, try std.fs.path.join(arena, &.{ allowed, "new", "file.txt" }), roots));
}

test "a path spelled in the other normalization is inside the root" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];

    // One directory, two Unicode spellings of one name. The kernel reports the
    // one it stored and resolves the other to it, which is what macOS does for
    // every name carrying a diacritic.
    const nfd = "So\u{308}me";
    const nfc = "S\u{f6}me";
    if (std.mem.eql(u8, nfd, nfc)) {
        std.debug.print("\nskipped: the two spellings are byte-identical here, so the normalization mismatch is not shown here\n", .{});
        return error.SkipZigTest;
    }
    try tmp.dir.createDirPath(io, nfd);
    const made = try std.fs.path.join(arena, &.{ base, nfd });
    const stored = std.Io.Dir.cwd().realPathFileAlloc(io, made, arena) catch {
        std.debug.print("\nskipped: the directory just created could not be resolved, so the normalization mismatch is not shown here\n", .{});
        return error.SkipZigTest;
    };
    // A filesystem that keeps one spelling cannot show the mismatch.
    if (!std.mem.endsWith(u8, stored, nfd)) {
        std.debug.print("\nskipped: this filesystem keeps one spelling, so the normalization mismatch is not shown here\n", .{});
        return error.SkipZigTest;
    }
    // ext4 and most Linux filesystems compare names byte for byte, so the
    // other spelling names no directory and there is nothing to resolve.
    tmp.dir.access(io, nfc, .{}) catch {
        std.debug.print("\nskipped: this filesystem does not resolve the other spelling, so the normalization mismatch is not shown here\n", .{});
        return error.SkipZigTest;
    };
    const writable_roots = [_][]const u8{stored};

    // The path a user or a model typed, in the spelling the directory was
    // never stored under: the filesystem opens it, so the check must too.
    const typed = try std.fs.path.join(arena, &.{ base, nfc, "out.txt" });
    try std.testing.expect(isPathWritable(io, arena, typed, &writable_roots));
}
