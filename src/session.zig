//! The per-run session log: one JSONL record per model response, written under
//! a name no other run holds, for a monitor (toktop) to read while the run is
//! still going.
//!
//! A leaf module over `net` and `chat`. It knows how long a response took and
//! what it spent, and how to name, prune and append to its own store, and
//! nothing about the conversation, the request or the tools: the loop hands it
//! one finished response at a time, so the log can be read, tested and changed
//! without the loop.

const std = @import("std");
const Io = std.Io;

const chat = @import("chat.zig");
const net = @import("net.zig");

/// CPUs this process may run on, for the overlap gate in the concurrent
/// writers test below. On Linux `getCpuCount` counts the affinity mask
/// (`taskset`, a cgroup cpuset); elsewhere the standard library reads no
/// mask, so a pinned process there counts the host's online CPUs.
fn runnableCpus() usize {
    return std.Thread.getCpuCount() catch 1;
}

/// Where the session log goes: MICROAGENT_SESSION_DIR, else a directory beside
/// the other per-run state under $HOME. An empty value turns the log off, and
/// so does a home that is not there. The variable is read rather than trimmed
/// by the caller because an empty one means off here instead of falling through
/// to $HOME, but it is trimmed the same way every other variable is: a wrapper
/// that populates the environment from a file exports the newline that file
/// ended with, and a directory name carrying one is a directory the run creates
/// and the monitor never looks in, so the log it keeps is a log nobody reads.
/// Takes the environment map rather than the whole `Init`, so the precedence is
/// testable without one.
pub fn sessionDir(env: *const std.process.Environ.Map, arena: std.mem.Allocator) []const u8 {
    if (env.get("MICROAGENT_SESSION_DIR")) |v| return net.trimEnvValue(v);
    const home = net.homeDir(env) orelse return "";
    return std.fs.path.join(arena, &.{ home, net.config_dir, "sessions" }) catch "";
}

test "the session directory is trimmed, and an empty one turns the log off" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();

    try env.put("HOME", "/home/me");
    try std.testing.expectEqualStrings("/home/me/.microagent/sessions", sessionDir(&env, arena));

    // The home itself is trimmed like every other variable, so the newline a
    // wrapper exported from a file does not name a directory the run creates
    // and no monitor looks in. An empty one is no home rather than a path off
    // the root.
    try env.put("HOME", "/home/me\n");
    try std.testing.expectEqualStrings("/home/me/.microagent/sessions", sessionDir(&env, arena));
    try env.put("HOME", "  ");
    try std.testing.expectEqualStrings("", sessionDir(&env, arena));
    try env.put("HOME", "/home/me");

    try env.put("MICROAGENT_SESSION_DIR", "/var/log/ma\n");
    try std.testing.expectEqualStrings("/var/log/ma", sessionDir(&env, arena));

    // Empty is the switch that turns the log off, not a request for the
    // default: a caller who turned it off must not find a log under $HOME.
    try env.put("MICROAGENT_SESSION_DIR", "");
    try std.testing.expectEqualStrings("", sessionDir(&env, arena));

    try env.put("MICROAGENT_SESSION_DIR", "  ");
    try std.testing.expectEqualStrings("", sessionDir(&env, arena));

    // No home and no variable: there is nowhere to put the log, and no error.
    var bare: std.process.Environ.Map = .init(std.testing.allocator);
    defer bare.deinit();
    try std.testing.expectEqualStrings("", sessionDir(&bare, arena));
}

/// One session log per run, one JSONL record per model response, which is what
/// a monitor (toktop) reads to report this run's tokens per second while it is
/// still going. Nothing depends on it, so every failure here is a null rather
/// than an error: a read-only home costs a run nothing. A null is still named
/// on stderr, because a directory the caller named and no log appeared in it
/// is a store a monitor is reading that will stay empty, and the run is the
/// only place that can say so.
// Serializes `write` and `close` on a log. A record's turn number, its
// cached spellings and `dir_synced` are mutated in place, and a failed
// write closes the slot: two callers recording at once would otherwise
// race the read-modify-write of `turn` (two records carrying one number,
// one number never carried), interleave their lines on the file, and
// close the handle under each other. Holding it for the whole write,
// fsync included, makes one record atomic; it is taken uncancelably, as
// the output sinks in `net` take theirs, so a cancelled waiter cannot
// abandon a record it already counted in `turn`.
//
// One lock for every log rather than one per log: a per-log mutex would
// sit inside the `?Session` payload, and nulling the slot on close
// poisons that payload in a checked build, mutex included, so the next
// closer would lock poison. A record is already serialized by its
// fsync, so a second log queueing behind the first costs a write that
// was never going to overlap.
var write_mutex: Io.Mutex = .init;

/// Guards only the `?Session` slot's tag (`session.* = null`) against
/// `isPinned`'s lock-free read. `isPinned` takes no `Io`, so it cannot
/// take `write_mutex`; without this second lock its read of the tag and
/// `s.pinned` races every non-atomic null-store under `write_mutex`, and
/// a `pinned` load can land on bytes `close` is overwriting with null.
/// Every null-store to a slot copies the live payload out first, stores
/// null under this lock, then closes the copy, so `isPinned` never reads
/// inside a payload being overwritten. Acquisition order is always
/// `write_mutex` then this lock (the error-path closes in `write`, and
/// `close`, nest this lock inside `write_mutex`); `isPinned` takes this
/// lock alone and never `write_mutex`, so no path inverts the order.
/// Held for one tag read or one null-store only -- never over I/O.
/// A spinlock, not an `Io.Mutex`: `isPinned` takes no `Io`, and
/// `Io.Mutex.unlock` wakes a contender through it, so the Io-free reader
/// cannot use it. Spinning is sound only because the critical section is
/// a word's read/store with no call out; a section that grew one would
/// need `isPinned` to take an `io` instead.
var slot_mutex: std.atomic.Value(bool) = .init(false);

fn slotLock() void {
    while (slot_mutex.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn slotUnlock() void {
    slot_mutex.store(false, .release);
}

/// Nulls `session` under `slot_mutex`. The caller must already hold
/// `write_mutex` (see its note above) and must have copied the live
/// payload out to close itself: this only stores the null.
fn nullSlot(session: *?Session) void {
    slotLock();
    defer slotUnlock();
    session.* = null;
}

/// One session log per run; see the module header for what it is for.
pub const Session = struct {
    file: Io.File,
    cwd: []const u8,
    model: []const u8,
    /// The directory the log is in, so a record that cannot be written says
    /// which store went quiet rather than only why.
    dir: []const u8,
    /// `dir` escaped for a diagnostic, built once when the store opens.
    /// `write` runs once a turn and read it per record before this field
    /// existed, escaping a value that never changes to reach only the
    /// failure notes a turn almost never takes.
    shown_dir: []const u8 = "",
    /// `cwd` and `model` spelled as JSON strings, built once when the store
    /// opens. They are fixed for the run that holds the store and every
    /// record carries both, so re-escaping them per record repeats the same
    /// byte-by-byte work every turn for the same bytes. A store a test
    /// builds by hand carries no spelled copy, so `write` spells them once
    /// and keeps them for the next record, the way `shown_dir` is kept. The
    /// bare strings are kept beside them, so a caller that assigns new
    /// fields still gets the new spelling on the next record.
    cwd_json: []const u8 = "",
    model_json: []const u8 = "",
    /// The bare `cwd`/`model` the spellings above were built from, by
    /// identity (ptr+len) and by content. A spelling holding an escape
    /// never equals its bare text, so content alone re-spelled it on
    /// every record -- one buffer plus dupe per field per turn, arena
    /// memory never freed. Identity hits the fixed-for-run case;
    /// content hits an equal reallocation. Neither trusts a stale copy:
    /// a new value is re-spelled before use.
    cwd_spelled_from: []const u8 = "",
    model_spelled_from: []const u8 = "",
    /// Scratch for the next record's line, grown from `scratch_arena` and
    /// only to the largest record this run has written. One record per turn
    /// in the run arena otherwise retained a fresh several-hundred-byte
    /// buffer per turn for the run's life. Cleared at the top of `write`
    /// under `write_mutex`, so the borrowed slice handed to the file write
    /// is dead by the next record.
    line_scratch: std.ArrayList(u8) = .empty,
    /// What `line_scratch` grows from: an allocator that lives as long as
    /// the store. Not the arena a write is handed, which a REPL resets
    /// between prompts while the store stays open.
    scratch_arena: std.mem.Allocator,
    /// Nanoseconds the reading this store was opened from is pinned to, or
    /// null for a run that reads the wall clock at each write instead.
    ///
    /// `openAt` takes its reading as an argument and `open` is the same call
    /// with one taken from `Io.Clock.real`, so this is where the run's own
    /// stamp source is held rather than read again per record: a store opened
    /// with a value a caller chose is one whose `ts` fields are that value's,
    /// not a fresh wall-clock reading at whatever moment each turn happened to
    /// land. Without it the name is pinned and the records are not, so two
    /// runs of the same scenario produce two identical file names carrying two
    /// different timelines.
    pinned_ns: ?i128 = null,
    /// Atomic mirror of `pinned_ns != null` for `isPinned`, which reads
    /// without `write_mutex` (it takes no `Io` to lock with, and its caller
    /// in `main` holds no lock): `isPinned` reads this word and the slot
    /// tag under `slot_mutex`, because `close` nulls the slot and `write`
    /// mutates the payload in place under `write_mutex`, so any unlocked
    /// payload read raced one of those stores. Set once where `pinned_ns`
    /// is set (`openAt` sets it, `open` clears both), never written again.
    pinned: std.atomic.Value(bool) = .init(false),
    /// 1-based count of records written to this log. The turn number is the
    /// join key a monitor uses to correlate a later stderr tool line or ACP
    /// update with the record for the turn that produced it; two turns can
    /// land in the same millisecond, where `ts` alone cannot tell them apart.
    turn: u64 = 0,
    /// Whether the directory entry naming this log has been synced. A log
    /// created this run is a new name, so its first record syncs the
    /// directory; later records append to a name already durable, and
    /// re-syncing it per record is an open plus fsync that buys nothing.
    /// A store a test builds by hand carries no sync yet, so its first
    /// record syncs like a created log's does.
    dir_synced: bool = false,
    /// Set when `saveConversationWithTail` already wrote `<id>.msgs.json` with
    /// the final assistant turn streamed directly to disk without copying it
    /// into `msgs`.
    snapshot_saved: bool = false,
    /// Session identifier (the filename stem without `.jsonl`), used to locate
    /// the sibling `<id>.msgs.json` conversation snapshot.
    id: []const u8 = "",
    /// Byte offset for positional appends when a session log was reopened
    /// (`reopen`). Null for freshly created logs, which stream sequentially.
    write_offset: ?u64 = null,
};

/// How many names `createSessionLog` tries before it gives the run no log. The
/// name space only runs out when the clock stamp is degenerate, and losing a
/// log costs the run nothing.
const session_name_attempts = 8;

/// The buffer `createSessionLog` spells the `-<attempt>` suffix into, sized
/// from the attempt count rather than chosen beside it. The widest suffix the
/// loop can reach is `-` and the last attempt below, and a count wide enough to
/// need one more digit than this holds is a compile error rather than a run
/// that reports "a session log name could not be built" and records no usage.
const max_session_suffix_bytes = std.fmt.count("{d}", .{session_name_attempts - 1}) + 1;

/// The mode a session log is created with, and the mode its directory is
/// created with when the run is the one that made the directory.
///
/// A log is a run's own account of itself: the directory it worked in, the
/// model it was charged to, and what every response cost, which on a shared
/// machine is not the business of every other account. The default file mode is
/// 0o666 less the umask, so on the 0o022 an ordinary account carries, a log
/// lands world-readable under `$HOME`, and every other account and every other
/// process on the machine can read the last 200 runs. The directory is the
/// other half of the same question: a 0o755 one exposes the names of the logs
/// even where the logs themselves are not readable, and it is the directory
/// the run creates out of nothing on a fresh account. Neither mode is applied
/// to a directory that already exists, so an operator who pointed
/// MICROAGENT_SESSION_DIR at a shared store keeps the mode they gave it.
///
/// The directory mode reaches the sandbox through `ensureDir` below rather
/// than by being exported: the sandbox creates the same directory earlier than
/// this module does, on a run with `enabled = true`, and a mode applied to a
/// directory that already exists is not applied at all, so whoever creates it
/// first decides it for both. Handing out the mode let the sandbox spell its own
/// create beside it, and the two copies agreed only until one of them was
/// edited. `log_file_mode` is read by this module alone.
pub const log_file_mode: Io.File.Permissions = @fromBackingInt(@intCast(@as(std.posix.mode_t, 0o600)));
const log_dir_mode: Io.File.Permissions = @fromBackingInt(@intCast(@as(std.posix.mode_t, 0o700)));

/// Creates the session store directory if it is not there, with this module's
/// mode, and reports a failure through `fmt` rather than to stderr itself.
///
/// Two callers make this directory and both must apply the same mode, because a
/// mode is not applied to a directory that already exists: whoever runs first
/// decides it for both. The sandbox makes it before the writable roots are
/// resolved, on a run with `enabled = true`, and the store opens it after. A
/// mode constant exported for the sandbox to spell beside its own call would be
/// the same creator written twice, and the two copies answer to one constant
/// only until one of them is edited; this is the single call instead, so the
/// sandbox holds no copy of the mode and cannot drift from it.
///
/// The message is the caller's, with `{s}` for the directory and `{s}` for the
/// error, because the two failures are different facts: a sandbox-enabled run
/// that could not make its own writable root keeps going, while a run whose
/// store is missing records nothing.
pub fn ensureDir(io: Io, arena: std.mem.Allocator, session_dir: []const u8, comptime fmt: []const u8) !void {
    _ = std.Io.Dir.cwd().createDirPathStatus(io, session_dir, log_dir_mode) catch |err| {
        net.note(io, arena, fmt, .{ chat.safeTextAll(arena, session_dir), @errorName(err) });
        return err;
    };
}

/// This run's log, under a name nothing already holds.
///
/// The wall clock is settable, so its stamp is not a claim on a file: two runs
/// can read the same nanosecond, and one that is re-launched shortly after a
/// previous one can. Creating the file without `exclusive` would truncate the
/// log already sitting there, so a second run would erase the first run's
/// usage records, which is the whole reason the log exists. Every name is
/// opened exclusively and a taken one moves to the next, so a repeat run writes
/// beside the first rather than over it.
///
/// The failure that is not a taken name is said. Running out of the name
/// attempts needs a clock that repeats the same nanosecond
/// `session_name_attempts` times, which the operator can do something about and
/// a silent log cannot show, so it is named here like any other failure to open
/// a log.
const CreatedLog = struct {
    file: Io.File,
    id: []const u8,
};

fn createSessionLog(io: Io, arena: std.mem.Allocator, session_dir: []const u8, stamp: u128) ?Io.File {
    const created = createSessionLogShown(io, arena, session_dir, null, stamp) orelse return null;
    return created.file;
}

fn createSessionLogShown(io: Io, arena: std.mem.Allocator, session_dir: []const u8, pre_shown: ?[]const u8, stamp: u128) ?CreatedLog {
    return createSessionLogImpl(io, arena, session_dir, pre_shown, stamp, false) catch null;
}

fn createSessionLogImpl(
    io: Io,
    arena: std.mem.Allocator,
    session_dir: []const u8,
    pre_shown: ?[]const u8,
    stamp: u128,
    ensure_dir_on_missing: bool,
) error{DirFailed}!?CreatedLog {
    // The directory the notes below name is `MICROAGENT_SESSION_DIR` or a
    // path under `$HOME`: whatever the shell, a wrapper script or a container
    // image put there. It is escaped lazily only when a note is actually
    // written (or reused from `openAt`), so a clean open allocates nothing for it.
    var dir_ensured = false;
    var attempt: usize = 0;
    while (attempt < session_name_attempts) : (attempt += 1) {
        var suffix_buf: [max_session_suffix_bytes]u8 = undefined;
        // A name this program cannot spell or cannot join is a failure like any
        // other one to open the log, and the doc above promises it is named.
        // The three silent nulls this replaces left a monitor reading a store
        // that stayed empty with nothing on stderr to say why.
        const suffix = if (attempt == 0) "" else std.mem.print(&suffix_buf, "-{d}", .{attempt}) catch |err| {
            const shown = pre_shown orelse chat.safeTextAll(arena, session_dir);
            net.note(io, arena, "microagent: a session log name under {s} could not be built ({s}); this run records no usage\n", .{ shown, @errorName(err) });
            return null;
        };
        const name = arena.print("{d}{s}.jsonl", .{ stamp, suffix }) catch |err| {
            const shown = pre_shown orelse chat.safeTextAll(arena, session_dir);
            net.note(io, arena, "microagent: a session log name under {s} could not be built ({s}); this run records no usage\n", .{ shown, @errorName(err) });
            return null;
        };
        const path = std.fs.path.join(arena, &.{ session_dir, name }) catch |err| {
            const shown = pre_shown orelse chat.safeTextAll(arena, session_dir);
            net.note(io, arena, "microagent: a session log path under {s} could not be built ({s}); this run records no usage\n", .{ shown, @errorName(err) });
            return null;
        };
        var file = std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true, .permissions = log_file_mode, .lock = .exclusive }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            error.FileNotFound, error.NotDir => |e| blk: {
                if (ensure_dir_on_missing and !dir_ensured) {
                    dir_ensured = true;
                    ensureDir(io, arena, session_dir, "microagent: the session directory {s} could not be created ({s}); the rest of this run is not recorded\n") catch return error.DirFailed;
                    break :blk std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true, .permissions = log_file_mode, .lock = .exclusive }) catch |retry_err| switch (retry_err) {
                        error.PathAlreadyExists => continue,
                        else => |re| {
                            const shown = pre_shown orelse chat.safeTextAll(arena, session_dir);
                            net.note(io, arena, "microagent: a session log under {s} could not be created ({s}); this run records no usage\n", .{ shown, @errorName(re) });
                            return null;
                        },
                    };
                }
                const shown = pre_shown orelse chat.safeTextAll(arena, session_dir);
                net.note(io, arena, "microagent: a session log under {s} could not be created ({s}); this run records no usage\n", .{ shown, @errorName(e) });
                return null;
            },
            else => |e| {
                const shown = pre_shown orelse chat.safeTextAll(arena, session_dir);
                net.note(io, arena, "microagent: a session log under {s} could not be created ({s}); this run records no usage\n", .{ shown, @errorName(e) });
                return null;
            },
        };
        // The create above holds an exclusive flock before it returns, so a
        // concurrent pruner can tell a run still writing from a finished log:
        // without it a pruner whose window reaches this name (a clamped clock
        // reuses stamps, so a later run can hold a name an earlier run wrote)
        // unlinks the name under the writer, whose later records land in an
        // unlinked inode no monitor can read, and the freed name is then
        // reused by a third log beside the first's lost tail.
        //
        // On Linux and Windows that flock is a separate syscall after the
        // create (only the BSDs lock atomically with open), so the name is
        // visible and still unlocked in between: a pruner whose window
        // reaches this stamp can win its non-blocking lock on the inode,
        // unlink the name, and only then does this create's blocking flock
        // land -- on an unlinked inode whose records no monitor will ever
        // read. Re-check the name against the locked inode before handing
        // the file out, the same comparison the pruner makes from the other
        // side: a name that is gone, or now names a different inode, means
        // this fd's tail would be lost, so close it and try the next name
        // rather than returning a log no reader can see. The check runs
        // before any record is written, so nothing is lost by retrying.
        // A filesystem that refuses the lock at open still creates the log
        // above, merely unguarded against a prune.
        const still_named = logStillNamed(io, file, path) catch |err| {
            const shown = pre_shown orelse chat.safeTextAll(arena, session_dir);
            net.note(io, arena, "microagent: a session log under {s} could not be checked after creating it ({s}); this run records no usage\n", .{ shown, @errorName(err) });
            file.close(io);
            return null;
        };
        if (!still_named) {
            file.close(io);
            continue;
        }
        return .{ .file = file, .id = name[0 .. name.len - ".jsonl".len] };
    }
    const shown = pre_shown orelse chat.safeTextAll(arena, session_dir);
    net.note(io, arena, "microagent: {d} session log names under {s} were already taken; this run records no usage\n", .{ session_name_attempts, shown });
    return null;
}

/// Whether `path` still names the inode `file` holds open. False when the
/// name is gone or now names a different inode -- the state a pruner leaves
/// when it unlinks a fresh log in the window before the creator's flock
/// lands (see `createSessionLog`). A stat failure other than the name being
/// gone is an error the caller names, not a verdict either way.
fn logStillNamed(io: Io, file: Io.File, path: []const u8) !bool {
    const locked_stat = try file.stat(io);
    const path_stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return locked_stat.inode == path_stat.inode;
}

/// This run's log, or null when the run asked for none. Takes the directory
/// and the model rather than the caller's whole options, so the log's contract
/// with the loop is the two values a record needs and nothing else.
///
/// A null costs the run nothing, but a run whose log is off is a run a monitor
/// cannot follow, and the two ways it goes off look the same from outside: a
/// store the caller turned off, and a store this run could not open. Only the
/// second is said, so an operator whose watch shows nothing learns which of the
/// two it is.
pub fn open(io: Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, session_dir: []const u8, model: []const u8) ?Session {
    return openWithCwd(io, arena, env, session_dir, model, null);
}

pub fn openWithCwd(io: Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, session_dir: []const u8, model: []const u8, pre_resolved_cwd: ?[]const u8) ?Session {
    var session = openAtWithCwd(io, arena, env, session_dir, model, Io.Clock.real.now(io).nanoseconds, pre_resolved_cwd) orelse return null;
    session.pinned_ns = null;
    session.pinned.store(false, .release);
    return session;
}

/// `open` with the wall-clock reading passed in rather than taken, so the name
/// of the log a run opens, the age windows pruning measures against it and the
/// `ts` every record in it carries are all a function of one value the caller
/// chose. A production run hands it the real clock, which is a different
/// reading per write and so leaves `ts` alone; a test or a simulated run hands
/// it a fixed instant and gets a store, from its name to its last record, that
/// it can spell out in advance. `open` is this call with that instant read from
/// `Io.Clock.real` rather than passed, which is why it is the one that leaves
/// `pinned_ns` set: a run holding a reading it chose must not have a record
/// stamped off the machine behind its back.
pub fn openAt(io: Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, session_dir: []const u8, model: []const u8, now_ns: i128) ?Session {
    return openAtWithCwd(io, arena, env, session_dir, model, now_ns, null);
}

pub fn openAtWithCwd(io: Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, session_dir: []const u8, model: []const u8, now_ns: i128, pre_resolved_cwd: ?[]const u8) ?Session {
    if (session_dir.len == 0) return null;
    // Every record names the directory it ran in. That is what attributes the
    // record to one review: the store is machine-wide, and a monitor skips a
    // record that names no directory rather than billing it to whichever
    // watcher happens to read the store. It comes from the run arena because a
    // directory that is resolved and then not used, by a log that could not be
    // opened, has no owner to free it.
    const resolved = pre_resolved_cwd orelse (std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena) catch |err| {
        net.note(io, arena, "microagent: the working directory could not be read ({s}), so no session log is kept under {s}\n", .{ @errorName(err), chat.safeTextAll(arena, session_dir) });
        return null;
    });
    const cwd = recordCwd(io, arena, env, resolved);
    const stamp = logStamp(now_ns);
    // The comment ahead of this call is where the lock a prune takes is
    // described; the create and the prune are not one locked section: two
    // runs may interleave create/prune, and the lock only stops a prune
    // deleting from a walk another prune has overtaken.
    // The store is pruned once, with this run's own log already in place, so
    // the count window counts the log the run is writing rather than leaving the
    // store one past it. Pruning before the open as well cost a second full
    // walk and a second sort of the whole store on every run start, over a
    // directory of a couple of hundred names.
    //
    // A run whose stamp is a name the store already holds is the case the
    // ordering was for, and it is the one that returns here without a log: a
    // clock set before 1970 reads zero, so every later run collides on the same
    // names. The prune below runs on that path too, so the retention window is
    // applied whether or not a log was opened.
    const created = createSessionLogImpl(io, arena, session_dir, null, stamp, true) catch return null;
    _ = pruneSessionsToShown(io, arena, session_dir, null, max_session_logs, now_ns);
    const opened = created orelse {
        net.note(io, arena, "microagent: no session log could be opened under {s}; the rest of this run is not recorded\n", .{chat.safeTextAll(arena, session_dir)});
        return null;
    };
    return .{ .file = opened.file, .id = opened.id, .cwd = cwd, .model = model, .dir = session_dir, .cwd_json = spellJsonString(arena, cwd), .model_json = spellJsonString(arena, model), .cwd_spelled_from = cwd, .model_spelled_from = model, .pinned_ns = now_ns, .pinned = .init(true), .scratch_arena = arena };
}

const msgs_file_suffix = ".msgs.json";
const max_conversation_bytes: usize = 16 * 1024 * 1024;

/// A restored conversation snapshot loaded by `loadConversation`.
/// `id` is the resolved session identifier (useful when `selector` was `"last"`),
/// and `msgs` is the inner JSON elements slice without the outer `[` `]`.
pub const LoadedSession = struct {
    id: []const u8,
    msgs: []const u8,
};

fn isValidSessionId(id: []const u8) bool {
    if (id.len == 0) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    if (std.mem.indexOf(u8, id, "..") != null) return false;
    for (id) |c| {
        if (c == '/' or c == '\\' or c == 0 or c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

fn stripSessionSuffix(selector: []const u8) []const u8 {
    if (std.mem.endsWith(u8, selector, msgs_file_suffix)) {
        return selector[0 .. selector.len - msgs_file_suffix.len];
    }
    if (std.mem.endsWith(u8, selector, ".jsonl")) {
        return selector[0 .. selector.len - ".jsonl".len];
    }
    return selector;
}

fn isNewerSnapshotId(candidate: []const u8, current: []const u8) bool {
    const cand_log = parseLogStem(candidate);
    const curr_log = parseLogStem(current);
    if (cand_log != null and curr_log != null) {
        return curr_log.?.olderThan(cand_log.?);
    }
    return std.mem.order(u8, current, candidate) == .lt;
}

/// Persists the raw `msgs` JSON elements (stored without outer `[` `]`) into
/// `<session_dir>/<id>.msgs.json` with `0o600` permissions. Best-effort: never
/// fails the run and avoids heap allocation on the common path.
pub fn saveConversation(io: Io, arena: std.mem.Allocator, session: *const ?Session, msgs: []const u8) void {
    const already_saved = blk: {
        slotLock();
        defer slotUnlock();
        const s = session.* orelse return;
        break :blk s.snapshot_saved;
    };
    if (already_saved) return;
    saveConversationImpl(io, arena, session, msgs, null);
}

/// Streams `msgs` plus a final assistant text turn directly to `<id>.msgs.json`
/// through a 4 KiB stack buffer, avoiding allocating a second copy of a large
/// final response inside `msgs` right before process exit.
pub fn saveConversationWithTail(io: Io, arena: std.mem.Allocator, session: *?Session, msgs: []const u8, assistant_content: []const u8) void {
    saveConversationImpl(io, arena, session, msgs, assistant_content);
    slotLock();
    defer slotUnlock();
    if (session.*) |*s| s.snapshot_saved = true;
}

const image_url_part_prefix = "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/";
const image_url_part_suffix = "\"}}";
const image_omitted_part = "{\"type\":\"text\",\"text\":\"[image omitted in saved session]\"}";

noinline fn writeSessionMsgsRedactedCold(w: *Io.Writer, inner: []const u8) Io.Writer.Error!void {
    @branchHint(.cold);
    const prefix = chat.coldBytes(image_url_part_prefix);
    const suffix = chat.coldBytes(image_url_part_suffix);
    const replacement = chat.coldBytes(image_omitted_part);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, inner, pos, prefix)) |hit| {
        try w.writeAll(inner[pos..hit]);
        const data_start = hit + prefix.len;
        const close_rel = std.mem.indexOf(u8, inner[data_start..], suffix) orelse {
            try w.writeAll(inner[hit..]);
            return;
        };
        const payload = inner[data_start .. data_start + close_rel];
        if (std.mem.indexOfScalar(u8, payload, '"') != null or std.mem.indexOfScalar(u8, payload, '\\') != null) {
            try w.writeAll(inner[hit..data_start]);
            pos = data_start;
            continue;
        }
        try w.writeAll(replacement);
        pos = data_start + close_rel + suffix.len;
    }
    try w.writeAll(inner[pos..]);
}

fn saveConversationImpl(io: Io, arena: std.mem.Allocator, session: *const ?Session, msgs: []const u8, assistant_content: ?[]const u8) void {
    const inner = if (msgs.len > 0 and msgs[0] == '[') msgs[1..] else msgs;
    if (inner.len == 0 and assistant_content == null) return;
    const target = blk: {
        slotLock();
        defer slotUnlock();
        const s = session.* orelse return;
        break :blk .{ .dir = s.dir, .id = s.id };
    };
    if (target.dir.len == 0 or target.id.len == 0) return;
    var dir = std.Io.Dir.cwd().openDir(io, target.dir, .{}) catch return;
    defer dir.close(io);
    var name_buf: [260]u8 = undefined;
    var tmp_buf: [264]u8 = undefined;
    const filename = if (target.id.len + msgs_file_suffix.len <= name_buf.len) blk: {
        @memcpy(name_buf[0..target.id.len], target.id);
        @memcpy(name_buf[target.id.len..][0..msgs_file_suffix.len], msgs_file_suffix);
        break :blk name_buf[0 .. target.id.len + msgs_file_suffix.len];
    } else arena.print("{s}{s}", .{ target.id, msgs_file_suffix }) catch return;
    const tmp_name = if (filename.len + 4 <= tmp_buf.len) blk: {
        @memcpy(tmp_buf[0..filename.len], filename);
        @memcpy(tmp_buf[filename.len..][0..4], ".tmp");
        break :blk tmp_buf[0 .. filename.len + 4];
    } else arena.print("{s}.tmp", .{filename}) catch return;
    var file = dir.createFile(io, tmp_name, .{
        .truncate = true,
        .permissions = log_file_mode,
    }) catch return;
    var closed = false;
    errdefer if (!closed) file.close(io);
    const write_ok = blk: {
        var write_buf: [4096]u8 = undefined;
        var fw = file.writerStreaming(io, &write_buf);
        const w = &fw.interface;
        w.writeAll("[") catch break :blk false;
        if (std.mem.indexOf(u8, inner, chat.coldBytes(image_url_part_prefix)) != null) {
            writeSessionMsgsRedactedCold(w, inner) catch break :blk false;
        } else {
            w.writeAll(inner) catch break :blk false;
        }
        if (assistant_content) |content| {
            if (inner.len > 0) w.writeAll(",") catch break :blk false;
            w.writeAll("{\"role\":\"assistant\",\"content\":") catch break :blk false;
            chat.writeJsonString(w, content) catch break :blk false;
            w.writeAll("}") catch break :blk false;
        }
        w.writeAll("]") catch break :blk false;
        w.flush() catch break :blk false;
        break :blk true;
    };
    if (!write_ok) {
        file.close(io);
        dir.deleteFile(io, tmp_name) catch {};
        return;
    }
    net.flushFile(io, file) catch {
        file.close(io);
        dir.deleteFile(io, tmp_name) catch {};
        return;
    };
    file.close(io);
    closed = true;
    dir.rename(tmp_name, dir, filename, io) catch {
        dir.deleteFile(io, tmp_name) catch {};
        return;
    };
}

/// Loads a saved conversation snapshot from `session_dir` by session ID or `"last"`.
/// Validates the selector, UTF-8 encoding, and JSON array structure, returning
/// the resolved session ID and the inner JSON elements slice without `[` `]`.
pub noinline fn loadConversation(
    io: Io,
    arena: std.mem.Allocator,
    session_dir: []const u8,
    selector: []const u8,
) !LoadedSession {
    @branchHint(.cold);
    if (!isValidSessionId(selector)) return error.InvalidSessionId;
    if (session_dir.len == 0) return error.SessionNotFound;

    const is_last = std.mem.eql(u8, selector, "last");
    var dir = std.Io.Dir.cwd().openDir(io, session_dir, .{ .iterate = is_last }) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        else => return err,
    };
    defer dir.close(io);

    const resolved_id: []const u8 = if (is_last) blk: {
        var best_buf: [256]u8 = undefined;
        var best_len: usize = 0;
        var best_heap: ?[]const u8 = null;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, msgs_file_suffix)) continue;
            const stem = entry.name[0 .. entry.name.len - msgs_file_suffix.len];
            if (!isValidSessionId(stem)) continue;
            const current: ?[]const u8 = if (best_heap) |h| h else if (best_len > 0) best_buf[0..best_len] else null;
            if (current == null or isNewerSnapshotId(stem, current.?)) {
                if (stem.len <= best_buf.len) {
                    @memcpy(best_buf[0..stem.len], stem);
                    best_len = stem.len;
                    best_heap = null;
                } else {
                    best_heap = try arena.dupe(u8, stem);
                    best_len = 0;
                }
            }
        }
        if (best_heap) |h| break :blk h;
        if (best_len == 0) return error.SessionNotFound;
        break :blk try arena.dupe(u8, best_buf[0..best_len]);
    } else blk: {
        const clean = stripSessionSuffix(selector);
        if (!isValidSessionId(clean)) return error.InvalidSessionId;
        break :blk try arena.dupe(u8, clean);
    };

    var name_buf: [256]u8 = undefined;
    const filename = if (resolved_id.len + msgs_file_suffix.len <= name_buf.len) blk: {
        @memcpy(name_buf[0..resolved_id.len], resolved_id);
        @memcpy(name_buf[resolved_id.len..][0..msgs_file_suffix.len], msgs_file_suffix);
        break :blk name_buf[0 .. resolved_id.len + msgs_file_suffix.len];
    } else try arena.print("{s}{s}", .{ resolved_id, msgs_file_suffix });

    const raw = dir.readFileAlloc(io, filename, arena, .limited(max_conversation_bytes)) catch |err| switch (err) {
        error.FileNotFound => return error.SessionNotFound,
        else => return err,
    };
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidSessionData;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') return error.InvalidSessionData;
    if (!(try std.json.Scanner.validate(arena, trimmed))) return error.InvalidSessionData;
    const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
    return .{ .id = resolved_id, .msgs = inner };
}

fn countExistingTurns(io: Io, file: Io.File, file_len: u64) u64 {
    if (file_len == 0) return 0;
    var turns: u64 = 0;
    var off: u64 = 0;
    var buf: [4096]u8 = undefined;
    while (off < file_len) {
        const want: usize = @intCast(@min(@as(u64, buf.len), file_len - off));
        const n = file.readPositionalAll(io, buf[0..want], off) catch break;
        if (n == 0) break;
        turns +|= @intCast(std.mem.count(u8, buf[0..n], "\n"));
        off += n;
    }
    return turns;
}

/// Reopens `<session_dir>/<id>.jsonl` for appending (creating it with `0o600`
/// if missing) so `--resume <id|last>` continues logging to the same session
/// file and updating the same `<id>.msgs.json` snapshot.
pub noinline fn reopen(
    io: Io,
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    session_dir: []const u8,
    id: []const u8,
    model: []const u8,
) ?Session {
    @branchHint(.cold);
    if (session_dir.len == 0) return null;
    const clean_id = stripSessionSuffix(id);
    if (!isValidSessionId(clean_id)) return null;

    const shown = chat.safeTextAll(arena, session_dir);
    const resolved = std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena) catch |err| {
        net.note(io, arena, "microagent: the working directory could not be read ({s}), so no session log is kept under {s}\n", .{ @errorName(err), shown });
        return null;
    };
    const cwd = recordCwd(io, arena, env, resolved);
    ensureDir(io, arena, session_dir, "microagent: the session directory {s} could not be created ({s}); the rest of this run is not recorded\n") catch {
        return null;
    };
    const id_copy = arena.dupe(u8, clean_id) catch return null;
    const name = arena.print("{s}.jsonl", .{id_copy}) catch |err| {
        net.note(io, arena, "microagent: a session log name under {s} could not be built ({s}); this run records no usage\n", .{ shown, @errorName(err) });
        return null;
    };
    const path = std.fs.path.join(arena, &.{ session_dir, name }) catch |err| {
        net.note(io, arena, "microagent: a session log path under {s} could not be built ({s}); this run records no usage\n", .{ shown, @errorName(err) });
        return null;
    };
    const file = std.Io.Dir.createFileAbsolute(io, path, .{
        .read = true,
        .truncate = false,
        .permissions = log_file_mode,
        .lock = .exclusive,
    }) catch |err| {
        net.note(io, arena, "microagent: the session log under {s} could not be reopened ({s}); this run records no usage\n", .{ shown, @errorName(err) });
        return null;
    };
    const end_pos = file.length(io) catch 0;
    const existing_turns = countExistingTurns(io, file, end_pos);
    return .{
        .file = file,
        .id = id_copy,
        .cwd = cwd,
        .model = model,
        .dir = session_dir,
        .shown_dir = shown,
        .cwd_json = spellJsonString(arena, cwd),
        .model_json = spellJsonString(arena, model),
        .cwd_spelled_from = cwd,
        .model_spelled_from = model,
        .pinned_ns = null,
        .pinned = .init(false),
        .turn = existing_turns,
        .write_offset = end_pos,
        .scratch_arena = arena,
    };
}

/// The `cwd` a record carries, which is the resolved working directory with
/// the account's own home cut off its front.
///
/// A working directory under a home directory carries the account name in it:
/// `/home/alice/Desktop/Projects/microagent` says who was working, and the
/// store keeps 200 of those records in the clear under that same home. So the
/// name is dropped and the part under it kept, which is what a monitor reads
/// the field for: two runs in `~/src/a` and `~/src/b` are still two
/// directories, and a run from `~/src/a` and one from `~/work/a` are still told
/// apart. The prefix a record gets is spelled rather than implicit, so a reader
/// can tell a home-relative directory from an absolute one without asking the
/// machine that wrote it.
///
/// A directory that is not under the home keeps its whole path, because the
/// components under the home are the only part that identifies a tree there: a
/// benchmark container runs in `/workspace/repo` and `/workspace` alone would
/// not tell two of its trials apart. `$HOME` itself records as the one marker
/// below, the directory under the home with nothing after it.
///
/// The home is cut only on a real boundary. A home spelled `/home/alice` does
/// not make `/home/alice2/secret` a child of it, so the tail is only taken
/// when the home is a whole path prefix of the directory, and a directory
/// equal to the home is the marker rather than a `.` a reader would have to
/// recognize.
/// `text` spelled as a JSON string in the arena, or its empty spelling when
/// the arena cannot spell it. A store opened through `openAt` spells its
/// `cwd` and `model` once here so a record only copies the spelling, and a
/// store built by hand does the same on its first record. The empty spelling
/// is what `writeJsonString` writes for empty text, so a fallback that
/// cannot spell still contributes the two quotes a record needs.
fn spellJsonString(arena: std.mem.Allocator, text: []const u8) []const u8 {
    // One allocation, transferred: initCapacity reserves the raw size so
    // plain ASCII (the ordinary cwd/model) never grows, and toOwnedSlice
    // hands the buffer over instead of dupe-copying it and freeing the
    // original -- the old pair copied every spelling twice.
    var aw = std.Io.Writer.Allocating.initCapacity(arena, text.len +| 2) catch std.Io.Writer.Allocating.init(arena);
    errdefer aw.deinit();
    chat.writeJsonString(&aw.writer, text) catch return "\"\"";
    return aw.toOwnedSlice() catch return "\"\"";
}

/// Whether `spelling` is `text` with nothing to escape between its quotes:
/// every byte identical and neither quote escaped. A spelling holding an
/// escape (`\"`, `\\`, `\n`, …) never matches here, so a field needing
/// escapes is re-spelled on each record rather than trusted from a stale
/// copy. That is the safe direction: the check costs a compare and never
/// lets a wrong spelling through.
fn spelledAs(spelling: []const u8, text: []const u8, from: []const u8) bool {
    if (spelling.len < 2 or spelling[0] != '"' or spelling[spelling.len - 1] != '"') return false;
    if (from.ptr == text.ptr and from.len == text.len) return true;
    return std.mem.eql(u8, spelling[1 .. spelling.len - 1], text);
}

fn recordCwd(io: Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, resolved: []const u8) []const u8 {
    const home = net.homeDir(env) orelse return resolved;
    const raw_home = net.trimEnvValue(home);
    const trimmed = std.mem.trimEnd(u8, raw_home, std.fs.path.sep_str);
    // Fast path: `resolved` is already a `realpath`, so when it already equals
    // or lies under the trimmed `$HOME` spelling, no extra `realpath($HOME)`
    // syscall is needed (symlinked or APFS-normalized homes fall through to
    // `homeSpelling` below).
    if (trimmed.len > 0 and std.fs.path.isAbsolute(trimmed)) {
        if (std.mem.eql(u8, resolved, trimmed)) return home_marker;
        if (std.mem.startsWith(u8, resolved, trimmed)) {
            const tail = resolved[trimmed.len..];
            if (tail[0] == std.fs.path.sep) {
                return arena.print("{s}{s}{s}", .{ home_marker, std.fs.path.sep_str, tail[1..] }) catch resolved;
            }
        }
    }
    const root = homeSpelling(io, arena, raw_home);
    if (root.len == 0 or !std.fs.path.isAbsolute(root)) return resolved;
    if (std.mem.eql(u8, resolved, root)) return home_marker;
    if (!std.mem.startsWith(u8, resolved, root)) return resolved;
    const tail = resolved[root.len..];
    if (tail[0] != std.fs.path.sep) return resolved;
    return arena.print("{s}{s}{s}", .{ home_marker, std.fs.path.sep_str, tail[1..] }) catch resolved;
}

/// `home` as the filesystem spells the directory, or the value itself when no
/// directory holds it.
///
/// One directory has one spelling on the machine and more than one in Unicode:
/// a filesystem that normalizes names (APFS) resolves the NFC and the NFD
/// spelling of one name to the same directory and answers the stored spelling
/// to a lookup in either. `HOME` is set from the account record, so it can hold
/// the NFC name while `getcwd` reports the NFD one of the same directory;
/// compared byte for byte the two are different paths, and the whole path,
/// account name and all, went into the record. `resolved` is a `realpath`
/// already, so the resolved spelling of the home is the one that cuts.
fn homeSpelling(io: Io, arena: std.mem.Allocator, home: []const u8) []const u8 {
    if (!std.fs.path.isAbsolute(home)) return home;
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, home, arena) catch return home;
    if (real.len > 1 and real[real.len - 1] == std.fs.path.sep) return real[0 .. real.len - 1];
    return real;
}

/// The marker a `cwd` carries in front of the part under the home, so a reader
/// tells a home-relative directory from an absolute one. It is not a path: no
/// directory is named this, and a reader that resolved it would find nothing.
const home_marker = "~";

test "a record's cwd is the part of the working directory under the home" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const sep = std.fs.path.sep_str;

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/alice");

    // The case this is for: the account name is in the path and is not in the
    // record, while the directory still reads as the one the run worked in.
    try std.testing.expectEqualStrings(
        "~" ++ sep ++ "Desktop" ++ sep ++ "Projects" ++ sep ++ "microagent",
        recordCwd(std.testing.io, arena, &env, "/home/alice/Desktop/Projects/microagent"),
    );
    try std.testing.expectEqualStrings("~", recordCwd(std.testing.io, arena, &env, "/home/alice"));
    try std.testing.expectEqualStrings("~" ++ sep ++ "a", recordCwd(std.testing.io, arena, &env, "/home/alice/a"));

    // A home an image or a wrapper spells with a trailing separator is the
    // same directory, and the record has to read the same way: the separator
    // is not part of the home, so it is taken off before the cut rather than
    // leaving `/home/alice/a` whole with the account name in it.
    try env.put("HOME", "/home/alice/");
    try std.testing.expectEqualStrings("~" ++ sep ++ "Desktop" ++ sep ++ "microagent", recordCwd(std.testing.io, arena, &env, "/home/alice/Desktop/microagent"));
    try std.testing.expectEqualStrings("~", recordCwd(std.testing.io, arena, &env, "/home/alice"));
    try env.put("HOME", "/home/alice//");
    try std.testing.expectEqualStrings("~" ++ sep ++ "a", recordCwd(std.testing.io, arena, &env, "/home/alice/a"));

    // The home the rest of this test uses, restored: the cases below are about
    // a boundary the cut does or does not have, not about a separator on the
    // end of the home.
    try env.put("HOME", "/home/alice");

    // A sibling whose name merely starts with the home's is not under it, and
    // cutting it would write `/home/alice2/secret` as `~2/secret`.
    try std.testing.expectEqualStrings("/home/alice2/secret", recordCwd(std.testing.io, arena, &env, "/home/alice2/secret"));
    // Outside the home the whole path is kept: a benchmark container runs in
    // `/workspace/repo`, and dropping the prefix would leave one directory for
    // every trial in it.
    try std.testing.expectEqualStrings("/workspace/repo", recordCwd(std.testing.io, arena, &env, "/workspace/repo"));
    try std.testing.expectEqualStrings("/tmp", recordCwd(std.testing.io, arena, &env, "/tmp"));
    try std.testing.expectEqualStrings("/var/qwerty/data", recordCwd(std.testing.io, arena, &env, "/var/qwerty/data"));

    // No home to cut against leaves the path as it is, and so does a home that
    // is not an absolute path: neither is a prefix of the directory, so
    // nothing is cut that was not a boundary.
    var bare: std.process.Environ.Map = .init(std.testing.allocator);
    defer bare.deinit();
    try std.testing.expectEqualStrings("/home/alice/x", recordCwd(std.testing.io, arena, &bare, "/home/alice/x"));
    try env.put("HOME", "relative");
    try std.testing.expectEqualStrings("/home/alice/x", recordCwd(std.testing.io, arena, &env, "/home/alice/x"));
    try env.put("HOME", "  ");
    try std.testing.expectEqualStrings("/home/alice/x", recordCwd(std.testing.io, arena, &env, "/home/alice/x"));

    // A directory shorter than the home, and one sharing a leading component
    // but not the whole prefix. Both used to slice past the end of the
    // directory and abort the run before its first request.
    try env.put("HOME", "/home/alice/long/home/path");
    try std.testing.expectEqualStrings("/home/alice/src", recordCwd(std.testing.io, arena, &env, "/home/alice/src"));
    try env.put("HOME", "/workspace/repository");
    try std.testing.expectEqualStrings("/workspace/src", recordCwd(std.testing.io, arena, &env, "/workspace/src"));
    try std.testing.expectEqualStrings("/workspace", recordCwd(std.testing.io, arena, &env, "/workspace"));
    // Still under the home on a real boundary, with the home merely longer
    // than the directory that replaced its tail.
    try std.testing.expectEqualStrings(
        "~" ++ sep ++ "src",
        recordCwd(std.testing.io, arena, &env, "/workspace/repository/src"),
    );
}

test "a home spelled in the other normalization still cuts the record" {
    var f = try StoreFixture.init(std.testing.allocator);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();
    const base = try f.path();

    // One directory, two spellings: the kernel reports the one the directory
    // was made with, and `HOME` carries the one an account record typed.
    const nfd = "So\u{308}me";
    const nfc = "S\u{f6}me";
    if (std.mem.eql(u8, nfd, nfc)) {
        std.debug.print("\nskipped: the two spellings are byte-identical here, so the normalization mismatch is not shown here\n", .{});
        return error.SkipZigTest;
    }
    try f.tmp.dir.createDirPath(io, nfd);
    const made = try std.fs.path.join(arena, &.{ base, nfd });
    const kernel = std.Io.Dir.cwd().realPathFileAlloc(io, made, arena) catch {
        std.debug.print("\nskipped: the directory just created could not be resolved, so the normalization mismatch is not shown here\n", .{});
        return error.SkipZigTest;
    };
    // A filesystem that stores one spelling cannot show the mismatch.
    if (!std.mem.endsWith(u8, kernel, nfd)) {
        std.debug.print("\nskipped: this filesystem stores one spelling, so the normalization mismatch is not shown here\n", .{});
        return error.SkipZigTest;
    }
    // ext4 and most Linux filesystems compare names byte for byte, so the
    // other spelling names no directory and there is nothing to resolve.
    f.tmp.dir.access(io, nfc, .{}) catch {
        std.debug.print("\nskipped: this filesystem does not resolve the other spelling, so the normalization mismatch is not shown here\n", .{});
        return error.SkipZigTest;
    };
    const typed = try std.fs.path.join(arena, &.{ base, nfc });

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", typed);

    // `resolved` is what `getcwd` reports, the stored spelling; the home the
    // environment names is the other spelling of the same directory. Kept
    // whole, the record carries the account name it was written to hide.
    const resolved = try std.fs.path.join(arena, &.{ kernel, "project" });
    try std.testing.expectEqualStrings("~" ++ std.fs.path.sep_str ++ "project", recordCwd(io, arena, &env, resolved));
}

/// The stamp a run's log takes its name from, a clock reading in nanoseconds. A
/// clock set before 1970 reads negative, and a name that begins with `-` is one
/// `logName` refuses to parse, so the log would be written and never pruned.
/// Zero sorts as the oldest name, which is the order a stamp saying nothing
/// about the time should have.
fn logStamp(now_ns: i128) u128 {
    return if (now_ns < 0) 0 else @intCast(now_ns);
}

/// The stamp a record's `ts` field carries, in milliseconds since the epoch,
/// from a clock reading in nanoseconds.
///
/// The same clamp `logStamp` applies, for the same machine: a clock set before
/// 1970 reads negative, and a negative epoch is not an instant a monitor can
/// order against the positive ones the rest of the store holds. Zero is the
/// reading that says nothing about the time, which is all a clock before the
/// epoch says.
///
/// The far end is held too, and for the reason the near end is. The clock is
/// a signed `i96`, and divided into milliseconds it still reaches past what
/// an `i64` holds, so a machine whose wall clock is set far ahead reaches the
/// same narrowing the other way: `@intCast` traps a checked build. Both ends
/// saturate rather than wrap, because a record that carries a stamp no reader
/// can order is worth less than one carrying the largest stamp there is.
///
/// The width is `i128` rather than the clock's own `i96` so one reading can
/// serve both stamps of a run: `logStamp` names the log from it and this
/// writes the record, and `openAt` hands the same value to both. A reading is
/// at most `i96` wide, so the wider parameter accepts everything a clock can
/// hand it.
fn recordStampMs(now_ns: i128) i64 {
    if (now_ns < 0) return 0;
    const ms = @divTrunc(now_ns, std.time.ns_per_ms);
    if (ms > std.math.maxInt(i64)) return std.math.maxInt(i64);
    return @intCast(ms);
}

/// Session logs kept on disk. The store is a per-run directory that nothing
/// ever deleted from, so a machine running gauntlet loops accumulated one file
/// per review forever; a monitor reads the recent runs, not the whole history.
const max_session_logs = 200;

/// How long a log is kept whatever the count says, in days. The count alone is
/// not a retention period: it bounds the store on a machine that runs often and
/// bounds nothing at all on one that runs a few times a week, where two hundred
/// logs is four years of the working directory each record names. Thirty days
/// is well past the gap a monitor polling a running session has, and a log
/// older than it describes a run no reader is following.
///
/// Stated in days rather than in nanoseconds because the window is a policy
/// read back to the operator in days, and a day count derived by dividing the
/// nanosecond constant is one edit away from naming a window nobody chose.
const max_session_log_age_days: u64 = 30;
const ns_per_day: u128 = 24 * 60 * 60 * std.time.ns_per_s;
const max_session_log_age_ns: u128 = max_session_log_age_days * ns_per_day;

/// Age-only deletions allowed in one prune pass. A clock jumped forward past
/// every stamp makes the age window empty the store in one pass, with no
/// soft-delete window and no copy elsewhere: the only durable record of those
/// runs gone before anyone reads the prune note. Capping the pass spreads a
/// genuinely old store over later runs (which convert the remainder to
/// ordinary over-count deletions) and leaves a jumped clock holding at most
/// this many more logs than the count window would take, each run named.
/// Count-window deletions are not capped: they are what bound a busy store.
const max_age_prune_per_pass = 10;

/// Whether a log's name is further in the past than the age window allows,
/// against the clock reading the run that is pruning.
///
/// A clock at or before the epoch expires nothing: `logStamp` clamps a stamp
/// written by such a machine to zero, and a store of zero-stamped logs is a
/// machine whose clock is wrong rather than one whose logs are old. A stamp
/// past the reading is a clock that was set back between two runs, not a log
/// from the future, so it is not expired either: a wrong clock in that
/// direction must not empty a store that is under the count window.
fn stampExpired(stamp: u128, now_ns: i128) bool {
    return expiredBefore(stamp, expiryCutoff(now_ns));
}

/// The frame-invariant half of `stampExpired`: the reading `now_ns` fixed
/// once can expire only stamps at or below the cutoff it names (and nothing
/// when it is not a usable reading at all). The prune prefix walk tests
/// every sorted stamp against one reading, so it hoists this rather than
/// re-deriving -- and re-branching on -- the same frame constant per log.
/// `null` is the cutoff that expires nothing.
fn expiryCutoff(now_ns: i128) ?u128 {
    if (now_ns <= 0) return null;
    return @intCast(now_ns);
}

fn expiredBefore(stamp: u128, cutoff: ?u128) bool {
    const now = cutoff orelse return false;
    if (stamp > now) return false;
    return now - stamp > max_session_log_age_ns;
}

/// The two numbers a log's name is made of: the clock stamp of the run, and
/// the `-N` a run that read the same stamp was given rather than the first
/// one's log.
const LogName = struct {
    stamp: u128,
    attempt: usize,

    /// Whether `self` is the older of the two by the numbers a name carries.
    /// The pruner breaks a tie on the path, which a name alone cannot say, so
    /// a harness holding only names compares keys that may well be equal.
    fn olderThan(self: LogName, other: LogName) bool {
        if (self.stamp != other.stamp) return self.stamp < other.stamp;
        return self.attempt < other.attempt;
    }
};

/// The numbers behind a name `createSessionLog` could have written, or null
/// for anything else. The suffixed names matter as much as the plain ones here:
/// a machine whose clock repeats a stamp is exactly the machine whose store
/// fills with the logs a re-run wrote beside the first, and a retention window
/// that skipped them would bound nothing on it.
///
/// A stamp too wide for the parse is not a name this program wrote, so it is
/// left alone rather than deleted as though it were ours.
fn logName(name: []const u8) ?LogName {
    if (!std.mem.endsWith(u8, name, ".jsonl")) return null;
    return parseLogStem(name[0 .. name.len - ".jsonl".len]);
}

fn parseLogStem(stem: []const u8) ?LogName {
    if (stem.len == 0) return null;
    // Fast u64 accumulation for the first 19 digits (10^19 - 1 < maxInt(u64),
    // covering every real nanosecond timestamp through year 2262) avoids a
    // checked 128-bit multiply per digit, promoting to checked u128 only past
    // 19 digits. Verdicts are identical for every edge case (empty, leading
    // zero, trailing dash, `-0`, non-digit, u128/usize overflow).
    var stamp64: u64 = 0;
    var stamp128: u128 = 0;
    var wide_stamp = false;
    var attempt: usize = 0;
    var stamp_digits: usize = 0;
    var attempt_digits: usize = 0;
    var in_attempt = false;
    const safe_usize_digits: usize = if (@sizeOf(usize) >= 8) 19 else 9;

    for (stem) |c| {
        if (!in_attempt and c == '-') {
            in_attempt = true;
            continue;
        }
        const digit = c -% '0';
        if (digit > 9) return null;
        if (!in_attempt) {
            stamp_digits += 1;
            if (!wide_stamp) {
                if (stamp_digits <= 19) {
                    stamp64 = stamp64 * 10 + digit;
                } else {
                    wide_stamp = true;
                    stamp128 = @as(u128, stamp64) * 10 + digit;
                }
            } else {
                stamp128 = std.math.mul(u128, stamp128, 10) catch return null;
                stamp128 = std.math.add(u128, stamp128, digit) catch return null;
            }
        } else {
            attempt_digits += 1;
            if (attempt_digits <= safe_usize_digits) {
                attempt = attempt * 10 + digit;
            } else {
                attempt = std.math.mul(usize, attempt, 10) catch return null;
                attempt = std.math.add(usize, attempt, digit) catch return null;
            }
        }
    }
    if (stamp_digits == 0) return null;
    if (stamp_digits > 1 and stem[0] == '0') return null;
    if (in_attempt and attempt_digits == 0) return null;
    if (in_attempt and stem[stamp_digits + 1] == '0') return null;
    return .{ .stamp = if (wide_stamp) stamp128 else stamp64, .attempt = attempt };
}

/// Deletes the oldest logs past `max_session_logs`, and every log older than
/// `max_session_log_age_ns` whatever the count says. The oldest is read off the
/// numbers the name carries rather than off its bytes: `-` sorts below every
/// digit and a short stamp sorts below a long one, so a lexicographic sort puts
/// a re-run's `<stamp>-1.jsonl` ahead of the `<stamp>.jsonl` that was written
/// before it, and hands the retention window the wrong file of the pair. Only
/// this program's own `<digits>[-<digits>].jsonl` files are touched.
///
/// `now_ns` is the run's own clock reading, taken by the caller so the two
/// prunes `open` makes and the name this run writes all read one instant. The
/// age window is the half that is a retention period rather than a size: the
/// count is a bound on a busy machine and nothing at all on an idle one, and
/// what a log names is the directory the run worked in, which carries the
/// account name of whoever ran it.
///
/// A walk that fails part way through leaves a list of only the names it
/// reached, and pruning from that list is not a smaller prune: the entries
/// still standing are the ones the walk never saw, so the files deleted are
/// whichever of the seen ones sort lowest rather than the oldest ones in the
/// store. The whole pass is abandoned instead, and the run is told, because a
/// store that keeps growing is a cost while logs this run did not mean to
/// delete are the data.
///
/// A delete that fails is the same failure with no way to see it: the count
/// still drops by one, so the store looks pruned and is not, and it happens
/// again on the next run. The failures are counted and named once.
///
/// Through the cwd, the way `open` creates the directory and `createSessionLog`
/// creates the log: `createFileAbsolute` is a `cwd`-relative create, not a
/// checked one, so `MICROAGENT_SESSION_DIR=logs/x` names a store the run really
/// opens where it was asked for.
fn pruneSessions(io: Io, arena: std.mem.Allocator, session_dir: []const u8, now_ns: i128) usize {
    return pruneSessionsTo(io, arena, session_dir, max_session_logs, now_ns);
}

/// The note for a list the walk could not finish, however far it got: a read
/// that failed, a name that would not copy, an entry that would not fit. All
/// three leave the same thing behind, a partial list, and all three are
/// abandoned the same way, because pruning from a partial list is not a smaller
/// prune: the entries still standing are the ones the walk never saw, so the
/// files deleted would be whichever of the seen ones sort lowest rather than
/// the oldest in the store. The note carries the count so an operator reading
/// it can tell an empty store from one this run walked for a while, and it is
/// one function so the three cannot drift into three different sentences.
/// `shown` is the escaped directory, which every note in the pruner shares.
fn partialList(io: Io, arena: std.mem.Allocator, shown: []const u8, seen: usize, err: anyerror) void {
    net.note(io, arena, "microagent: the session store under {s} could not be listed past {d} of its logs ({s}); nothing is pruned, because pruning from a partial list would delete whichever logs it saw rather than the oldest ones\n", .{
        shown, seen, @errorName(err),
    });
}

/// The pruner, with the window it keeps and the clock it measures the age
/// window against as arguments rather than constants, so the fuzz harness can
/// put a handful of names over a window of two and check what the delete loop
/// does with them, and a test can name a store a hundred days old without
/// waiting for it.
/// Returns how many logs it deleted, which is zero for every path that gives
/// up and the number the delete loop removed otherwise. The count is what the
/// tests read: a run that reports a delete it did not make, and one that makes
/// a delete it cannot report, both leave the same directory behind, so the
/// note text cannot tell them apart.
/// The file whose flock serializes prunes of one store. Not a `.jsonl` name,
/// so neither the pruner nor a monitor reads it as a log. Left in place when
/// released rather than unlinked: unlinking a lock file another process may
/// already hold open would let a third process lock a fresh inode past it,
/// the same reason the update lock file is kept (see `install_lock_suffix`).
const prune_lock_name = ".prune.lock";

const digits_100: [200]u8 = blk: {
    var tbl: [200]u8 = undefined;
    for (0..100) |i| {
        tbl[i * 2] = @intCast('0' + (i / 10));
        tbl[i * 2 + 1] = @intCast('0' + (i % 10));
    }
    break :blk tbl;
};

fn formatU64Dec(buf: []u8, val: u64) usize {
    var tmp: [20]u8 = undefined;
    var n = val;
    var pos: usize = tmp.len;
    while (n >= 100) {
        const rem: usize = @intCast((n % 100) * 2);
        n /= 100;
        pos -= 2;
        tmp[pos] = digits_100[rem];
        tmp[pos + 1] = digits_100[rem + 1];
    }
    if (n >= 10) {
        const rem: usize = @intCast(n * 2);
        pos -= 2;
        tmp[pos] = digits_100[rem];
        tmp[pos + 1] = digits_100[rem + 1];
    } else {
        pos -= 1;
        tmp[pos] = @intCast('0' + n);
    }
    const len = tmp.len - pos;
    @memcpy(buf[0..len], tmp[pos..]);
    return len;
}

/// Formats a canonical `LogName` back into its exact filename (`<stamp>.jsonl`
/// or `<stamp>-<attempt>.jsonl`). Because `logName` accepts only canonical
/// `{d}` spellings with no leading zeros and no `-0`, this is an exact inverse.
fn formatLogName(buf: *[80]u8, key: LogName) []const u8 {
    if (key.stamp <= std.math.maxInt(u64)) {
        var len = formatU64Dec(buf, @intCast(key.stamp));
        if (key.attempt != 0) {
            buf[len] = '-';
            len += 1;
            len += formatU64Dec(buf[len..], @intCast(key.attempt));
        }
        @memcpy(buf[len..][0..".jsonl".len], ".jsonl");
        return buf[0 .. len + ".jsonl".len];
    }
    if (key.attempt == 0) {
        return std.fmt.bufPrint(buf, "{d}.jsonl", .{key.stamp}) catch unreachable;
    }
    return std.fmt.bufPrint(buf, "{d}-{d}.jsonl", .{ key.stamp, key.attempt }) catch unreachable;
}

fn logNameLessThan(_: void, a: LogName, b: LogName) bool {
    return a.olderThan(b);
}

/// Introselect: partitions `items` in O(N) average / O(N log N) worst-case time
/// so that `items[0..k]` contains the `k` oldest entries and `items[k..]` the rest.
fn selectOldest(items: []LogName, k: usize) void {
    if (k == 0 or k >= items.len) return;
    var lo: usize = 0;
    var hi: usize = items.len;
    var depth: usize = 2 * (@bitSizeOf(usize) - @clz(items.len));
    while (hi - lo > 32) {
        if (depth == 0) {
            std.mem.sort(LogName, items[lo..hi], {}, logNameLessThan);
            return;
        }
        depth -= 1;
        const mid = lo + (hi - lo) / 2;
        const last = hi - 1;
        if (items[mid].olderThan(items[lo])) std.mem.swap(LogName, &items[lo], &items[mid]);
        if (items[last].olderThan(items[lo])) std.mem.swap(LogName, &items[lo], &items[last]);
        if (items[last].olderThan(items[mid])) std.mem.swap(LogName, &items[mid], &items[last]);
        const pivot = items[mid];
        var i = lo;
        var j = hi;
        while (true) {
            while (items[i].olderThan(pivot)) i += 1;
            j -= 1;
            while (pivot.olderThan(items[j])) j -= 1;
            if (i >= j) break;
            std.mem.swap(LogName, &items[i], &items[j]);
            i += 1;
        }
        const split = j + 1;
        if (k == split) return;
        if (k < split) {
            hi = split;
        } else {
            lo = split;
        }
    }
    std.mem.sort(LogName, items[lo..hi], {}, logNameLessThan);
}

fn pruneSessionsTo(io: Io, arena: std.mem.Allocator, session_dir: []const u8, keep: usize, now_ns: i128) usize {
    return pruneSessionsToShown(io, arena, session_dir, null, keep, now_ns);
}

fn pruneSessionsToShown(io: Io, arena: std.mem.Allocator, session_dir: []const u8, pre_shown: ?[]const u8, keep: usize, now_ns: i128) usize {
    var shown_cache: ?[]const u8 = pre_shown;
    var dir = std.Io.Dir.openDir(std.Io.Dir.cwd(), io, session_dir, .{ .iterate = true }) catch |err| {
        const shown = shown_cache orelse chat.safeTextAll(arena, session_dir);
        net.note(io, arena, "microagent: the session store under {s} could not be read for pruning ({s}); it is not pruned and is left as it stands\n", .{ shown, @errorName(err) });
        return 0;
    };
    defer dir.close(io);

    // Two runs starting together prune from the same walk: each lists the
    // store, settles on the same oldest prefix, and unlinks it, so the second
    // counts failures for names the first already took, and a name deleted
    // and re-created between one run's walk and its delete loop (a clamped
    // clock reuses stamps, so a later run takes a freed name) is unlinked
    // from under the run now writing it. Holding one flock from the walk
    // through the deletes makes the list a prune actually deletes from, and
    // a store whose lock cannot be taken is left unpruned, as a partial
    // walk is: pruning from an unlocked snapshot is the failure above.
    // Advisory only, and every pruner of this store takes it. A crashed
    // holder loses the lock with its descriptor, so no later run wedges.
    var prune_lock = dir.createFile(io, prune_lock_name, .{ .read = true, .truncate = false, .lock = .exclusive, .permissions = log_file_mode }) catch |err| {
        const shown = shown_cache orelse chat.safeTextAll(arena, session_dir);
        net.note(io, arena, "microagent: the session store under {s} could not be locked for pruning ({s}); it is not pruned and is left as it stands\n", .{ shown, @errorName(err) });
        return 0;
    };
    defer prune_lock.close(io);

    // Flat `LogName` keys in a 256-entry stack buffer (covering the 200-log
    // retention window with zero heap allocations and zero run-arena retention),
    // spilling directly to `page_allocator` (so growth remaps/frees old pages
    // rather than retaining dead doubling slabs in an arena) when >256 logs exist.
    const stack_cap = 256;
    var stack_buf: [stack_cap]LogName = undefined;
    var stack_len: usize = 0;
    var overflow_list: std.ArrayList(LogName) = .empty;
    defer overflow_list.deinit(std.heap.page_allocator);
    var using_overflow = false;

    // The expiry cutoff is a frame invariant of this walk: one reading
    // (`now_ns`), tested against every stamp.
    const cutoff = expiryCutoff(now_ns);
    var any_expired = false;

    // Top level only: `createSessionLog` writes directly in the store, so a
    // nested file is never this program's log. Iterating one level avoids
    // opening every subdirectory a tool left in the store (open + read per
    // entry) and avoids counting nested namesakes toward the window.
    {
        var it = dir.iterate();
        while (true) {
            const entry = it.next(io) catch |err| {
                const seen = if (using_overflow) overflow_list.items.len else stack_len;
                const shown = shown_cache orelse chat.safeTextAll(arena, session_dir);
                partialList(io, arena, shown, seen, err);
                return 0;
            } orelse break;
            if (entry.kind != .file) continue;
            const key = logName(entry.name) orelse continue;
            if (!any_expired and expiredBefore(key.stamp, cutoff)) any_expired = true;
            if (!using_overflow) {
                if (stack_len < stack_cap) {
                    stack_buf[stack_len] = key;
                    stack_len += 1;
                } else {
                    overflow_list.ensureTotalCapacity(std.heap.page_allocator, stack_cap * 2) catch |err| {
                        const shown = shown_cache orelse chat.safeTextAll(arena, session_dir);
                        partialList(io, arena, shown, stack_len, err);
                        return 0;
                    };
                    overflow_list.appendSliceAssumeCapacity(stack_buf[0..stack_len]);
                    overflow_list.appendAssumeCapacity(key);
                    using_overflow = true;
                }
            } else {
                overflow_list.append(std.heap.page_allocator, key) catch |err| {
                    const shown = shown_cache orelse chat.safeTextAll(arena, session_dir);
                    partialList(io, arena, shown, overflow_list.items.len, err);
                    return 0;
                };
            }
        }
    }

    const items: []LogName = if (using_overflow) overflow_list.items else stack_buf[0..stack_len];
    // Fast path: under the count window and nothing expired, so nothing can be
    // deleted and sorting is unnecessary.
    if (items.len <= keep and !any_expired) return 0;

    // `expiredBefore` is monotone decreasing in `stamp`, so if any entry is
    // expired, the minimum (oldest) entry is guaranteed expired.
    const first_expired = any_expired;
    const kept_from = items.len -| keep;
    var deleting: usize = 0;
    var age_deleting: usize = 0;
    var capped = false;

    if (items.len <= 512) {
        // Small store: full sort is microseconds and keeps deterministic delete order.
        std.mem.sort(LogName, items, {}, logNameLessThan);
        var i: usize = 0;
        while (i < items.len) : (i += 1) {
            const over_count = i < kept_from;
            const expired = expiredBefore(items[i].stamp, cutoff);
            if (!over_count and !expired) break;
            if (!over_count and age_deleting >= max_age_prune_per_pass) break;
            if (!over_count) age_deleting += 1;
            deleting += 1;
        }
        capped = i < items.len and age_deleting >= max_age_prune_per_pass;
    } else {
        // Large store (10k+ sessions): O(N) selection partitions the `kept_from`
        // oldest over-count entries from the `keep`-entry tail without sorting
        // the entire directory. Only sort the `keep`-entry tail if expired logs exist.
        if (kept_from > 0 and kept_from < items.len) {
            selectOldest(items, kept_from);
        }
        deleting = kept_from;
        if (any_expired and kept_from < items.len) {
            const tail = items[kept_from..];
            std.mem.sort(LogName, tail, {}, logNameLessThan);
            var j: usize = 0;
            while (j < tail.len) : (j += 1) {
                if (!expiredBefore(tail[j].stamp, cutoff)) break;
                if (age_deleting >= max_age_prune_per_pass) break;
                age_deleting += 1;
                deleting += 1;
            }
            capped = j < tail.len and age_deleting >= max_age_prune_per_pass;
        }
    }
    if (deleting == 0) return 0;

    var failed: usize = 0;
    var first_err: ?anyerror = null;
    // A candidate a live run still holds open is skipped, not deleted: the
    // prune lock above serializes pruners against each other, but a writer
    // never takes it, and unlinking its name sends its later records to an
    // unlinked inode. `createSessionLog` flocks every log it opens, so a
    // non-blocking exclusive attempt distinguishes the two states here, and
    // the delete runs while this pass holds the candidate's lock, so a name
    // cannot be re-created between the check and the unlink the way the
    // prune lock alone once allowed. A skipped log is neither removed nor
    // failed: it stays counted for the window and a later prune, after its
    // writer closes it, takes it. The prefix is not extended past a skipped
    // name, so a store whose oldest prefix is live stays over its window
    // until those runs end rather than deleting newer logs to meet it.
    var removed: usize = 0;
    var name_buf: [80]u8 = undefined;
    for (items[0..deleting]) |key| {
        const name = formatLogName(&name_buf, key);
        var candidate = dir.openFile(io, name, .{ .mode = .read_only }) catch |err| {
            failed += 1;
            if (first_err == null) first_err = err;
            continue;
        };
        // Closed at the end of this candidate, not the end of the pass: a
        // `defer` here would hold every candidate's fd (and, once locked,
        // its flock) until the prune returned, doubling fds against the
        // quota on a large pass and keeping each deleted name's inode
        // locked past its unlink.
        defer candidate.close(io);
        const acquired = candidate.tryLock(io, .exclusive) catch |err| {
            failed += 1;
            if (first_err == null) first_err = err;
            continue;
        };
        if (!acquired) continue;
        // The name may have been unlinked and re-created between the walk
        // and this open: locking the inode now at `name` and deleting
        // the name would then unlink a different, possibly live, log.
        // Compare the locked inode against the name's current inode and
        // skip when they differ, so the delete lands only on the file
        // this pass locked. A name that vanished is a failed delete, not
        // a skipped live log.
        const locked_stat = candidate.stat(io) catch |err| {
            failed += 1;
            if (first_err == null) first_err = err;
            continue;
        };
        const path_stat = dir.statFile(io, name, .{}) catch |err| {
            failed += 1;
            if (first_err == null) first_err = err;
            continue;
        };
        if (locked_stat.inode != path_stat.inode) continue;
        dir.deleteFile(io, name) catch |err| {
            failed += 1;
            if (first_err == null) first_err = err;
            continue;
        };
        const stem_len = name.len - ".jsonl".len;
        var msgs_buf: [96]u8 = undefined;
        @memcpy(msgs_buf[0..stem_len], name[0..stem_len]);
        @memcpy(msgs_buf[stem_len..][0..msgs_file_suffix.len], msgs_file_suffix);
        dir.deleteFile(io, msgs_buf[0 .. stem_len + msgs_file_suffix.len]) catch {};
        removed += 1;
    }
    if (failed != 0) {
        const shown = shown_cache orelse blk: {
            const s = chat.safeTextAll(arena, session_dir);
            shown_cache = s;
            break :blk s;
        };
        net.note(io, arena, "microagent: {d} of {d} session logs under {s} could not be deleted ({s}); the store stays over its {d}-log limit and holds logs past the {d}-day age window until they can be\n", .{
            failed, deleting, shown, @errorName(first_err.?), keep, max_session_log_age_days,
        });
    }
    // A prune past the age window, or of more than one log at once, is named
    // with both counts: the age window is the half a jumped-forward clock can
    // empty a store through in one pass, and a single-log over-count prune is
    // the ordinary case a busy machine hits every run. Only a prune that
    // deleted something is named, so a pass that deleted nothing has no line
    // claiming two windows did work they did not.
    // `deleting > 0` is already held by the `removed > 0` arm's reach:
    // `removed` counts only the prefix this loop walked, so a removed log
    // means `items[0]` exists and was expired -- the same test the
    // prefix walk above made at `i == 0`. Reading it back here was a
    // second expiry computation per prune; the walk's own verdict is
    // hoisted into `first_expired` instead.
    if (removed > 1 or (removed > 0 and first_expired)) {
        const shown = shown_cache orelse blk: {
            const s = chat.safeTextAll(arena, session_dir);
            shown_cache = s;
            break :blk s;
        };
        net.note(io, arena, "microagent: {d} of {d} session logs under {s} were pruned ({d}-log limit, {d}-day age window)\n", .{
            removed, items.len, shown, keep, max_session_log_age_days,
        });
    }
    if (capped) {
        const shown = shown_cache orelse blk: {
            const s = chat.safeTextAll(arena, session_dir);
            shown_cache = s;
            break :blk s;
        };
        net.note(io, arena, "microagent: the prune under {s} stopped after {d} age-window deletions; older logs past the {d}-day age window remain and a later run continues the prune\n", .{
            shown, max_age_prune_per_pass, max_session_log_age_days,
        });
    }
    return removed;
}

// A walk that returns before it has finished leaves every directory below the
// point it stopped at open: `SelectiveWalker.deinit` frees the two lists it
// owns and closes nothing, and only the popping half of `next` closes a
// directory as it goes. `pruneSessionsTo` is the one walk in this program with
// early returns inside its loop, and it runs once per run, so each of them
// leaked a handle per level of depth still under it. The walk is drained before
// it is deinited, so the count is the same whatever the loop gave up on.
test "a walk that gives up mid-tree leaves no descriptor behind" {
    if (@import("builtin").os.tag != .linux) {
        std.debug.print("\nskipped: not Linux, so the descriptor count this test holds is not measured here\n", .{});
        return error.SkipZigTest;
    }
    const gpa = std.testing.allocator;
    var f = try StoreFixture.init(gpa);
    defer f.deinit();
    const io = f.io();
    const store = try storeRelative(f.arena(), io, f.tmp);

    // Deep enough that a walk holding the stack has several handles open, with a
    // log at the bottom so the loop is still inside a subdirectory when it
    // gives up. The store a run creates is one level deep; a monitor that
    // reorganised it is what makes it deeper, and the walk does not care.
    const deep = try std.fs.path.join(f.arena(), &.{ store, "a", "b", "c", "d", "e" });
    try f.tmp.dir.createDirPath(io, deep);
    const deep_log = try std.fs.path.join(f.arena(), &.{ store, "a", "b", "c", "d", "e", "1.jsonl" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = deep_log, .data = "" });

    const baseline = try net.openDescriptors(io, f.arena());

    var dir = try std.Io.Dir.cwd().openDir(io, store, .{ .iterate = true });
    defer dir.close(io);
    {
        var walker = try dir.walk(f.arena());
        defer net.drainWalk(io, &walker);
        // The shape `pruneSessionsTo` has: give up as soon as the first file is
        // met, which is while every directory above it is still on the stack.
        while (walker.next(io) catch null) |entry| {
            if (entry.kind == .file) break;
        }
    }
    // The point of the test: whatever the loop did above, and however deep the
    // store was, the drain returned every handle the walk had taken, so the
    // only descriptor still open is the store handle the caller owns.
    try std.testing.expectEqual(baseline + 1, try net.openDescriptors(io, f.arena()));
}

/// Closes the log and clears the slot, so the handle is closed exactly once.
/// `writeRecord` drops a log it cannot write to and closes it there, so
/// a caller that closed a *copy* of the session would close a handle that is
/// already closed: in a debug build that is a panic, and in a release one it
/// closes whatever file descriptor the number has been reused for.
pub fn close(io: Io, session: *?Session) void {
    // Under `write_mutex`, the lock the write path takes: a writer inside
    // `write` finishes its record before the handle goes, a writer arriving
    // after reads the null slot and records nothing rather than writing to a
    // closed handle, and the handle is closed exactly once whichever caller
    // wins the lock. The slot is nulled before the close, as it was when this
    // ran unlocked.
    write_mutex.lockUncancelable(io);
    defer write_mutex.unlock(io);
    const live = session.* orelse return;
    nullSlot(session);
    live.file.close(io);
}

/// How long the model spent on one response. It travels in the record because
/// a monitor's polling gap covers the tools as well: dividing a turn's tokens
/// by that gap reports a rate for a generation that was never continuous.
///
/// `clock` is the one `since` was read on, and it is an argument because the
/// two are not interchangeable: an instant on one clock subtracted from a
/// reading of another is the difference between two unrelated origins, so the
/// clock the caller took its stamp on is the clock this subtracts it from.
pub fn elapsedMs(io: Io, clock: Io.Clock, since: i96) u64 {
    const now = Io.Timestamp.now(io, clock).nanoseconds;
    if (now <= since) return 0;
    // Saturating, like `recordStampMs`: a stamp centuries out makes the
    // millisecond count past what a `u64` holds, and a plain `@intCast`
    // there traps a checked build where a release build would wrap to a
    // near-zero elapsed beside a record that says the run took no time.
    // The subtraction itself can overflow an `i96` the same way (a stamp at
    // its bottom against a reading at its top), so it is widened first and
    // the largest duration answers both ends: the reading that keeps both
    // builds agreeing.
    return net.gapMs(@as(i128, now) - @as(i128, since));
}

/// Whether `session` was opened from a chosen instant (`openAt`), so its
/// records are a function of that instant rather than of the machine clock.
/// A caller with a pinned store reads no elapsed time from the machine:
/// the duration beside a pinned `ts` would be the one leak left in a log
/// whose name and stamps are otherwise spelled in advance.
pub fn isPinned(session: *const ?Session) bool {
    // Only the slot tag and the atomic mirror, read under `slot_mutex`:
    // `close` and `write` null the slot under `write_mutex` + `slot_mutex`,
    // and `write` mutates the payload in place under `write_mutex`, so an
    // unlocked read of the tag raced the null-store and `s.pinned.load`
    // could land on bytes being overwritten with null. Taking this lock
    // alone (never `write_mutex`, in that acquisition order) makes the
    // read see either the whole live payload or the null `close` left.
    slotLock();
    defer slotUnlock();
    if (session.*) |*s| return s.pinned.load(.acquire);
    return false;
}

/// One record per response, into the log this run opened.
///
/// A failure to *open* the log is a null and costs the run nothing, so `open`
/// names it on stderr and the run continues. A failure to *write* one is
/// different: the
/// log was there, the run is producing records, and a store that has gone quiet
/// (a full disk, a directory removed under the run) would otherwise leave the
/// monitor reporting a run that stopped long before it did. It is named once and
/// the log is dropped, so the run is not left appending to a file nothing reads
/// and saying nothing about the gap.
pub fn writeRecord(io: Io, arena: std.mem.Allocator, session: *?Session, elapsed_ms: u64, result: *const chat.ChatResult) void {
    write(io, arena, session, .{ .elapsed_ms = elapsed_ms, .response = result, .http_status = result.http_status, .attempts = result.attempts, .tool_calls = result.tool_records.items });
}

/// One turn whose provider call never answered, as a line of the same shape a
/// response is.
///
/// A record per response is not a record per turn: a run that dies on an HTTP
/// 500, a transport error or a stall on its third request leaves a log whose
/// last line is the second response, and a reader counting records finds a run
/// that ended where it was last heard from rather than one that failed there.
/// The reason is this program's own `@errorName` text. The counters are what
/// `billed` holds when the provider reported usage before the response failed,
/// else zero (a request sent in full may still be billed); a monitor looking
/// for the end of a run finds it.
pub fn writeFailure(io: Io, arena: std.mem.Allocator, session: *?Session, elapsed_ms: u64, failure: []const u8, billed: ?*const chat.ChatResult) void {
    const b = billed orelse return write(io, arena, session, .{ .elapsed_ms = elapsed_ms, .failure = failure });
    write(io, arena, session, .{ .elapsed_ms = elapsed_ms, .failure = failure, .response = b, .http_status = b.http_status, .attempts = b.attempts });
}

/// One call the turn dispatched, as the durable record spells it: the name
/// the provider asked for, whether it succeeded, and how long it took on the
/// run's own clock. The stderr outcome line has the same three facts but no
/// timestamp or turn to join on, and ACP/pipe runs may never see stderr at
/// all, so without this the session log can say a turn asked for tools but
/// not which dependency failed.
const ToolCallRecord = chat.ToolRecord;

/// What one line says about one turn. A turn the provider answered carries the
/// response; a turn it did not carries the reason and no response. One shape
/// rather than two, so a reader does not have to know which of the two a line
/// is before it can read the line.
pub const Record = struct {
    /// The turn's model time, on the run's own clock and taken the same way
    /// `writeRecord`'s caller takes it, so a failed turn's time and a
    /// successful one's are the same measure.
    elapsed_ms: u64,
    /// The response, or null for a call that never answered. A failure record
    /// carries only the counters the provider reported before it failed.
    response: ?*const chat.ChatResult = null,
    /// The `@errorName` for a call that never answered, and empty for one that
    /// did. It is this program's own vocabulary rather than a provider's
    /// message, so it carries no provider bytes and needs nothing but the
    /// escaper every other string in the line gets.
    failure: []const u8 = "",
    /// Calls dispatched for this response, spelled by `finishTurn` from the
    /// same outcomes it writes to stderr. Empty on a failure record and on
    /// a response that asked for no tools.
    tool_calls: []const ToolCallRecord = &.{},
    /// HTTP status of the successful head, or 0 when no head arrived. Lets
    /// a monitor tell a 200 stream apart from a retry that landed on 200
    /// only via `attempts`; a failure record carries it too where known.
    http_status: u16 = 0,
    /// Provider asks spent reaching the head (1 for a clean first try).
    attempts: u32 = 0,
};

fn write(io: Io, arena: std.mem.Allocator, session: *?Session, record: Record) void {
    // The whole record -- counter, spellings, line, write and syncs -- runs
    // under `write_mutex`, so two writers cannot share a turn number,
    // interleave lines, or close the handle under each other, and a writer
    // arriving after a close reads the null slot and records nothing. The
    // error paths below null the slot inline rather than through `close`,
    // which would retake the non-reentrant lock. The lock is taken
    // uncancelably, as the output sinks in `net` take theirs: a cancelled
    // task abandoning a half-counted turn would leave a gap in the numbers
    // a monitor joins on.
    write_mutex.lockUncancelable(io);
    defer write_mutex.unlock(io);
    const s = session.* orelse return;
    // Saturating, like the usage adds in `chat.Usage.add`: a bare `+= 1`
    // traps a checked build at `maxInt(u64)` and wraps to turn 0 in a
    // release build, reusing the first turn's join key. Saturation keeps
    // the last turn's number for every later record instead.
    session.*.?.turn +|= 1;
    const turn = session.*.?.turn;
    // `shown_dir` is `s.dir` escaped once at open, for the reason
    // `createSessionLog` gives: a hostile directory reaches a terminal as
    // text. A store a test builds by hand carries no escaped copy, so it is
    // escaped here once and kept for the next record.
    if (session.*.?.shown_dir.len == 0) session.*.?.shown_dir = chat.safeTextAll(arena, s.dir);
    const shown = session.*.?.shown_dir;
    // `cwd_json` and `model_json` are the spellings open built, kept beside
    // the bare strings they spell. A store built by hand has none, and a
    // caller that reassigns `cwd` or `model` has outgrown the kept spelling:
    // both are spelled here once and kept, and a spelling that no longer
    // spells its field is re-spelled, so a record never carries a stale
    // directory or model. Comparing the field with its spelling is shorter
    // than re-escaping it, and the escape is the cost being kept.
    if (!spelledAs(session.*.?.cwd_json, s.cwd, session.*.?.cwd_spelled_from)) {
        session.*.?.cwd_json = spellJsonString(arena, s.cwd);
        session.*.?.cwd_spelled_from = s.cwd;
    }
    if (!spelledAs(session.*.?.model_json, s.model, session.*.?.model_spelled_from)) {
        session.*.?.model_json = spellJsonString(arena, s.model);
        session.*.?.model_spelled_from = s.model;
    }
    // Read at the write, so a log opened from the wall clock says when each
    // response landed rather than when the file was created: a monitor
    // following a run while it is going deltas these against each other to
    // place a response, and `elapsed_ms` is only readable beside a `ts` that
    // moves with it. The log's *name* is the one reading `open` took, which is
    // right there: a name is written once, so one instant is all it can carry.
    //
    // The pinned reading replaces the clock only for a store opened from a
    // value, and that is the whole of the difference between the two paths.
    // A caller who chose the instant asked for a store it can spell out in
    // advance, and re-reading the machine per record gives it half of one: a
    // name a replay reproduces and a timeline it cannot. `open` does not pin,
    // so a production run is on the clock exactly as before.
    const ts_ms = recordStampMs(s.pinned_ns orelse Io.Clock.real.now(io).nanoseconds);
    const line = sessionRecordInto(session.*.?.scratch_arena, &session.*.?.line_scratch, ts_ms, turn, session.*.?.cwd_json, session.*.?.model_json, record) catch |err| {
        net.note(io, arena, "microagent: a session record for {s} could not be built ({s}); the rest of this run is not recorded\n", .{ shown, @errorName(err) });
        // Inline close under the lock held above: `close` would retake the
        // non-reentrant `write_mutex` and self-deadlock. Nulling the slot
        // first is what makes the handle close exactly once, as `close` does.
        nullSlot(session);
        s.file.close(io);
        return;
    };
    const write_res = if (session.*.?.write_offset) |off| blk: {
        const res = s.file.writePositionalAll(io, line, off);
        if (res) |_| session.*.?.write_offset = off + line.len else |_| {}
        break :blk res;
    } else s.file.writeStreamingAll(io, line);
    write_res catch |err| {
        net.note(io, arena, "microagent: the session log under {s} could not be written ({s}); the rest of this run is not recorded\n", .{ shown, @errorName(err) });
        nullSlot(session);
        s.file.close(io);
        return;
    };
    // The record is on its way to the monitor the moment the write returns, and
    // this run then keeps going as though the turn were recorded. Without a
    // flush below that promise does not survive a power loss or a kernel panic:
    // the bytes sit in the page cache, a monitor that already read them counts
    // them, and a machine that comes back has a log whose tail is truncated to
    // whatever the last flush happened to cover. A record that has been
    // acknowledged must be readable after an unclean stop, so the file is
    // synced here, once per record, before `write` returns.
    //
    // This is the one place a session write blocks on the disk. A response is
    // already seconds of provider time, so the flush is a rounding error against
    // the cost of losing the tail of every run on a busy machine, and the record
    // is a handful of hundred bytes.
    net.flushFile(io, s.file) catch |err| {
        net.note(io, arena, "microagent: the session log under {s} could not be flushed to disk ({s}); records in it may be lost if this machine stops uncleanly\n", .{ shown, @errorName(err) });
        return;
    };
    if (net.syncWritesEnabled() and !session.*.?.dir_synced) {
        net.syncDir(std.Io.Dir.cwd(), s.dir) catch |err| {
            net.note(io, arena, "microagent: the session log under {s} could not be recorded in its directory ({s}); records in it may be lost if this machine stops uncleanly\n", .{ shown, @errorName(err) });
            return;
        };
        session.*.?.dir_synced = true;
    }
}

/// The parts of a session record that do not vary with the strings in it: the
/// keys, the punctuation, and the numbers. Not derived from the format string
/// so it cannot go stale against it; it is a reservation, and the buffer's
/// growth ladder still covers a record that outgrows it.
const session_record_scaffolding_bytes = 512;

/// One turn's line: this turn's own counters, not the run's cumulative ones, so
/// a reader sums them; the directory it ran in; the model the provider said
/// answered, beside the one the run asked for; and the model time it took. The
/// keys are the OpenAI-shaped ones toktop already reads by name.
///
/// A turn that has no `Record.response` writes the empty string for the four
/// fields a stream fills and an `error` beside them, so the line is the same
/// object a monitor already parses rather than a second shape it has to learn.
fn sessionRecord(
    allocator: std.mem.Allocator,
    ts_ms: i64,
    turn: u64,
    cwd_json: []const u8,
    model_json: []const u8,
    record: Record,
) ![]u8 {
    var scratch: std.ArrayList(u8) = .empty;
    return sessionRecordInto(allocator, &scratch, ts_ms, turn, cwd_json, model_json, record);
}

/// `sessionRecord` into a caller-owned buffer kept across records: cleared
/// on entry, so the slice the file write borrowed last turn is overwritten
/// only after that write returned, and `write` holds `write_mutex` for the
/// whole build-write-sync span. Sized from the strings the record carries,
/// so it is allocated once rather than doubling up to a few hundred bytes
/// on a ladder of copies -- and, across records, not reallocated per turn
/// into the run arena. Escape expansion can still push it past this, which
/// the ladder handles. Tool calls are sized in too: their names are cut to
/// 40 bytes by `safeText` below, so each call's reservation is its name
/// (capped) plus its fixed scaffolding -- a record with many calls
/// otherwise outgrew the reservation on the first call and reallocated
/// mid-write.
fn sessionRecordInto(
    allocator: std.mem.Allocator,
    scratch: *std.ArrayList(u8),
    ts_ms: i64,
    turn: u64,
    cwd_json: []const u8,
    model_json: []const u8,
    record: Record,
) ![]u8 {
    var tool_bytes: usize = 0;
    for (record.tool_calls) |call| tool_bytes +|= @min(call.name.len, @as(usize, 40)) +| 48;
    scratch.clearRetainingCapacity();
    try scratch.ensureTotalCapacity(allocator, session_record_scaffolding_bytes +|
        cwd_json.len +| model_json.len +| record.failure.len +| streamStringBytes(record.response) +| tool_bytes);
    var jb = chat.JsonBuf{ .allocating = std.Io.Writer.Allocating.fromArrayList(allocator, scratch) };
    defer scratch.* = jb.allocating.toArrayList();
    const w = jb.writer();
    try w.print("{{\"ts\":{d},\"turn\":{d},\"cwd\":", .{ ts_ms, jsonCount(turn) });
    try w.writeAll(cwd_json);
    try w.writeAll(",\"model\":");
    try w.writeAll(model_json);
    // A turn with no response is a call that never answered, so the four fields
    // a stream fills are the empty strings and the reason sits beside them.
    const result = record.response;
    if (result) |r| {
        // Why the provider stopped, so a record that was cut at the generation
        // ceiling is distinguishable from one that ran to its own end. The empty
        // string is a stream that carried no finish_reason at all.
        try w.writeAll(",\"finish_reason\":");
        try chat.writeJsonString(w, r.finish_reason);
        // The model that answered, next to the one the run asked for. A gateway
        // routes a name to whichever snapshot it holds this week, so the request's
        // `model` is what was asked for and this is what produced the record: a
        // reader comparing two runs needs both, and `system_fingerprint` is the
        // half that moves when the weights do behind a served name that did not.
        // Both are empty strings when the provider's stream named neither.
        try w.writeAll(",\"served_model\":");
        try chat.writeJsonString(w, r.served_model);
        try w.writeAll(",\"fingerprint\":");
        try chat.writeJsonString(w, r.fingerprint);
        // What the provider said went wrong mid-stream. The frames around it
        // still carry choices, so a record that reads only those is a turn the
        // provider finished; this is the field that says it stopped instead.
        // The empty string is a stream that reported no failure.
        try w.writeAll(",\"stream_error\":");
        try chat.writeJsonString(w, r.stream_error);
    } else {
        try w.writeAll(",\"finish_reason\":\"\",\"served_model\":\"\",\"fingerprint\":\"\",\"stream_error\":\"\"");
    }
    if (record.failure.len != 0) {
        try w.writeAll(",\"error\":");
        try chat.writeJsonString(w, record.failure);
    }
    // A turn with no response reports the zero every counter starts at.
    const usage: chat.Usage = if (result) |r| .{
        .prompt = r.prompt_tokens,
        .cached = r.cached_tokens,
        .completion = r.completion_tokens,
        .reasoning = r.reasoning_tokens,
        .total = r.total_tokens,
    } else .{};
    // The counters are held as `u64` but read back as JSON numbers, and no
    // JSON reader here holds a `u64`: Zig's parser keeps a value past
    // `i64`'s largest as a `number_string`, so a counter at that size
    // (a provider frame spelling `1e30` tokens saturates the fold to
    // `u64`'s largest) reads back as text where every other record
    // carries an integer, and a reader assuming an integer drops or
    // misreads the turn. Clamping at write, like `elapsedMs` saturates
    // its gap, keeps the largest spellable count rather than the
    // unspellable one. `turn` and `elapsed_ms` have the same width.
    try w.print(",\"elapsed_ms\":{d},\"http_status\":{d},\"attempts\":{d},\"usage\":{{" ++ chat.usage_fields, .{
        jsonCount(record.elapsed_ms), record.http_status, record.attempts, jsonCount(usage.prompt), jsonCount(usage.cached), jsonCount(usage.completion), jsonCount(usage.reasoning), jsonCount(usage.total),
    });
    try w.writeAll("}");
    if (record.tool_calls.len != 0) {
        try w.writeAll(",\"tool_calls\":[");
        for (record.tool_calls, 0..) |call, idx| {
            if (idx != 0) try w.writeAll(",");
            try w.writeAll("{\"name\":");
            // A plain printable-ASCII name needs no escaping pass at all:
            // `safeText` would return its first 40 bytes unchanged (the
            // identity on that byte set, cut one-for-one by the budget),
            // so write those bytes directly instead of copying the name
            // into the run arena once per call per turn. Any other name
            // takes the `safeText` path exactly as before.
            if (toolNameShownPrefix(call.name)) |shown| {
                try chat.writeJsonString(w, shown);
            } else {
                var safe_buf: [256]u8 = undefined;
                var fba = std.heap.FixedBufferAllocator.init(&safe_buf);
                try chat.writeJsonString(w, chat.safeText(fba.allocator(), call.name, 40));
            }
            try w.print(",\"outcome\":\"{s}\",\"elapsed_ms\":{d}}}", .{ switch (call.outcome) {
                .ok => "ok",
                .failed => "failed",
                .not_run => "not_run",
            }, jsonCount(call.elapsed_ms) });
        }
        try w.writeAll("]");
    }
    try w.writeAll("}\n");
    return jb.items();
}

/// A `u64` counter as the largest `i64` a JSON reader can spell, for the
/// reason at the usage print in `sessionRecord`: past that the value is
/// not an integer to a reader at all.
fn jsonCount(value: u64) i64 {
    return std.math.cast(i64, value) orelse std.math.maxInt(i64);
}

/// The shown prefix of `name` when its first 40 bytes are printable ASCII,
/// the byte set `chat.safeText` copies unchanged: with the 40-byte budget
/// it spells, every such byte costs one budget byte and passes through as
/// itself, so the shown prefix is the first 40 bytes of the name itself
/// with no escape pass, and null otherwise. Returning the prefix the scan
/// already walked keeps one `@min` and one slice length where the caller
/// recomputed both after a second walk's verdict.
fn toolNameShownPrefix(name: []const u8) ?[]const u8 {
    const shown = name[0..@min(name.len, 40)];
    for (shown) |c| {
        if (c < 0x20 or c >= 0x7f) return null;
    }
    return shown;
}

/// The bytes the four stream strings add to the reservation above, or zero
/// for a turn that never got one.
fn streamStringBytes(result: ?*const chat.ChatResult) usize {
    const r = result orelse return 0;
    return r.finish_reason.len +| r.served_model.len +| r.fingerprint.len +| r.stream_error.len;
}

test "the session directory is the variable, trimmed, and empty means off" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    // The caller's arena: the joined default path is owned by the process
    // init, which outlives every run, so nothing here frees it.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Unset: the store sits beside the other per-run state, and a machine with
    // no HOME keeps no log rather than naming a directory it cannot make.
    try env.put("HOME", "/home/me");
    try std.testing.expectEqualStrings("/home/me/.microagent/sessions", sessionDir(&env, arena));
    var empty: std.process.Environ.Map = .init(std.testing.allocator);
    defer empty.deinit();
    try std.testing.expectEqualStrings("", sessionDir(&empty, arena));

    // Set: the caller's directory, and empty is off rather than a fall through
    // to the default, which is what makes MICROAGENT_SESSION_DIR one of the two
    // variables that do not treat an empty value as unset.
    try env.put("MICROAGENT_SESSION_DIR", "/var/log/agent");
    try std.testing.expectEqualStrings("/var/log/agent", sessionDir(&env, arena));
    try env.put("MICROAGENT_SESSION_DIR", "");
    try std.testing.expectEqualStrings("", sessionDir(&env, arena));

    // A wrapper that populates the environment from a file exports the newline
    // the file ended with, and a path carrying it names no directory this
    // filesystem holds: the log is not written and the run says nothing.
    try env.put("MICROAGENT_SESSION_DIR", "  /var/log/agent \r\n");
    try std.testing.expectEqualStrings("/var/log/agent", sessionDir(&env, arena));
}

// A record a monitor reads has to be one JSON object with this response's own
// counters, the directory that attributes it, and the model time a rate is
// taken over.
test "session record carries one response's counters, cwd and model time" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var result: chat.ChatResult = .{};
    result.prompt_tokens = 910;
    result.cached_tokens = 832;
    result.completion_tokens = 18;
    result.reasoning_tokens = 0;
    result.total_tokens = 928;
    result.finish_reason = try arena.dupe(u8, "stop");
    result.served_model = try arena.dupe(u8, "deepseek/deepseek-v4-flash-0726");
    result.fingerprint = try arena.dupe(u8, "fp_9c1e");
    result.stream_error = try arena.dupe(u8, "rate_limit: slow down");

    result.http_status = 200;
    result.attempts = 2;
    const line = try sessionRecord(arena, 1759000000000, 3, spellJsonString(arena, "/home/me/proj"), spellJsonString(arena, "deepseek/deepseek-v4-flash"), .{ .elapsed_ms = 1234, .response = &result, .http_status = 200, .attempts = 2, .tool_calls = &.{
        .{ .name = "bash", .outcome = .failed, .elapsed_ms = 42 },
        .{ .name = "search", .outcome = .ok, .elapsed_ms = 7 },
    } });
    try std.testing.expectEqualStrings(
        "{\"ts\":1759000000000,\"turn\":3,\"cwd\":\"/home/me/proj\",\"model\":\"deepseek/deepseek-v4-flash\"," ++
            "\"finish_reason\":\"stop\"," ++
            "\"served_model\":\"deepseek/deepseek-v4-flash-0726\",\"fingerprint\":\"fp_9c1e\"," ++
            "\"stream_error\":\"rate_limit: slow down\"," ++
            "\"elapsed_ms\":1234,\"http_status\":200,\"attempts\":2,\"usage\":{\"prompt_tokens\":910,\"cached_tokens\":832," ++
            "\"completion_tokens\":18,\"reasoning_tokens\":0,\"total_tokens\":928},\"tool_calls\":[{\"name\":\"bash\",\"outcome\":\"failed\",\"elapsed_ms\":42},{\"name\":\"search\",\"outcome\":\"ok\",\"elapsed_ms\":7}]}\n",
        line,
    );
}

test "a tool name past the shown budget is cut to forty plain bytes" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const line = try sessionRecord(arena, 1, 1, spellJsonString(arena, "/tmp"), spellJsonString(arena, "m"), .{ .elapsed_ms = 1, .tool_calls = &.{
        .{ .name = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789", .outcome = .ok, .elapsed_ms = 3 },
    } });
    try std.testing.expect(std.mem.indexOf(u8, line, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMN") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "OPQRSTUVWXYZ") == null);
}

// A turn the provider never answered is a line of the same shape, because a
// monitor walks one store and parses one object per line. The four fields a
// stream fills are the empty strings a stream that carried none would write, so
// only `error` says what happened, and the counters are the zeros the run was
// never charged for.
test "a turn that never got a response is a record with the reason and no counters" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const line = try sessionRecord(arena, 1759000000000, 1, spellJsonString(arena, "/home/me/proj"), spellJsonString(arena, "deepseek/deepseek-v4-flash"), .{
        .elapsed_ms = 900,
        .failure = "ConnectionRefused",
    });
    try std.testing.expectEqualStrings(
        "{\"ts\":1759000000000,\"turn\":1,\"cwd\":\"/home/me/proj\",\"model\":\"deepseek/deepseek-v4-flash\"," ++
            "\"finish_reason\":\"\",\"served_model\":\"\",\"fingerprint\":\"\",\"stream_error\":\"\"," ++
            "\"error\":\"ConnectionRefused\"," ++
            "\"elapsed_ms\":900,\"http_status\":0,\"attempts\":0,\"usage\":{\"prompt_tokens\":0,\"cached_tokens\":0," ++
            "\"completion_tokens\":0,\"reasoning_tokens\":0,\"total_tokens\":0}}\n",
        line,
    );

    // The reason is this program's own vocabulary, but a caller that names its
    // own error is one `writeFailure` call away, and a newline in it would split
    // the record into two the monitor will not join back together.
    const split = try sessionRecord(arena, 2, 2, spellJsonString(arena, "/tmp"), spellJsonString(arena, "m"), .{ .elapsed_ms = 1, .failure = "a\"b\\c\nd" });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, split, "\n"));

    // And a line a monitor already parses: the whole record is one JSON object,
    // so the failure branch did not fall back to a second shape.
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
    try std.testing.expect(parsed == .object);
    try std.testing.expectEqualStrings("ConnectionRefused", parsed.object.get("error").?.string);
    try std.testing.expectEqual(@as(i64, 0), parsed.object.get("usage").?.object.get("total_tokens").?.integer);
}

test "session record escapes a directory that needs it" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    var result: chat.ChatResult = .{ .completion_tokens = 4 };
    const line = try sessionRecord(state.allocator(), 1, 1, spellJsonString(state.allocator(), "/tmp/a\"b\\c"), spellJsonString(state.allocator(), "m"), .{ .elapsed_ms = 5, .response = &result });
    try std.testing.expectEqualStrings(
        "{\"ts\":1,\"turn\":1,\"cwd\":\"/tmp/a\\\"b\\\\c\",\"model\":\"m\"," ++
            "\"finish_reason\":\"\"," ++
            "\"served_model\":\"\",\"fingerprint\":\"\",\"stream_error\":\"\"," ++
            "\"elapsed_ms\":5,\"http_status\":0,\"attempts\":0,\"usage\":{\"prompt_tokens\":0,\"cached_tokens\":0," ++
            "\"completion_tokens\":4,\"reasoning_tokens\":0,\"total_tokens\":0}}\n",
        line,
    );
}

// The model time a record carries is the gap between the stamp the caller took
// and the one this reads, on the same clock. Two things make it wrong without
// any test noticing: a stamp from another clock, which the caller passing one
// in rules out, and a clock that went backwards underneath it, which the clamp
// at zero answers rather than writing a negative number into a record a rate is
// taken from.
test "model time is the gap on the clock it was stamped from, and never negative" {
    const io = std.testing.io;
    const now = Io.Clock.real.now(io).nanoseconds;

    // A stamp an hour in the future is a clock that moved backwards, or a
    // caller that stamped a different one. The record says the run took no
    // time rather than a length no reader can divide by.
    try std.testing.expectEqual(@as(u64, 0), elapsedMs(io, .real, now + 3600 * std.time.ns_per_s));

    // A stamp read a few statements above is not pinned to a zero gap: whether
    // the wall clock moved under the test in that time is a property of the
    // machine, not of the code, and a loaded runner would fail a suite whose
    // behavior is right. The clamp above carries the "never negative" half; the
    // band below carries the rest.

    // A stamp from the past is the ordinary case. The band is wide on purpose:
    // the lower bound is what proves the difference was taken, and an upper
    // bound tight enough to fail would be a timing dependency.
    const since = now - 1500 * std.time.ns_per_ms;
    const took = elapsedMs(io, .real, since);
    try std.testing.expect(took >= 1500);
    try std.testing.expect(took < 60_000);

    // A stamp at the bottom of the clock's range makes the gap past what a
    // `u64` of milliseconds holds. Saturating answers the largest duration
    // in both build modes; the cast it replaces trapped a checked build
    // and wrapped a release one to a near-zero elapsed.
    try std.testing.expectEqual(std.math.maxInt(u64), elapsedMs(io, .real, std.math.minInt(i96)));

    // The widened gap the test-side readings take: opposite ends of `i96`
    // saturate instead of overflowing the subtraction, and a negative gap
    // is zero rather than a wrapped count.
    try std.testing.expectEqual(@as(u64, 0), net.gapMs(-1));
    try std.testing.expectEqual(@as(u64, 1), net.gapMs(std.time.ns_per_ms));
    try std.testing.expectEqual(std.math.maxInt(u64), net.gapMs(@as(i128, std.math.maxInt(i96)) - @as(i128, std.math.minInt(i96))));
}

// A run that starts twice, or two runs that start together, can read the same
// wall-clock stamp. The second one must write beside the first: truncating it
// would leave the store holding one run's records labelled as another's.
test "a repeated session log writes beside the first and never over it" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const first = createSessionLog(io, arena, dir, 1759000000000000000) orelse return error.TestUnexpectedResult;
    first.writeStreamingAll(io, "first\n") catch return error.TestUnexpectedResult;
    first.close(io);

    const second = createSessionLog(io, arena, dir, 1759000000000000000) orelse return error.TestUnexpectedResult;
    second.writeStreamingAll(io, "second\n") catch return error.TestUnexpectedResult;
    second.close(io);

    const kept = try tmp.dir.readFileAlloc(io, "1759000000000000000.jsonl", alloc, .limited(64));
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("first\n", kept);
    const beside = try tmp.dir.readFileAlloc(io, "1759000000000000000-1.jsonl", alloc, .limited(64));
    defer alloc.free(beside);
    try std.testing.expectEqualStrings("second\n", beside);

    // The name space is finite and running out of it is a null, not a fall
    // back to the truncating open.
    var filled: usize = 2;
    while (filled < session_name_attempts) : (filled += 1) {
        const extra = createSessionLog(io, arena, dir, 1759000000000000000) orelse return error.TestUnexpectedResult;
        extra.close(io);
    }
    try std.testing.expect(createSessionLog(io, arena, dir, 1759000000000000000) == null);
    const survived = try tmp.dir.readFileAlloc(io, "1759000000000000000.jsonl", alloc, .limited(64));
    defer alloc.free(survived);
    try std.testing.expectEqualStrings("first\n", survived);
}

// The log is named after the reading `openAt` was handed, and so is every
// record in it. One reading, taken once, is what the whole store is a function
// of: a log whose records carried a fresh wall-clock reading at each write
// would have a name a replay can spell and a timeline it cannot, so two runs
// of one scenario produce two files of the same name holding different `ts`.
test "a store opened from a chosen instant is named from it and stamps its records from it" {
    const alloc = std.testing.allocator;
    var f = try StoreFixture.init(alloc);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();

    // A pinned instant, away from the epoch and not a round number a real run
    // would never land on, so a name that came from anywhere but this argument
    // is visibly a different one rather than coincidentally equal.
    const pinned: i128 = 1_700_000_000_123_456_789;
    const store = try storeRelative(arena, io, f.tmp);

    // An environment with no home, so `recordCwd` keeps the directory whole.
    var no_env: std.process.Environ.Map = .init(std.testing.allocator);
    defer no_env.deinit();

    var session: ?Session = openAt(io, arena, &no_env, store, "test/model", pinned) orelse return error.TestUnexpectedResult;
    try std.testing.expect(isPinned(&session));

    const expected_name = try arena.print("{d}.jsonl", .{@as(u128, @intCast(pinned))});

    var result: chat.ChatResult = .{ .completion_tokens = 1 };
    writeRecord(io, arena, &session, 5, &result);
    writeRecord(io, arena, &session, 6, &result);
    close(io, &session);

    // Read through the working directory rather than the fixture's own handle:
    // `store` is relative to the cwd, which is how a run is given a store, so
    // the path is the one the run itself would use to find what it wrote.
    const line = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ store, expected_name }), alloc, .unlimited);
    defer alloc.free(line);

    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, line, "\n"));
    const pinned_ms: i64 = @intCast(@divTrunc(pinned, std.time.ns_per_ms));
    var lines = std.mem.splitScalar(u8, line, '\n');
    var checked: usize = 0;
    while (lines.next()) |entry| {
        if (entry.len == 0) continue;
        checked += 1;
        const parsed = std.json.parseFromSlice(std.json.Value, arena, entry, .{}) catch return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(i64, 4 + @as(i64, @intCast(checked))), parsed.value.object.get("elapsed_ms").?.integer);
        try std.testing.expectEqual(@as(i64, @intCast(checked)), parsed.value.object.get("turn").?.integer);
        // The same instant the file is named, on both sides of the assertion: a
        // stamp read off the machine here would be years away from this one and
        // only the equality catches it.
        try std.testing.expectEqual(pinned_ms, parsed.value.object.get("ts").?.integer);
    }
    try std.testing.expectEqual(@as(usize, 2), checked);
}

// The other side of that pair: a run that did not choose its reading is still
// stamped off the wall clock at each write, so a monitor deltas `ts` to place
// one response against the next. `open` is what production calls, and it leaves
// the store unpinned rather than freezing it at the instant the file was
// created.
test "a store opened from the wall clock is stamped from the wall clock" {
    const alloc = std.testing.allocator;
    var f = try StoreFixture.init(alloc);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();

    const store = try storeRelative(arena, io, f.tmp);
    var no_env: std.process.Environ.Map = .init(std.testing.allocator);
    defer no_env.deinit();

    // The reading the record is at or after, taken here so the check is against
    // this machine's clock rather than a number the test pinned.
    const before_ms = recordStampMs(Io.Clock.real.now(io).nanoseconds);

    var session: ?Session = open(io, arena, &no_env, store, "test/model") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?i128, null), session.?.pinned_ns);

    var result: chat.ChatResult = .{ .completion_tokens = 1 };
    writeRecord(io, arena, &session, 5, &result);
    close(io, &session);

    // The store holds exactly this run's log, so its name is the one the walk
    // finds rather than a value the test would have to predict off a clock.
    var dir = try std.Io.Dir.openDir(std.Io.Dir.cwd(), io, store, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    // Drained rather than dropped, the way every other walk in this module is:
    // the walker holds a directory handle for each level it entered, and its
    // own `deinit` closes only the ones the loop popped.
    defer net.drainWalk(io, &walker);
    var name: ?[]const u8 = null;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or logName(entry.basename) == null) continue;
        try std.testing.expect(name == null);
        name = try arena.dupe(u8, entry.basename);
    }
    const basename = name orelse return error.TestUnexpectedResult;

    const line = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ store, basename }), alloc, .unlimited);
    defer alloc.free(line);

    var split = std.mem.splitScalar(u8, line, '\n');
    const entry_line = split.next() orelse return error.TestUnexpectedResult;
    const parsed = std.json.parseFromSlice(std.json.Value, arena, entry_line, .{}) catch return error.TestUnexpectedResult;
    // At or after the reading taken before the store was opened, and not
    // after a reading taken now: the lower bound alone passes a `ts` of
    // maxInt(i64) (a pinned/garbage stamp, or a far-future constant), which
    // is exactly the sibling pinned-clock test would catch for its path.
    // The upper bound is the test's own clock, so a loaded host still
    // passes while a wrong-epoch stamp does not.
    const ts = parsed.value.object.get("ts").?.integer;
    try std.testing.expect(ts >= before_ms);
    try std.testing.expect(ts <= recordStampMs(Io.Clock.real.now(io).nanoseconds));
}

/// The directory a store is named in, spelled the way a run is given one:
/// relative to the working directory. `std.testing.tmpDir` puts its directory
/// under a scratch root whose name belongs to the standard library, so
/// spelling that root here would tie these tests to a layout they do not own and
/// to the directory the test binary happened to be started in. The path is asked
/// for and made relative instead.
fn storeRelative(arena: std.mem.Allocator, io: Io, tmp: std.testing.TmpDir) ![]const u8 {
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    const absolute = try tmp.dir.realPathFileAlloc(io, ".", arena);
    return std.fs.path.relative(arena, cwd, null, cwd, absolute);
}

// A directory the caller named and that no log lands in is a store a monitor
// reads that stays empty for the whole run, and the run is the only place that
// can say so. Every one of these is a null, and every one of them names itself.
test "a session directory that cannot be used is named, and keeps no log" {
    const alloc = std.testing.allocator;
    var f = try StoreFixture.init(alloc);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();
    // The store sits under the test's own temporary directory, so the relative
    // spelling a run is given reaches it and the cleanup takes it with the rest.
    const store = try storeRelative(arena, io, f.tmp);

    // An environment with no home, so `recordCwd` keeps the directory whole.
    var no_env: std.process.Environ.Map = .init(std.testing.allocator);
    defer no_env.deinit();

    // Off is not a failure and says nothing: the caller asked for no log.
    try std.testing.expect(open(io, arena, &no_env, "", "test/model") == null);

    // A store no filesystem will hold: a name longer than a path component is
    // allowed to be, so the directory cannot be made and no log is kept. The
    // caller named it, so the run says which one rather than losing the log
    // quietly.
    const long_name = try arena.alloc(u8, 300);
    @memset(long_name, 'x');
    const blocked = try std.fs.path.join(arena, &.{ store, long_name });
    try std.testing.expect(open(io, arena, &no_env, blocked, "test/model") == null);

    // The same path a run can use, so the null above is the directory and not
    // the shape of the call.
    const usable = try std.fs.path.join(arena, &.{ store, "sessions" });
    var session: ?Session = open(io, arena, &no_env, usable, "test/model") orelse return error.TestUnexpectedResult;
    defer close(io, &session);

    // And the store that opened is one a monitor can read: the record is on
    // disk, it is the one line the record is built from, and it carries the
    // model and the model time the run measured. `writeRecord` is the only
    // thing that puts a line in a log, so a writer that dropped it, wrote it
    // to the wrong file or carried the wrong counters passes every other test
    // in this file.
    var result: chat.ChatResult = .{ .completion_tokens = 3 };
    writeRecord(io, arena, &session, 12, &result);
    close(io, &session);
    session = null;

    var logs = try f.tmp.dir.openDir(io, "sessions", .{ .iterate = true });
    defer logs.close(io);
    var it = logs.iterate();
    var lines: std.ArrayList([]const u8) = .empty;
    while (try it.next(io)) |entry| {
        // Only logs are records; the prune lock beside them is not one.
        if (logName(entry.name) == null) continue;
        const text = try logs.readFileAlloc(io, entry.name, arena, .unlimited);
        try lines.append(arena, text);
    }
    try std.testing.expectEqual(@as(usize, 1), lines.items.len);
    const line = lines.items[0];
    try std.testing.expect(std.mem.endsWith(u8, line, "\n"));
    // One line, not a record concatenated onto a previous one.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
    defer parsed.deinit();
    const record = parsed.value.object;
    try std.testing.expectEqualStrings("test/model", record.get("model").?.string);
    try std.testing.expectEqual(@as(i64, 12), record.get("elapsed_ms").?.integer);
    try std.testing.expectEqual(@as(i64, 3), record.get("usage").?.object.get("completion_tokens").?.integer);
    try std.testing.expect(record.get("ts").?.integer >= 0);
    // The directory the run was in, resolved, which is what a monitor reading
    // the store needs; the session directory the log sits in is not it.
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    try std.testing.expectEqualStrings(cwd, record.get("cwd").?.string);
}

// A log that cannot be written to has stopped recording the run. Kept, it is
// one silent gap per turn in a store a monitor is reading; dropped, the run
// says once that the rest of it is unrecorded and stops writing to it.
test "a session log that cannot be written is dropped, not written to again" {
    const alloc = std.testing.allocator;
    var f = try StoreFixture.init(alloc);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();

    // Opened for reading, so every write to it is refused the way a full disk
    // or a removed directory refuses one.
    try f.tmp.dir.writeFile(io, .{ .sub_path = "read-only.jsonl", .data = "" });
    const file = try f.tmp.dir.openFile(io, "read-only.jsonl", .{ .mode = .read_only });

    var session: ?Session = .{ .file = file, .cwd = ".", .model = "test/model", .dir = "/sessions", .scratch_arena = arena };
    var result: chat.ChatResult = .{};
    result.prompt_tokens = 7;
    writeRecord(io, arena, &session, 1, &result);
    try std.testing.expect(session == null);

    // A second record has nowhere to go: the log was dropped, not retried.
    writeRecord(io, arena, &session, 2, &result);
    const empty = try f.tmp.dir.readFileAlloc(io, "read-only.jsonl", alloc, .limited(64));
    defer alloc.free(empty);
    try std.testing.expectEqualStrings("", empty);
}

// A REPL keeps one store open across prompts and resets the arena it hands
// each turn's write, so nothing a write keeps in the store for the next record
// may live in that arena: a second record after the reset used to grow the
// line buffer the first one left there, freed memory, and crash the run.
test "a store outlives the arena a write is handed" {
    const alloc = std.testing.allocator;
    var f = try StoreFixture.init(alloc);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();

    const pinned: i128 = 1_700_000_000_123_456_789;
    const store = try storeRelative(arena, io, f.tmp);
    var no_env: std.process.Environ.Map = .init(std.testing.allocator);
    defer no_env.deinit();
    var session: ?Session = openAt(io, arena, &no_env, store, "test/model", pinned) orelse return error.TestUnexpectedResult;
    defer close(io, &session);

    // An arena over the checking allocator, reset between writes as the REPL
    // resets its own, so a buffer kept past the reset is a write after free.
    var turn: std.heap.ArenaAllocator = .init(alloc);
    defer turn.deinit();
    var result: chat.ChatResult = .{ .completion_tokens = 3 };
    writeRecord(io, turn.allocator(), &session, 1, &result);
    _ = turn.reset(.free_all);
    result.completion_tokens = 4;
    writeRecord(io, turn.allocator(), &session, 2, &result);
    try std.testing.expect(session != null);

    const name = try arena.print("{d}.jsonl", .{@as(u128, @intCast(pinned))});
    const path = try std.fs.path.join(arena, &.{ store, name });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
    defer alloc.free(bytes);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"completion_tokens\":4") != null);
}

// A record `writeRecord` returned from is one the run and every monitor reading
// the store have already been told about, so it has to be on disk before that
// call returns rather than at some later flush or at close: a machine that stops
// between the two loses a tail a monitor has already counted. The check reads
// the store through the working directory while the session's own handle is
// still open, so what it sees is what the filesystem holds for the write that
// just returned and not a buffer waiting on a close that has not happened.
test "a written record is on disk before the write returns" {
    const alloc = std.testing.allocator;
    var f = try StoreFixture.init(alloc);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();

    const pinned: i128 = 1_700_000_000_123_456_789;
    const store = try storeRelative(arena, io, f.tmp);

    // An environment with no home, so `recordCwd` keeps the directory whole.
    var no_env: std.process.Environ.Map = .init(std.testing.allocator);
    defer no_env.deinit();

    var session: ?Session = openAt(io, arena, &no_env, store, "test/model", pinned) orelse return error.TestUnexpectedResult;
    defer close(io, &session);

    var result: chat.ChatResult = .{ .completion_tokens = 3 };
    writeRecord(io, arena, &session, 1, &result);
    // Still open: the run carries on after a record, and a store that dropped
    // itself here would fail the next write rather than this one.
    try std.testing.expect(session != null);

    // Read through the working directory, the way a run is given its store,
    // while the session's own handle is still open.
    const name = try arena.print("{d}.jsonl", .{@as(u128, @intCast(pinned))});
    const path = try std.fs.path.join(arena, &.{ store, name });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
    defer alloc.free(bytes);

    // One whole record, newline included: a truncated line is what a write that
    // did not finish leaves behind, and a reader could not tell it from a
    // record that was never written.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\n"));
    try std.testing.expect(std.mem.endsWith(u8, bytes, "\n"));
}

test "concurrent records on one session keep every turn exactly once" {
    // A one-CPU host cannot overlap the writers, so concurrency cannot be
    // shown there; it is skipped (counted as a pass) rather than failed.
    // A multi-CPU host whose writers never overlap fails below.
    const cpu_count = runnableCpus();
    if (cpu_count < 2) {
        std.debug.print("\nskipped: one CPU, so the concurrent writers have no second thread to run on here\n", .{});
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var f = try StoreFixture.init(alloc);
    defer f.deinit();
    const io = f.io();
    // The turn asserts below pass just as well if both writer jobs ran
    // inline, one after the other, on this thread: nothing then contends
    // for `write_mutex`, and the test would prove the one-thread code
    // against itself. Skip on a one-CPU host, where no second thread
    // exists to contend.
    if (runnableCpus() < 2) {
        std.debug.print("\nskipped: one CPU, so no concurrent writers to prove here\n", .{});
        return error.SkipZigTest;
    }
    var locked: chat.LockedArena = .{ .io = io, .inner = f.arena() };
    const arena = locked.allocator();
    const store = try storeRelative(arena, io, f.tmp);
    var no_env: std.process.Environ.Map = .init(alloc);
    defer no_env.deinit();
    const pinned: i128 = 1_700_000_000_123_456_789;
    var session: ?Session = openAt(io, arena, &no_env, store, "test/model", pinned) orelse return error.TestUnexpectedResult;
    const expected_name = try arena.print("{d}.jsonl", .{@as(u128, @intCast(pinned))});
    const total: usize = 200;
    var in_flight: std.atomic.Value(u32) = .init(0);
    var max_in_flight: std.atomic.Value(u32) = .init(0);
    const Writers = struct {
        // Each writer records itself in flight and holds until the second
        // writer is also in flight (bounded, as the threaded tests in
        // `clispec` hold theirs): without the hold, the first job can finish
        // its whole loop before the second worker is spawned. The high-water
        // mark is asserted below, so a pool that fell back to one thread at a
        // time fails here rather than passing as concurrent proof.
        // Recording and writing at once measures only whether two spawns
        // happened to overlap; holding makes the overlap the spawn order
        // cannot, so a pool that fell back to one thread runs the writers
        // one after the other, the bound expires, and the high-water mark
        // stays 1.
        fn enter(io_: Io, active: *std.atomic.Value(u32), high: *std.atomic.Value(u32)) void {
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
        fn run(io_: Io, arena_: std.mem.Allocator, slot: *?Session, count: usize, active: *std.atomic.Value(u32), high: *std.atomic.Value(u32)) void {
            var result: chat.ChatResult = .{ .completion_tokens = 1 };
            enter(io_, active, high);
            defer _ = active.fetchSub(1, .acq_rel);
            var i: usize = 0;
            while (i < count) : (i += 1) writeRecord(io_, arena_, slot, 1, &result);
        }
    };
    var tasks: std.Io.Group = .init;
    defer tasks.cancel(io);
    try tasks.concurrent(io, Writers.run, .{ io, arena, &session, total / 2, &in_flight, &max_in_flight });
    try tasks.concurrent(io, Writers.run, .{ io, arena, &session, total - total / 2, &in_flight, &max_in_flight });
    try tasks.await(io);
    // Without two writers in flight at once this ran one thread after the
    // other and the turns came out exactly once with no contention at
    // all, so the write mutex it exists to exercise was never tested.
    // The CPU count above already refused a one-CPU host, so no overlap
    // here means the concurrent form never ran concurrently.
    try std.testing.expect(max_in_flight.load(.acquire) >= 2);
    close(io, &session);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ store, expected_name }), alloc, .unlimited);
    defer alloc.free(bytes);
    try std.testing.expectEqual(total, std.mem.count(u8, bytes, "\n"));
    var seen: [total + 1]bool = @splat(false);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |entry| {
        if (entry.len == 0) continue;
        const parsed = std.json.parseFromSlice(std.json.Value, arena, entry, .{}) catch return error.TestUnexpectedResult;
        const turn = parsed.value.object.get("turn").?.integer;
        try std.testing.expect(turn >= 1 and turn <= total);
        try std.testing.expect(!seen[@intCast(turn)]);
        seen[@intCast(turn)] = true;
    }
}

// `isPinned` reads the slot while `writeRecord` mutates it and `close` nulls
// it, all under `write_mutex` except the read: the read takes no `Io`, so it
// names no lock to take, and its one production caller (`recordElapsedMs`)
// runs the same unsynchronized way the writers do. The read must therefore
// touch only words no writer stores to concurrently in a torn way: the
// slot tag and the atomic mirror. This drives reader, writer and closer at
// one slot through the threaded pool the concurrent-records test uses, and
// asserts the mirror's answer stays the opened store's until the close.
test "isPinned reads safely while records write and the log closes" {
    if (runnableCpus() < 2) {
        std.debug.print("\nskipped: one CPU, so no reader/writer overlap to prove here\n", .{});
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var f = try StoreFixture.init(alloc);
    defer f.deinit();
    const io = f.io();
    var locked: chat.LockedArena = .{ .io = io, .inner = f.arena() };
    const arena = locked.allocator();
    const store = try storeRelative(arena, io, f.tmp);
    var no_env: std.process.Environ.Map = .init(alloc);
    defer no_env.deinit();
    const pinned: i128 = 1_700_000_000_123_456_789;
    var session: ?Session = openAt(io, arena, &no_env, store, "test/model", pinned) orelse return error.TestUnexpectedResult;
    var stop: std.atomic.Value(bool) = .init(false);
    var saw_unpinned: std.atomic.Value(bool) = .init(false);
    var closing: std.atomic.Value(bool) = .init(false);
    var reads: std.atomic.Value(u32) = .init(0);
    const Worker = struct {
        fn run(io_: Io, arena_: std.mem.Allocator, slot: *?Session, done: *std.atomic.Value(bool), bad: *std.atomic.Value(bool), is_closing: *std.atomic.Value(bool), reads_: *std.atomic.Value(u32)) void {
            var result: chat.ChatResult = .{ .completion_tokens = 1 };
            while (!done.load(.acquire)) {
                // A false here is only a torn read while the store is
                // certainly open: once `closing` is set the null slot
                // answers false rightly, and that answer is not the bug.
                if (!isPinned(slot) and !is_closing.load(.acquire)) bad.store(true, .release);
                _ = reads_.fetchAdd(1, .acq_rel);
                writeRecord(io_, arena_, slot, 1, &result);
            }
        }
    };
    var tasks: std.Io.Group = .init;
    defer tasks.cancel(io);
    try tasks.concurrent(io, Worker.run, .{ io, arena, &session, &stop, &saw_unpinned, &closing, &reads });
    try tasks.concurrent(io, Worker.run, .{ io, arena, &session, &stop, &saw_unpinned, &closing, &reads });
    // Let both workers run under the reader, then close under them: the
    // closer takes `write_mutex`, so it waits out any record in flight and
    // later records read the null slot and write nothing. Waiting on the
    // read count rather than a fixed fifty milliseconds: the fixed wait
    // passed vacuously when neither worker was scheduled inside it and
    // `stop` then silenced both before their first read, so no read ever
    // raced a write and the torn-read answer below was never exercised.
    // The bound stays generous, and two reads expiring unused means the
    // threaded pool never ran the workers here, which the assert refuses.
    var waited_ns: i64 = 0;
    while (reads.load(.acquire) < 2 and waited_ns < 5 * std.time.ns_per_s) : (waited_ns += std.time.ns_per_ms) {
        io.sleep(.{ .nanoseconds = std.time.ns_per_ms }, .awake) catch break;
    }
    try std.testing.expect(reads.load(.acquire) >= 2);
    closing.store(true, .release);
    close(io, &session);
    stop.store(true, .release);
    try tasks.await(io);
    // The mirror still answers for the opened store before the close took
    // the slot; after it, the null slot reads unpinned, which is the
    // documented closed answer and must not be the torn payload.
    try std.testing.expect(!saw_unpinned.load(.acquire));
    try std.testing.expect(!isPinned(&session));
}

/// The shape `run` has around its log: a mutable session for the turns in
/// between, and a close deferred until the run ends. A turn may drop the log
/// and close it, so the deferred close has to read the slot rather than a copy
/// taken when the defer was written.
fn sessionScope(io: Io, arena: std.mem.Allocator, session: ?Session) void {
    var live = session;
    defer close(io, &live);
    var result: chat.ChatResult = .{ .prompt_tokens = 1 };
    writeRecord(io, arena, &live, 1, &result);
}

// A deferred close that captured the session by value fires after
// `writeRecord` has already closed the handle, so the descriptor number
// is closed twice. In a debug build that trips the runtime's close-after-close
// check, and in a release one it closes whatever took the number next. Opening
// a file afterwards is what makes the second close visible: the kernel hands
// back the number the log held, and the stray close takes it away.
test "a run that drops its session log closes the handle once" {
    const alloc = std.testing.allocator;
    var f = try StoreFixture.init(alloc);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();

    try f.tmp.dir.writeFile(io, .{ .sub_path = "read-only.jsonl", .data = "" });
    const file = try f.tmp.dir.openFile(io, "read-only.jsonl", .{ .mode = .read_only });
    const session: ?Session = .{ .file = file, .cwd = ".", .model = "test/model", .dir = "/sessions", .scratch_arena = arena };

    sessionScope(io, arena, session);

    const after = try f.tmp.dir.createFile(io, "after.jsonl", .{ .truncate = true });
    defer after.close(io);
    try after.writeStreamingAll(io, "kept");
    const kept = try f.tmp.dir.readFileAlloc(io, "after.jsonl", alloc, .limited(64));
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("kept", kept);
}

/// A store directory of this program's own, in a temporary directory that
/// cleans itself up, with the arena and the threaded io the store calls need.
/// The setup every store test below shares: what varies between them is what
/// they put in the directory and what they then prune or open.
const StoreFixture = struct {
    arena_state: std.heap.ArenaAllocator,
    threaded: std.Io.Threaded,
    tmp: std.testing.TmpDir,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,

    fn init(gpa: std.mem.Allocator) !StoreFixture {
        return .{
            .arena_state = std.heap.ArenaAllocator.init(gpa),
            .threaded = std.Io.Threaded.init(gpa, .{}),
            .tmp = std.testing.tmpDir(.{}),
        };
    }

    fn deinit(self: *StoreFixture) void {
        self.tmp.cleanup();
        self.threaded.deinit();
        self.arena_state.deinit();
    }

    fn io(self: *StoreFixture) Io {
        return self.threaded.io();
    }

    fn arena(self: *StoreFixture) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    /// The absolute path of the temporary directory, which is where a store
    /// test writes its logs.
    fn path(self: *StoreFixture) ![]const u8 {
        return self.path_buf[0..try self.tmp.dir.realPath(self.io(), &self.path_buf)];
    }
};

// The session store is a per-run directory nothing used to delete from, so a
// long-lived machine accumulated one log per review forever. The bound is the
// behavior: oldest first, only this program's own files, recent runs kept.
test "the session store keeps the most recent logs and drops the rest" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const dir_path = try store.path();

    const total = max_session_logs + 25;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const name = try arena.print("{d}.jsonl", .{i + 1});
        try store.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "{}" });
    }
    // A file this program did not write is not ours to delete.
    try store.tmp.dir.writeFile(io, .{ .sub_path = "notes.jsonl", .data = "keep me" });
    // A dash with no attempt number after it is one of those, and it is the
    // case a name-shaped check gets wrong: read as a plain log it sorts into
    // the window as the oldest thing in the store, so a name no run of this
    // program ever wrote is the first one the retention window removes.
    try store.tmp.dir.writeFile(io, .{ .sub_path = "1-.jsonl", .data = "keep me too" });

    // Twenty-five logs are past the window, so twenty-five deletes are the
    // ones reported: a run that removed them and said nothing, or said more
    // than it removed, is the failure this count is read for.
    try std.testing.expectEqual(@as(usize, 25), pruneSessions(io, arena, dir_path, test_now_ns));

    try std.testing.expectEqual(max_session_logs, try countSessionLogs(io, dir_path));
    try store.tmp.dir.access(io, "notes.jsonl", .{});
    try store.tmp.dir.access(io, "1-.jsonl", .{});
    // The survivors are the newest, so a monitor still sees the current run.
    const newest = try arena.print("{d}.jsonl", .{total});
    try store.tmp.dir.access(io, newest, .{});
    try std.testing.expectError(error.FileNotFound, store.tmp.dir.access(io, "1.jsonl", .{}));
}

// The store `open` leaves behind is the window, not one past it. The prune runs
// after the log is created, so the run's own log is one of the names the count
// window sees. This holds the size the run settles on rather than the order the
// two prunes ran in: either ordering ends on the window, and what the single
// prune buys is that the store is walked and sorted once per run rather than
// twice.
test "a run's own log is counted by the retention window, not left past it" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const dir_path = try store.path();

    // A store already at the window, so this run's log is the one that has to
    // push it over for the ordering to show anything. The stamps are a
    // nanosecond apart ending just before the real clock `open` reads, because
    // a store seeded with 1970 stamps is one the age window empties before the
    // count window is ever asked.
    const now_ns = Io.Clock.real.now(io).nanoseconds;
    var i: usize = 0;
    while (i < max_session_logs) : (i += 1) {
        const name = try arena.print("{d}.jsonl", .{@as(u128, @intCast(now_ns)) - (max_session_logs - i)});
        try store.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "{}" });
    }

    // An environment with no home, so `recordCwd` keeps the directory whole.
    var no_env: std.process.Environ.Map = .init(std.testing.allocator);
    defer no_env.deinit();
    var session: ?Session = open(io, arena, &no_env, dir_path, "test/model") orelse return error.TestUnexpectedResult;
    defer close(io, &session);

    // The window, with the log this run opened among them: not the window plus
    // one, and not the window minus one either.
    try std.testing.expectEqual(max_session_logs, try countSessionLogs(io, dir_path));
}

// A record's `cwd` is the directory the run worked in, which on most machines
// is under `$HOME` and names the account that ran it. The count window is a
// size, not a period: two hundred logs is a fortnight on a machine in a
// review loop and four years on one that runs a few times a week, so a store
// nobody prunes holds the working directory of every run the machine has ever
// done. This is the age half of the window, on a store well under the count.
test "the session store drops a log the age window has passed" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const dir_path = try store.path();

    // Three logs a fortnight apart, so the oldest is past the window, the
    // middle is not, and the newest is this run.
    const day_ns = ns_per_day;
    const now_ns: i128 = @intCast(40 * day_ns);
    const ages = [_]u128{ 39, 20, 1 };
    for (ages) |age| {
        const name = try arena.print("{d}.jsonl", .{now_ns - @as(i128, @intCast(age * day_ns))});
        try store.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "{}" });
    }
    try std.testing.expectEqual(@as(usize, 3), try countSessionLogs(io, dir_path));

    // The age window took one log, and the report says one.
    try std.testing.expectEqual(@as(usize, 1), pruneSessions(io, arena, dir_path, now_ns));

    // The count was never the thing at issue: the store held three logs against
    // a limit of two hundred, and the one that went is the one past the age.
    try std.testing.expectEqual(@as(usize, 2), try countSessionLogs(io, dir_path));
    try std.testing.expectError(error.FileNotFound, store.tmp.dir.access(io, try arena.print("{d}.jsonl", .{now_ns - @as(i128, @intCast(ages[0] * day_ns))}), .{}));
    try store.tmp.dir.access(io, try arena.print("{d}.jsonl", .{now_ns - @as(i128, @intCast(ages[2] * day_ns))}), .{});
}

// The window is a period a run measures against its own clock, and the two
// wrong clocks are the ones a machine reaches it with. Both leave the store
// as they found it.
test "a wrong clock expires nothing and a log on the window's edge is kept" {
    const day_ns = ns_per_day;
    // On the window's edge, and one day inside it, so the window in
    // nanoseconds holds the same edge the days constant names.
    try std.testing.expect(!stampExpired(max_session_log_age_ns, @intCast(60 * day_ns)));
    try std.testing.expect(stampExpired(max_session_log_age_ns - day_ns, @intCast(60 * day_ns)));
    // A clock before the epoch is a machine whose stamp is clamped to zero,
    // not one whose logs are old.
    try std.testing.expect(!stampExpired(0, -1_000_000_000));
    // A clock set back between two runs leaves a stamp past the reading, and
    // that is a wrong clock rather than a log from the future.
    try std.testing.expect(!stampExpired(90 * day_ns, @intCast(60 * day_ns)));
}

// `MICROAGENT_SESSION_DIR=logs/x` names a store through the working directory,
// and `open` creates it and its log that way, so pruning has to read it the
// same way rather than insist on an absolute path the caller never promised.
test "a store named relative to the working directory is pruned where it is" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();

    // The store sits under the test's own temporary directory, so the same
    // relative spelling a run would be given reaches it, and the cleanup takes
    // it with the rest.
    const relative = try std.fs.path.join(arena, &.{ try storeRelative(arena, io, store.tmp), "store" });
    try store.tmp.dir.createDirPath(io, "store");
    var i: usize = 0;
    while (i < max_session_logs + 1) : (i += 1) {
        const log = createSessionLog(io, arena, relative, @intCast(i + 1)) orelse return error.TestUnexpectedResult;
        log.close(io);
    }

    // One log over the window is one delete, addressed through the relative
    // path the operator's `session_dir` can be written as.
    try std.testing.expectEqual(@as(usize, 1), pruneSessions(io, arena, relative, test_now_ns));

    try std.testing.expectEqual(max_session_logs, try countSessionLogs(io, relative));
}

// The mode a log and the directory holding it are created with. What a mode
// that leaves the file readable to every other account on the machine gives
// away is the whole account of the last 200 runs: where each worked and what
// each was charged for. The mode is asserted through the real `open` and
// `createSessionLog`, because a mode named in a test and not applied is a test
// that passes on a code that never had it.
test "a session log is readable by its owner alone" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const relative = try std.fs.path.join(arena, &.{ try storeRelative(arena, io, store.tmp), "modes" });

    // An environment with no home, so `recordCwd` keeps the directory whole.
    var no_env: std.process.Environ.Map = .init(std.testing.allocator);
    defer no_env.deinit();
    var session = open(io, arena, &no_env, relative, "test/model") orelse return error.TestUnexpectedResult;
    session.file.close(io);
    defer std.Io.Dir.cwd().deleteTree(io, relative) catch {};

    // The store the run made for itself, and the log it wrote in it.
    const dir_stat = try std.Io.Dir.cwd().statFile(io, relative, .{});
    try std.testing.expectEqual(@as(u32, 0), dir_stat.permissions.toMode() & group_other_mode_bits);

    // The log is named after the run's own clock stamp, so it is found by
    // walking the store rather than by spelling a name a test cannot know.
    // Every file the walk turns up is checked, not the first one: a store
    // holding a second log nobody else can read is a claim the test would
    // otherwise have stopped short of making.
    var store_dir = try std.Io.Dir.openDir(std.Io.Dir.cwd(), io, relative, .{ .iterate = true });
    defer store_dir.close(io);
    var walker = try store_dir.walk(arena);
    defer net.drainWalk(io, &walker);
    var checked: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        // The prune lock is not a log, so its mode is not this claim.
        if (logName(entry.basename) == null) continue;
        checked += 1;
        // Joined by the path API rather than with a `/` between the two, which
        // is the separator of one family of hosts and a name character on
        // another.
        const log_path = try std.fs.path.join(arena, &.{ relative, entry.basename });
        const log_stat = try std.Io.Dir.cwd().statFile(io, log_path, .{});
        try std.testing.expectEqual(@as(u32, 0), log_stat.permissions.toMode() & group_other_mode_bits);
        try std.testing.expect(log_stat.permissions.toMode() & owner_mode_bits == owner_mode_bits);
    }
    // Exactly the one log `open` wrote: a walk that turned up a second file, a
    // stray temp beside it, would have had its mode checked and passed anyway.
    try std.testing.expectEqual(@as(usize, 1), checked);
}

/// The group and other permission bits, the ones a shared machine reads
/// through. Named so the assertion above says what it is refusing rather than
/// repeating a mode as a decimal.
const group_other_mode_bits: u32 = 0o077;
/// The owner's read and write, which a log whose owner cannot open is no
/// better than one everybody can.
const owner_mode_bits: u32 = 0o600;

// The directory the notes name and the directory the log is created in are the
// same path spelled two ways, because the first goes through `safeText` and the
// second must not: a store whose name carries an escape sequence (a shell, a
// wrapper script or a container image named it) is written where it was asked
// for, and the escaping is only ever what a diagnostic prints.
test "a store whose name is not plain text is created where it was named" {
    // A skipped test is counted as passed, so a macOS run is green without it
    // and the summary names nothing; the reason is printed so the green is
    // readable as what the suite measured there.
    if (@import("builtin").os.tag.isDarwin()) {
        std.debug.print("\nskipped: macOS, where a directory name carrying an escape sequence is normalized before it is created\n", .{});
        return error.SkipZigTest;
    }
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();

    const hostile = try std.fs.path.join(arena, &.{ try store.path(), "s\x1b[2J\xffstore" });
    // An environment with no home, so `recordCwd` keeps the directory whole.
    var no_env: std.process.Environ.Map = .init(std.testing.allocator);
    defer no_env.deinit();
    var live: ?Session = open(io, arena, &no_env, hostile, "test/model") orelse return error.TestUnexpectedResult;
    defer close(io, &live);

    // The log is under the real name, with the escape sequence and the byte
    // that is not text in it: the escaping a note applies never reached a path
    // the filesystem was asked about.
    var dir = try std.Io.Dir.openDirAbsolute(io, hostile, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer net.drainWalk(io, &walker);
    var logs: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, ".jsonl")) logs += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), logs);

    // And the escaped spelling, which is what a note about that store prints,
    // carries none of it.
    const shown = chat.safeTextAll(arena, hostile);
    for (shown) |c| try std.testing.expect(c >= 0x20 and c != 0x7f);
    try std.testing.expect(std.mem.indexOf(u8, shown, "\\x1b") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "\u{fffd}") != null);
}

// A re-run that reads the same clock stamp writes its log beside the first
// one under a `-N` name, and a store that only recognised `<digits>.jsonl`
// would keep every one of those forever while still reporting itself pruned.
// The names are created the way a run creates them, exclusive and in order, so
// the test exercises the real collision path rather than the pattern.
// A stamp is a number, so the window that keeps the newest `max_session_logs`
// reads it as one, and reads the `-N` beside it as the second number it is.
// Sorted as bytes instead, `-` (0x2d) sorts below `.` (0x2e), so the re-run's
// `<stamp>-1.jsonl` looks older than the `<stamp>.jsonl` written before it: the
// window cuts between the pair and deletes the log of the run that happened
// second, keeping the older of the two as the newest.
test "the session store prunes by stamp, not by the bytes of the name" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const dir_path = try store.path();

    // Stamps 3 through 202, then a re-run that read the oldest of them again,
    // so the one file over the limit is the second half of that oldest pair.
    var i: usize = 0;
    while (i < max_session_logs) : (i += 1) {
        const log = createSessionLog(io, arena, dir_path, @intCast(i + 3)) orelse return error.TestUnexpectedResult;
        log.close(io);
    }
    const rerun = createSessionLog(io, arena, dir_path, 3) orelse return error.TestUnexpectedResult;
    rerun.close(io);
    try std.testing.expectEqual(max_session_logs + 1, try countSessionLogs(io, dir_path));

    try std.testing.expectEqual(@as(usize, 1), pruneSessions(io, arena, dir_path, test_now_ns));

    try std.testing.expectEqual(max_session_logs, try countSessionLogs(io, dir_path));
    // The first of the pair is what goes; the run behind it is still the one a
    // monitor would read if it were the pair's last run.
    try std.testing.expectError(error.FileNotFound, store.tmp.dir.access(io, "3.jsonl", .{}));
    try store.tmp.dir.access(io, "3-1.jsonl", .{});
    // And the newest stamp is untouched.
    try store.tmp.dir.access(io, "202.jsonl", .{});
}

// A clock set before 1970 reads a negative number of nanoseconds, and a name
// spelled from one begins with `-`, which `logName` refuses: the log is written
// and then nothing ever counts it toward the retention window, so a machine
// whose clock is wrong in that direction grows the store without bound while
// still reporting itself pruned. The stamp `open` hands over is the oldest
// stamp there is rather than a negative one, so the log sorts and prunes like
// any other.
// A record's `ts` is the same machine's clock read a second time, and a
// monitor orders the store by it. A negative epoch is not an instant: it sorts
// below every record the store has ever held and reads as a run fifty-six years
// old, so the same clamp the log's own name gets is the one the record gets.
test "a record stamped from a clock before 1970 carries the epoch, not a negative" {
    const before_epoch_ns: i96 = -1_000_000_000;
    try std.testing.expectEqual(@as(i64, 0), recordStampMs(before_epoch_ns));
    // And the far side of the epoch is the reading itself, so the clamp is not
    // quietly taking every time before some other line.
    try std.testing.expectEqual(@as(i64, 1_000), recordStampMs(1_000_000_000));
    try std.testing.expectEqual(@as(i64, 1_759_000_000_000), recordStampMs(1_759_000_000_000_000_000));
    // The zero the clamp gives is the value a reader of the store can still
    // compare, which is the whole reason it is zero rather than the negative.
    try std.testing.expect(recordStampMs(before_epoch_ns) >= 0);
    // A clock set far ahead is the same narrowing from the other end. The
    // reading is an `i96`, and in milliseconds it still reaches past what an
    // `i64` holds, so a host whose clock is set past what the machine has
    // reached is a machine this record cannot be written for. The last stamp
    // there is, which a monitor can still order.
    try std.testing.expectEqual(std.math.maxInt(i64), recordStampMs(std.math.maxInt(i96)));
}

test "a log named from a clock before 1970 is still one the pruner counts" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const dir_path = try store.path();

    // The stamp `open` computes for a clock reading before the epoch.
    const before_epoch_ns: i128 = -1_000_000_000;
    const stamp = logStamp(before_epoch_ns);
    try std.testing.expectEqual(@as(u128, 0), stamp);
    // The same reading on the far side of the epoch is the stamp itself, so the
    // clamp is not quietly taking every time before some other line.
    try std.testing.expectEqual(@as(u128, 1_000_000_000), logStamp(1_000_000_000));
    const log = createSessionLog(io, arena, dir_path, stamp) orelse return error.TestUnexpectedResult;
    log.close(io);
    try store.tmp.dir.access(io, "0.jsonl", .{});
    // The name a negative stamp would have produced is one the pruner does not
    // recognise, which is the whole reason the stamp is clamped.
    try std.testing.expect(logName("-1000000000.jsonl") == null);
    // The spellings `{d}` never writes are not this program's either: a
    // zero-padded stamp, a `-0` suffix, and a zero-padded attempt each parse
    // to a key a real log here carries, so all three would take a window
    // slot from the log that key belongs to.
    try std.testing.expect(logName("00012.jsonl") == null);
    try std.testing.expect(logName("12-0.jsonl") == null);
    try std.testing.expect(logName("12-01.jsonl") == null);
    try std.testing.expect(logName("0-0.jsonl") == null);
    try std.testing.expect(logName("00.jsonl") == null);
    // And the canonical spellings still parse: stamp zero alone, stamp and
    // suffix, and a multi-digit attempt. The values are the key the pruner
    // orders by, so a parse that swapped them (or folded attempt into stamp)
    // would keep `!= null` green while pruning a newer log first.
    try std.testing.expectEqual(LogName{ .stamp = 0, .attempt = 0 }, logName("0.jsonl").?);
    try std.testing.expectEqual(LogName{ .stamp = 12, .attempt = 1 }, logName("12-1.jsonl").?);
    try std.testing.expectEqual(LogName{ .stamp = 12, .attempt = 10 }, logName("12-10.jsonl").?);

    var i: usize = 0;
    while (i < max_session_logs) : (i += 1) {
        const filler = createSessionLog(io, arena, dir_path, @intCast(i + 3)) orelse return error.TestUnexpectedResult;
        filler.close(io);
    }
    try std.testing.expectEqual(@as(usize, 1), pruneSessions(io, arena, dir_path, test_now_ns));

    // The zero-stamped log is the oldest of the store, so it is the one the
    // window takes, and what is left is the limit rather than the limit plus
    // a log nothing was counting.
    try std.testing.expectError(error.FileNotFound, store.tmp.dir.access(io, "0.jsonl", .{}));
    try std.testing.expectEqual(max_session_logs, try countSessionLogs(io, dir_path));
}

test "the session store prunes the logs a re-run wrote beside the first" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const dir_path = try store.path();

    var i: usize = 0;
    while (i < max_session_logs) : (i += 1) {
        const log = createSessionLog(io, arena, dir_path, @intCast(i + 1)) orelse return error.TestUnexpectedResult;
        log.close(io);
        // Every run here is a re-run of the one before it: the same stamp, so
        // the log goes beside the first rather than over it.
        const beside = createSessionLog(io, arena, dir_path, @intCast(i + 1)) orelse return error.TestUnexpectedResult;
        beside.close(io);
    }
    try std.testing.expectEqual(max_session_logs * 2, try countSessionLogs(io, dir_path));

    // A window of this width takes one of each pair, and the report counts
    // only the logs it removed: the `1` stamp twice, the rest once.
    try std.testing.expectEqual(@as(usize, max_session_logs), pruneSessions(io, arena, dir_path, test_now_ns));

    try std.testing.expectEqual(max_session_logs, try countSessionLogs(io, dir_path));
    // The oldest stamp is gone entirely, the newest is still there in both of
    // its names, so the monitor reading the store still sees this run.
    try std.testing.expectError(error.FileNotFound, store.tmp.dir.access(io, "1.jsonl", .{}));
    try std.testing.expectError(error.FileNotFound, store.tmp.dir.access(io, "1-1.jsonl", .{}));
    const newest = try arena.print("{d}.jsonl", .{max_session_logs});
    try store.tmp.dir.access(io, newest, .{});
    const newest_beside = try arena.print("{d}-1.jsonl", .{max_session_logs});
    try store.tmp.dir.access(io, newest_beside, .{});
}

/// How many of the store's own logs are there, by the same rule `pruneSessions`
/// prunes by, so the count a test asserts is the count the pruner sees. The
/// store may be named absolute, or relative to the working directory, which
/// `open` accepts and an absolute path alone would not exercise.
fn countSessionLogs(io: Io, session_dir: []const u8) !usize {
    var dir = try std.Io.Dir.openDir(std.Io.Dir.cwd(), io, session_dir, .{ .iterate = true });
    defer dir.close(io);
    return countLogsIn(dir, io);
}

/// The clock the store tests prune against. The tests write stamps of a few
/// hundred nanoseconds, so a reading a few hundred seconds past the epoch
/// leaves every one of them well inside the age window, and the count window
/// stays the thing each of those tests is about. The age window has its own.
const test_now_ns: i128 = @as(i128, max_session_logs + 1) * std.time.ns_per_s;

fn countLogsIn(dir: Io.Dir, io: Io) !usize {
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (logName(entry.name) != null) n += 1;
    }
    return n;
}

// The pruner reads the store's top level only, so a namesake in a subdirectory
// is never counted or deleted: `createSessionLog` writes in the store itself,
// and recursing would open every subdirectory a tool left behind.
test "a log in a subdirectory is left alone by the top-level pruner" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const dir_path = try store.path();

    try store.tmp.dir.createDirPath(io, "0archive");
    const total = max_session_logs + 1;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const nested = i == 0;
        const name = if (nested) "0archive/1.jsonl" else try arena.print("{d}.jsonl", .{i});
        try store.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "log" });
    }

    // Top level holds 200 logs (1.jsonl..200.jsonl), already at the window,
    // so nothing is deleted and the nested namesake survives untouched.
    try std.testing.expectEqual(@as(usize, 0), pruneSessions(io, arena, dir_path, test_now_ns));

    try store.tmp.dir.access(io, "0archive/1.jsonl", .{});
    try store.tmp.dir.access(io, "1.jsonl", .{});
    try store.tmp.dir.access(io, try arena.print("{d}.jsonl", .{total - 1}), .{});
    try std.testing.expectEqual(max_session_logs, try countSessionLogs(io, dir_path));
}

// A store that cannot be opened is a store that is not pruned, and nothing
// else in the run says so: the log this run writes goes on arriving, so the
// monitor sees a live run and a directory that is quietly over its limit, and
// every later run prunes nothing and says nothing. The reason is named instead.
test "a store that cannot be opened is named, and deletes nothing" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();

    // A path nothing holds, under a directory that does exist, so the failure
    // is the store's and not a typo in the test's own temporary directory.
    const missing = try std.fs.path.join(arena, &.{ try store.path(), "not-a-store" });

    // The call the run makes. It returns rather than propagating, because a
    // store that cannot be pruned costs the run nothing but its disk; what
    // changed is that the run is told, so an operator watching the directory
    // fill knows to look.
    // The count is the part a monitor can be held to, and a store that could
    // not be walked has no window to prune against.
    try std.testing.expectEqual(@as(usize, 0), pruneSessions(io, arena, missing, test_now_ns));
    try std.testing.expectError(error.FileNotFound, store.tmp.dir.access(io, "not-a-store", .{}));
}

// Two prunes of one store serialize on the flock `pruneSessionsTo` holds
// from its walk through its deletes: without it both settle on the same
// oldest prefix, and a name freed and re-created between one walk and its
// deletes (a clamped clock reuses stamps) is unlinked from under the run
// now writing it. Driven through `pruneSessionsTo` itself, not a second
// descriptor re-enacting the flock: a tryLock on a sibling proves only
// that flock excludes, which the kernel guarantees regardless of this
// code. If the lock acquisition in `pruneSessionsTo` were deleted, the
// blocked pass below would walk the store and delete the over-window
// logs while the first pruner still holds its lock; asserting that every
// log survives untouched until the lock frees is what fails then.
test "a prune lock is held while a prune runs" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const dir_path = try store.path();

    // Two logs over a keep of one: an unblocked pass deletes the oldest.
    for ([_]u128{ 1, 2 }) |stamp| {
        const name = try arena.print("{d}.jsonl", .{stamp});
        try store.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "{}" });
    }
    // The lock file is not a log name, so the count window never sees it.
    try std.testing.expect(logName(prune_lock_name) == null);

    var held = try store.tmp.dir.createFile(io, prune_lock_name, .{ .read = true, .truncate = false, .lock = .exclusive });

    // `pruneSessionsTo` takes the lock with a blocking createFile, so
    // driving it inline here would wait on the held lock forever. Run it
    // on a task and give it a bounded chance to (wrongly) finish: a
    // lock-free pass over two tiny files completes well inside the
    // window, a correctly blocked one is still waiting when it expires.
    const Prune = struct {
        fn run(task_io: Io, task_arena: std.mem.Allocator, task_dir: []const u8, removed: *usize, done: *std.atomic.Value(bool)) void {
            removed.* = pruneSessionsTo(task_io, task_arena, task_dir, 1, test_now_ns);
            done.store(true, .release);
        }
    };
    var removed: usize = 0;
    var done = std.atomic.Value(bool).init(false);
    var future = io.async(Prune.run, .{ io, arena, dir_path, &removed, &done });
    defer _ = future.cancel(io);

    try net.durationMs(500).sleep(io);
    try std.testing.expect(!done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), try countSessionLogs(io, dir_path));

    // Released, the same pass lands whole: the oldest log goes, the
    // newest stays, and the count it reports is the delete it made.
    held.close(io);
    _ = future.await(io);
    try std.testing.expect(done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), removed);
    try std.testing.expectEqual(@as(usize, 1), try countSessionLogs(io, dir_path));
    try std.testing.expectError(error.FileNotFound, store.tmp.dir.access(io, "1.jsonl", .{}));
    try store.tmp.dir.access(io, "2.jsonl", .{});
}

// A log a run still holds open is live, and a prune whose window reaches it
// must not unlink it from under the writer: the flock `createSessionLog`
// takes is the only thing separating the two, because a writer never takes
// the prune lock. With a stamp the window reaches (a clamped clock reuses
// stamps, so the oldest name can be the live one), the held log survives
// while the unlocked prefix behind it is pruned, and once its writer closes
// it the next prune takes it.
test "a prune does not delete a log a run still holds open" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const dir_path = try store.path();

    var live = createSessionLog(io, arena, dir_path, 1) orelse return error.TestUnexpectedResult;
    for ([_]u128{ 2, 3 }) |stamp| {
        const log = createSessionLog(io, arena, dir_path, stamp) orelse return error.TestUnexpectedResult;
        log.close(io);
    }

    // A window of one names stamps 1 and 2: 2 goes, the live 1 stays.
    try std.testing.expectEqual(@as(usize, 1), pruneSessionsTo(io, arena, dir_path, 1, 0));
    try store.tmp.dir.access(io, "1.jsonl", .{});
    try std.testing.expectError(error.FileNotFound, store.tmp.dir.access(io, "2.jsonl", .{}));
    try store.tmp.dir.access(io, "3.jsonl", .{});

    live.close(io);
    try std.testing.expectEqual(@as(usize, 1), pruneSessionsTo(io, arena, dir_path, 1, 0));
    try std.testing.expectError(error.FileNotFound, store.tmp.dir.access(io, "1.jsonl", .{}));
}

// The create/prune window on a platform whose flock lands after the name is
// visible: a pruner can lock and unlink the fresh inode before the creator's
// flock lands, and the creator must not hand out a log whose name is gone
// (its records would land in an unlinked inode no monitor reads). The race
// itself is timing, so the state it leaves is built directly: an open,
// flocked log whose name has been unlinked. Opening the next log at that
// stamp must move to the freed name's neighbour and hand out a file whose
// name still points at it, which the re-check in
// `createSessionLog` retries on.
test "a log whose name was unlinked under its open is not handed out" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const dir_path = try store.path();

    var orphan = createSessionLog(io, arena, dir_path, 1) orelse return error.TestUnexpectedResult;
    defer orphan.close(io);
    const orphan_path = try std.fs.path.join(arena, &.{ dir_path, "1.jsonl" });
    try std.testing.expect(try logStillNamed(io, orphan, orphan_path));
    try store.tmp.dir.deleteFile(io, "1.jsonl");
    // The state the create/prune window leaves: an open, flocked log whose
    // name is gone. `createSessionLog` retries on exactly this verdict, so
    // the handed-out log below is the recreated name's inode, not this one.
    try std.testing.expect(!try logStillNamed(io, orphan, orphan_path));

    const log = createSessionLog(io, arena, dir_path, 1) orelse return error.TestUnexpectedResult;
    defer log.close(io);
    try std.testing.expect(try logStillNamed(io, log, orphan_path));
    // Writing through the handed-out handle is visible at the name a
    // monitor reads, and its inode is not the orphan's.
    try log.writeStreamingAll(io, "kept\n");
    var buf: [8]u8 = undefined;
    var reopened = try store.tmp.dir.openFile(io, "1.jsonl", .{ .mode = .read_only });
    defer reopened.close(io);
    const read = try reopened.readStreaming(io, &.{&buf});
    try std.testing.expectEqualStrings("kept\n", buf[0..read]);
    try std.testing.expect((try log.stat(io)).inode != (try orphan.stat(io)).inode);
}

// A run whose store cannot be created records nothing, and from outside a
// monitor sees the same thing as a run whose log was turned off. Only the
// first is a problem with the machine, so only the first is named.
test "a store that cannot be created gives the run no log rather than a silent one" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();

    // A regular file where the store's directory should be. `createDirPath`
    // refuses it, and the run goes on with no log rather than a broken one.
    // The path is the one `open` is given: an absolute one, so nothing is
    // created outside this test's own temporary directory.
    try store.tmp.dir.writeFile(io, .{ .sub_path = "blocked", .data = "not a directory" });
    const blocked = try arena.print("{s}{c}blocked{c}sessions", .{ try store.path(), std.fs.path.sep, std.fs.path.sep });

    // An environment with no home, so `recordCwd` keeps the directory whole.
    var no_env: std.process.Environ.Map = .init(std.testing.allocator);
    defer no_env.deinit();
    try std.testing.expectEqual(@as(?Session, null), open(io, arena, &no_env, blocked, "test/model"));
    // Still not a directory: the refusal left nothing behind for the next run
    // to walk into.
    const still_a_file = try store.tmp.dir.readFileAlloc(io, "blocked", arena, .limited(64));
    try std.testing.expectEqualStrings("not a directory", still_a_file);
}

// The names in a session store arrive on a directory walk rather than out of
// this program: `MICROAGENT_SESSION_DIR` can point the store anywhere, the walk
// enters every subdirectory it meets, and a tool call that ran with the store
// inside its reach leaves a name in it that no run wrote. `pruneSessions`
// deletes files, so the two properties a fuzzer can see are that a name this
// program would never have written is never deleted, and that what is left is
// the newest of the names it did write. Both numbers in a name are read with
// `parseInt`, and which of two names is older is a three-key comparison over
// them, so a seed that carries both spellings of a stamp and both sides of the
// `-N` pair is the shape that decides it.
//
// `std.testing.fuzz` runs this corpus on every `zig build test`, and through
// the fuzzer's mutations when the test binary is built in fuzz mode. One name
// per line, and a space is part of a name rather than a separator: a name with
// a space in it is a file a filesystem holds and a walk reports.
const store_name_corpus = [_][]const u8{
    "",
    "\n",
    "1.jsonl\n2.jsonl\n3.jsonl\n4.jsonl",
    "1.jsonl\n1-1.jsonl\n2.jsonl\n2-1.jsonl",
    "00012.jsonl\n12.jsonl\n12-0.jsonl\n12-1.jsonl\n13.jsonl",
    "1.jsonl\n10.jsonl\n2.jsonl\n9.jsonl",
    "1.jsonl\n1-9.jsonl\n1-10.jsonl\n1-11.jsonl",
    "0.jsonl\n00.jsonl\n0-0.jsonl\n0-1.jsonl",
    "notes.jsonl\n1.jsonl\n2.jsonl\nkeep.jsonl",
    "README\n1.jsonl\n2.jsonl\n3.jsonl",
    ".jsonl\n1.jsonl\n2.jsonl",
    "1.JSONL\n1.jsonl\n2.jsonl",
    "1.jsonl.bak\n1.jsonl\n2.jsonl",
    "1.jsonl\n-1.jsonl\n1-.jsonl\n1-1-.jsonl\n2.jsonl",
    "18446744073709551616.jsonl\n340282366920938463463374607431768211456.jsonl\n1.jsonl\n2.jsonl",
    "99999999999999999999999999999999999999.jsonl\n1.jsonl\n2.jsonl",
    "-1.jsonl\n+1.jsonl\n1 .jsonl\n 1.jsonl\n2.jsonl",
    "1.jsonl\n1.jsonl\n1.jsonl\n1.jsonl",
    "1.jsonl\n../../etc/passwd\n2.jsonl\n3.jsonl",
    "1.jsonl\n\u{65e5}\u{8a00}.jsonl\n2.jsonl\n3.jsonl",
    "1.jsonl\n2.jsonl\n3.jsonl\n4.jsonl\n5.jsonl\n6.jsonl\n7.jsonl\n8.jsonl",
};

// The count window adds `keep` to the index rather than subtracting it from
// the store size, so a window past the size of the store deletes nothing.
// The addition saturates: a plain `+` at maxInt wraps to the smallest
// window, and every log in the store reads as over-count and is deleted.
test "a prune window past the size of the store deletes nothing" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const dir_path = try store.path();

    var i: usize = 0;
    while (i < 5) : (i += 1) {
        const name = try arena.print("{d}.jsonl", .{i + 1});
        try store.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "{}" });
    }

    try std.testing.expectEqual(@as(usize, 0), pruneSessionsTo(io, arena, dir_path, std.math.maxInt(usize), 0));
    var n: usize = 0;
    while (n < 5) : (n += 1) {
        try store.tmp.dir.access(io, try arena.print("{d}.jsonl", .{n + 1}), .{});
    }
}

test "a fuzzed store name is deleted only when the pruner wrote it" {
    try std.testing.fuzz({}, fuzzStoreNames, .{ .corpus = &store_name_corpus });
}

fn fuzzStoreNames(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var scratch: [4 * 1024]u8 = undefined;
    const text: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    // A window small enough that a handful of names reaches past it, so the
    // delete loop runs on every iteration rather than on a rare one.
    const keep: usize = 3;

    const Written = struct { name: []const u8, key: ?LogName };
    var written: std.ArrayList(Written) = .empty;
    defer written.deinit(gpa);

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (written.items.len >= 16) break;
        // A name no filesystem holds never reaches the walk, so seeding one
        // says nothing about what the pruner does with what does.
        if (line.len == 0 or line.len > 255) continue;
        if (std.mem.indexOfAny(u8, line, "/\x00") != null) continue;
        if (std.mem.eql(u8, line, ".") or std.mem.eql(u8, line, "..")) continue;
        // A name written twice is one file, and counting it twice would make
        // the store look larger than it is.
        var seen = false;
        for (written.items) |w| {
            if (std.mem.eql(u8, w.name, line)) seen = true;
        }
        if (seen) continue;
        try tmp.dir.writeFile(io, .{ .sub_path = line, .data = "log" });
        try written.append(gpa, .{ .name = line, .key = logName(line) });
    }

    // A clock at the epoch expires nothing, so the two properties this fuzzer
    // reads are the count window's alone. The age window prunes the same
    // prefix, and `the session store drops a log the age window has passed`
    // is the test on it.
    const removed = pruneSessionsTo(io, arena, dir_path, keep, 0);

    // A name no run of this program wrote is not its to delete, whatever the
    // walk found beside it and wherever in the window it would have sorted.
    var survivors: std.ArrayList(Written) = .empty;
    defer survivors.deinit(gpa);
    var deleted: std.ArrayList(Written) = .empty;
    defer deleted.deinit(gpa);
    for (written.items) |w| {
        if (w.key == null) {
            try tmp.dir.access(io, w.name, .{});
            continue;
        }
        if (tmp.dir.access(io, w.name, .{})) |_| {
            try survivors.append(gpa, w);
        } else |_| {
            try deleted.append(gpa, w);
        }
    }

    // The window is on the store's own logs only: what is left is the window,
    // or the whole store when it never reached it.
    try std.testing.expectEqual(@min(keep, survivors.items.len + deleted.items.len), survivors.items.len);
    // And the report is the same set the directory holds: a pruner that
    // removed a name the walk never saw, or left one out of its own count,
    // is wrong whichever of the two it did.
    try std.testing.expectEqual(deleted.items.len, removed);
    // And what is left is the newest of them, so no log that survived is older
    // than one that was deleted.
    for (deleted.items) |gone| {
        for (survivors.items) |kept| {
            try std.testing.expect(!kept.key.?.olderThan(gone.key.?));
        }
    }
}

// A session record is the one thing this module writes for somebody else to
// read: a monitor opens the file mid-run and takes each line as a response. The
// strings in it came from outside the process (the model name off a request the
// program built, the finish reason out of the provider's stream), and the store
// is JSONL, so the property worth asserting is that whatever those strings are
// the record is still exactly one line and that line still reads back as the
// strings that went into it. A record that carried a newline would split into
// two lines the monitor reads as two responses, and a record that lost a
// character would bill a run for tokens it never spent.
//
// `std.testing.fuzz` runs this corpus on every `zig build test`, and through the
// fuzzer's mutations when the test binary is built in fuzz mode. The corpus
// carries the escapes, the controls and the malformed sequences a cut code
// point or a latin-1 file leaves behind, in the three fields together and in
// each on its own.
const session_record_corpus = [_][]const u8{
    "",
    "a",
    "\n",
    "\r\n\r\n",
    "\t\x00",
    "\x1b[2J\x1b[31m\x07",
    "quote\" backslash\\ newline\n tab\t",
    "{\"content\":\"already a record\"}",
    "caf\u{00e9}",
    "\u{65e5}\u{8a00}\u{1f600}",
    "\u{2028}\u{2029}",
    "/home/me/projects/\u{1f600}",
    "openai/gpt-4o\nstop",
    "openrouter/auto\nlength",
    "vendor/model\r\ntool_calls",
    "\xc3\n\xe6\x97\n\xf0\x9f",
    "\xed\xa0\x80\n\xf8\x88\x80\x80\x80",
    "\xff\xfe\n\xc2\n\xc3\x28",
    "ok\xff\ntool\xfe",
    "a\nb\nc\nd",
    "vendor/model-with-a-name-long-enough-to-push-the-record\nstop",
    chat.repeat(32, "\x00").* ++ "\n" ++ chat.repeat(32, "m").*,
};

test "a fuzzed session record is one line that reads back as itself" {
    try std.testing.fuzz({}, fuzzSessionRecord, .{ .corpus = &session_record_corpus });
}

fn fuzzSessionRecord(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var scratch: [8 * 1024]u8 = undefined;
    const text: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];

    // The arena is the caller's, the way `writeRecord` builds a record: the
    // line it hands back is the buffer's whole capacity and not a length a
    // caller can free by, so it is owned by the run rather than by the test.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The six strings, split out of the same bytes so one seed reaches all of
    // them at once, and a cut inside any one of them.
    const third = text.len / 3;
    const cwd = text[0..third];
    const model = text[third .. 2 * third];
    const tail = text[2 * third ..];
    const quarter = tail.len / 4;
    const finish_reason = try arena.dupe(u8, tail[0..quarter]);
    const served_model = try arena.dupe(u8, tail[quarter .. 2 * quarter]);
    const fingerprint = try arena.dupe(u8, tail[2 * quarter .. 3 * quarter]);
    const stream_error = try arena.dupe(u8, tail[3 * quarter ..]);

    // The numbers the provider chose, at the ends a count reaches: a stamp and
    // a duration are both read back by a monitor and summed, so a counter that
    // arrives as something other than what was spent is a wrong bill. JSON has
    // no integer wider than i64, and a counter a monitor reads is parsed as
    // one, so the values here stay in the range it can read back.
    var nums: [24]u8 = undefined;
    const got_nums = smith.slice(&nums);
    const ts_ms: i64 = if (got_nums >= 8) std.mem.readInt(i64, nums[0..8], .little) else 0;
    const elapsed_ms: u64 = if (got_nums >= 16) std.mem.readInt(u64, nums[8..16], .little) else 0;
    const total: u64 = if (got_nums >= 24) std.mem.readInt(u64, nums[16..24], .little) else 0;

    const result: chat.ChatResult = .{
        .prompt_tokens = 1,
        .cached_tokens = 2,
        .completion_tokens = 3,
        .reasoning_tokens = 4,
        .total_tokens = total,
        .finish_reason = finish_reason,
        .served_model = served_model,
        .fingerprint = fingerprint,
        .stream_error = stream_error,
    };

    const line = try sessionRecord(arena, ts_ms, 1, spellJsonString(arena, cwd), spellJsonString(arena, model), .{ .elapsed_ms = elapsed_ms, .response = &result });

    // One record, one line. The store is JSONL and a monitor reads it while the
    // run is still going, so a newline inside any of the strings splits the
    // record into two responses the monitor will not join back together.
    try std.testing.expect(std.mem.endsWith(u8, line, "\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));

    try std.testing.expect(try std.json.validate(gpa, line[0 .. line.len - 1]));

    const parsed = try std.json.parseFromSlice(std.json.Value, arena, line[0 .. line.len - 1], .{});
    const obj = parsed.value.object;

    // The strings that went in are the strings a monitor reads, and the
    // numbers are the numbers the record was built from.
    try expectSameString(obj, "cwd", cwd);
    try expectSameString(obj, "model", model);
    // The model that answered beside the one the run asked for: the record is
    // what outlives the run, so it is the only place a reader can find which
    // snapshot behind a routed name produced it.
    try expectSameString(obj, "served_model", served_model);
    try expectSameString(obj, "fingerprint", fingerprint);
    try expectSameString(obj, "finish_reason", finish_reason);
    // A stream the provider abandoned still carries choices, so the record is
    // the only place a reader can tell it from one that ran to its end.
    try expectSameString(obj, "stream_error", stream_error);
    const usage = obj.get("usage").?.object;
    try std.testing.expectEqual(@as(i64, 1), usage.get("prompt_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 2), usage.get("cached_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 3), usage.get("completion_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 4), usage.get("reasoning_tokens").?.integer);
    // A counter past what a JSON reader spells as an `i64` is written at
    // that largest spellable count (`jsonCount`), so the value read back
    // is the clamp, and still an integer rather than a `number_string`.
    try std.testing.expectEqual(jsonCount(total), usage.get("total_tokens").?.integer);
    try std.testing.expectEqual(jsonCount(elapsed_ms), obj.get("elapsed_ms").?.integer);
    try std.testing.expectEqual(ts_ms, obj.get("ts").?.integer);
}

/// The field reads back as the bytes that went in, for text. A byte that is not
/// part of a valid sequence is written as U+FFFD, so what comes back is still
/// text and never longer than the three bytes each replacement takes.
fn expectSameString(obj: std.json.ObjectMap, key: []const u8, text: []const u8) !void {
    const got = chat.str(obj.get(key)) orelse return error.TestUnexpectedResult;
    if (std.unicode.utf8ValidateSlice(text)) {
        try std.testing.expectEqualStrings(text, got);
    } else {
        try std.testing.expect(std.unicode.utf8ValidateSlice(got));
        try std.testing.expect(got.len <= text.len * 3);
    }
}

// A clock jumped forward past every stamp would otherwise let the age window
// empty the store in one pass: the only durable record of those runs gone
// before anyone reads the prune note, with no soft-delete window. The pass is
// capped (older count-window deletions still run in full), and a later run
// continues it, converting the remainder once the store is back under count.
test "a jumped-forward clock prunes at most the age cap in one pass" {
    var store = try StoreFixture.init(std.testing.allocator);
    defer store.deinit();
    const io = store.io();
    const arena = store.arena();
    const dir_path = try store.path();
    const day_ns = ns_per_day;
    // 30 logs a day apart starting day 31, all inside the window at day 60.
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        const name = try arena.print("{d}.jsonl", .{31 * day_ns + @as(u128, @intCast(i)) * day_ns});
        try store.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "{}" });
    }
    try std.testing.expectEqual(@as(usize, 30), try countSessionLogs(io, dir_path));
    // The jumped reading (a year on) expires all 30 by age; one pass takes 10.
    const jumped_now: i128 = @intCast(400 * day_ns + 31 * day_ns);
    try std.testing.expectEqual(@as(usize, max_age_prune_per_pass), pruneSessions(io, arena, dir_path, jumped_now));
    try std.testing.expectEqual(@as(usize, 30 - max_age_prune_per_pass), try countSessionLogs(io, dir_path));
    // The next pass continues: another capful, oldest first.
    try std.testing.expectEqual(@as(usize, max_age_prune_per_pass), pruneSessions(io, arena, dir_path, jumped_now));
    try std.testing.expectEqual(@as(usize, 30 - 2 * max_age_prune_per_pass), try countSessionLogs(io, dir_path));
}

// The concurrent-records test above proves every turn appears exactly once,
// but reads only `turn` off each line: a record whose counters, stamp or
// strings were swapped between writers keeps its turn and passes it. This
// repeats the concurrent writes over a pinned store -- one stamp for every
// record, so the inline bytes are spellable in advance -- and compares every
// threaded line byte for byte with the inline record for its turn, so a line
// that differs from the one-thread result in any byte fails. The overlap
// gate is the same one that test makes: without two writers in flight at
// once the comparison would be the one-thread code against itself, and the
// exact-output contract `openAt` states (a store it can spell out in
// advance, from its name to its last record) is what makes byte equality
// the right compare, not a tolerance.
//
// The two writers carry different responses -- different token counts,
// elapsed times, statuses and attempts -- because identical payloads would
// let the byte compare pass on a line built from the other writer's
// result: only `turn` differs between byte-identical replies, and a slot
// shared between writers (the `line_scratch` a hand-built store carries,
// say) that kept one writer's line under the other's turn would still
// match the next turn's expectation wherever the two payloads agreed.
// With the payloads apart, every expected line is distinct in its counters
// as well as its turn, and a line carrying the wrong writer's reply fails
// whichever turn it lands on. Which writer wrote a given turn is the race
// itself, so the expectation is the two inline spellings per turn, not one.
test "threaded session records equal the inline records byte for byte" {
    const cpu_count = runnableCpus();
    if (cpu_count < 2) {
        std.debug.print("\nskipped: one CPU, so the concurrent writers have no second thread to run on here\n", .{});
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var f = try StoreFixture.init(alloc);
    defer f.deinit();
    const io = f.io();
    var locked: chat.LockedArena = .{ .io = io, .inner = f.arena() };
    const arena = locked.allocator();
    const store = try storeRelative(arena, io, f.tmp);
    var no_env: std.process.Environ.Map = .init(alloc);
    defer no_env.deinit();
    const pinned: i128 = 1_700_000_000_123_456_789;
    var session: ?Session = openAt(io, arena, &no_env, store, "test/model", pinned) orelse return error.TestUnexpectedResult;
    const expected_name = try arena.print("{d}.jsonl", .{@as(u128, @intCast(pinned))});
    const cwd_json = session.?.cwd_json;
    const model_json = session.?.model_json;
    const total: usize = 201;
    var in_flight: std.atomic.Value(u32) = .init(0);
    var max_in_flight: std.atomic.Value(u32) = .init(0);
    const Writers = struct {
        fn enter(io_: Io, active: *std.atomic.Value(u32), high: *std.atomic.Value(u32)) void {
            const now = active.fetchAdd(1, .acq_rel) + 1;
            _ = high.fetchMax(now, .acq_rel);
            var waited_ns: i64 = 0;
            while (active.load(.acquire) < 2 and waited_ns < 250 * std.time.ns_per_ms) {
                io_.sleep(.{ .nanoseconds = std.time.ns_per_ms }, .awake) catch return;
                waited_ns += std.time.ns_per_ms;
            }
        }
        fn run(io_: Io, arena_: std.mem.Allocator, slot: *?Session, count: usize, elapsed_ms: u64, result: *const chat.ChatResult, active: *std.atomic.Value(u32), high: *std.atomic.Value(u32)) void {
            enter(io_, active, high);
            defer _ = active.fetchSub(1, .acq_rel);
            var i: usize = 0;
            while (i < count) : (i += 1) writeRecord(io_, arena_, slot, elapsed_ms, result);
        }
    };
    // The two writers' replies, apart in every counted field a record
    // carries. `writeRecord` reads its counters out of the reply and the
    // elapsed beside it, so varying both keeps a line built from the other
    // writer's reply distinct from its own at every turn -- the property
    // the two-spellings expectation below compares against.
    var one_result: chat.ChatResult = .{ .completion_tokens = 1, .prompt_tokens = 11, .http_status = 200, .attempts = 1 };
    var two_result: chat.ChatResult = .{ .completion_tokens = 2, .prompt_tokens = 22, .http_status = 500, .attempts = 3 };
    var tasks: std.Io.Group = .init;
    defer tasks.cancel(io);
    try tasks.concurrent(io, Writers.run, .{ io, arena, &session, total / 2, 1, &one_result, &in_flight, &max_in_flight });
    try tasks.concurrent(io, Writers.run, .{ io, arena, &session, total - total / 2, 2, &two_result, &in_flight, &max_in_flight });
    try tasks.await(io);
    try std.testing.expect(max_in_flight.load(.acquire) >= 2);
    close(io, &session);
    const ts_ms = recordStampMs(pinned);
    var expected: std.ArrayList([]const u8) = .empty;
    defer expected.deinit(arena);
    var expected_two: std.ArrayList([]const u8) = .empty;
    defer expected_two.deinit(arena);
    var want_turn: u64 = 1;
    while (want_turn <= total) : (want_turn += 1) {
        const one_line = try sessionRecord(arena, ts_ms, want_turn, cwd_json, model_json, .{ .elapsed_ms = 1, .response = &one_result, .http_status = one_result.http_status, .attempts = one_result.attempts, .tool_calls = one_result.tool_records.items });
        try expected.append(arena, try arena.dupe(u8, one_line));
        const two_line = try sessionRecord(arena, ts_ms, want_turn, cwd_json, model_json, .{ .elapsed_ms = 2, .response = &two_result, .http_status = two_result.http_status, .attempts = two_result.attempts, .tool_calls = two_result.tool_records.items });
        try expected_two.append(arena, try arena.dupe(u8, two_line));
    }
    // Both spellings at every turn, and no two of the pair equal: an
    // expectation that cannot tell the writers apart would pass a line
    // carrying the other writer's counters under its own turn.
    for (expected.items, expected_two.items) |line, other_line| try std.testing.expect(!std.mem.eql(u8, line, other_line));
    for (expected.items, 0..) |line, at| {
        for (expected.items[at + 1 ..]) |other| try std.testing.expect(!std.mem.eql(u8, line, other));
    }
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ store, expected_name }), alloc, .unlimited);
    defer alloc.free(bytes);
    try std.testing.expectEqual(total, std.mem.count(u8, bytes, "\n"));
    var seen: [total + 1]bool = @splat(false);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |entry| {
        if (entry.len == 0) continue;
        const with_newline = try arena.print("{s}\n", .{entry});
        const parsed = std.json.parseFromSlice(std.json.Value, arena, entry, .{}) catch return error.TestUnexpectedResult;
        const got_turn = parsed.value.object.get("turn").?.integer;
        try std.testing.expect(got_turn >= 1 and got_turn <= total);
        try std.testing.expect(!seen[@intCast(got_turn)]);
        seen[@intCast(got_turn)] = true;
        // Either writer's inline bytes for this turn: which one the race
        // gave the turn to is not this test's to predict, but a line built
        // from anything else -- swapped counters, a stale spelling, the
        // other writer's reply under a turn neither spelling covers --
        // matches neither and fails.
        const want_one = expected.items[@intCast(got_turn - 1)];
        const want_two = expected_two.items[@intCast(got_turn - 1)];
        try std.testing.expect(std.mem.eql(u8, want_one, with_newline) or std.mem.eql(u8, want_two, with_newline));
    }
    for (seen[1..]) |was_seen| try std.testing.expect(was_seen);
}

test "selectOldest partitions the k oldest entries across scrambled and duplicate inputs" {
    const gpa = std.testing.allocator;
    const n = 1024;
    const items = try gpa.alloc(LogName, n);
    defer gpa.free(items);

    // Scrambled unique stamps
    for (0..n) |i| {
        items[i] = .{ .stamp = (i *% 2654435761) % n, .attempt = i % 3 };
    }
    const k = n - 200;
    selectOldest(items, k);
    var max_left = items[0];
    for (items[1..k]) |item| {
        if (max_left.olderThan(item)) max_left = item;
    }
    for (items[k..]) |item| {
        try std.testing.expect(!item.olderThan(max_left));
    }

    // All-equal stamps (adversarial pivot case)
    for (0..n) |i| {
        items[i] = .{ .stamp = 1_750_000_000_000_000_000, .attempt = 0 };
    }
    selectOldest(items, k);
    try std.testing.expectEqual(@as(u128, 1_750_000_000_000_000_000), items[k].stamp);
}

test "formatLogName and logName round-trip across u64 and u128 boundaries" {
    const cases = [_]LogName{
        .{ .stamp = 0, .attempt = 0 },
        .{ .stamp = 9, .attempt = 1 },
        .{ .stamp = 10, .attempt = 12 },
        .{ .stamp = 999_999_999_999_999_999, .attempt = 0 },
        .{ .stamp = 1_750_000_000_000_000_000, .attempt = 7 },
        .{ .stamp = std.math.maxInt(u64), .attempt = 0 },
        .{ .stamp = @as(u128, std.math.maxInt(u64)) + 1, .attempt = 2 },
        .{ .stamp = std.math.maxInt(u128), .attempt = 0 },
    };
    var buf: [80]u8 = undefined;
    for (cases) |c| {
        const name = formatLogName(&buf, c);
        const parsed = logName(name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(c, parsed);
    }
}

test "saveConversation and loadConversation round-trip by explicit ID and suffix" {
    var f = try StoreFixture.init(std.testing.allocator);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();
    const store = try f.path();

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();

    // Null session and empty msgs are silent no-ops.
    var none: ?Session = null;
    saveConversation(io, arena, &none, "{\"role\":\"user\",\"content\":\"ignored\"}");

    const stamp: i128 = 1_750_000_000_000_000_000;
    var session = openAt(io, arena, &env, store, "test-model", stamp);
    defer close(io, &session);
    try std.testing.expect(session != null);
    try std.testing.expectEqualStrings("1750000000000000000", session.?.id);

    saveConversation(io, arena, &session, "");
    try std.testing.expectError(error.SessionNotFound, loadConversation(io, arena, store, session.?.id));

    const msgs = "{\"role\":\"system\",\"content\":\"hi\"},{\"role\":\"user\",\"content\":\"hello\"}";
    saveConversation(io, arena, &session, msgs);

    // Explicit ID, .msgs.json suffix, and .jsonl suffix all resolve to the same snapshot.
    const loaded = try loadConversation(io, arena, store, "1750000000000000000");
    try std.testing.expectEqualStrings("1750000000000000000", loaded.id);
    try std.testing.expectEqualStrings(msgs, loaded.msgs);

    const by_msgs = try loadConversation(io, arena, store, "1750000000000000000.msgs.json");
    try std.testing.expectEqualStrings("1750000000000000000", by_msgs.id);
    try std.testing.expectEqualStrings(msgs, by_msgs.msgs);

    const by_jsonl = try loadConversation(io, arena, store, "1750000000000000000.jsonl");
    try std.testing.expectEqualStrings("1750000000000000000", by_jsonl.id);
    try std.testing.expectEqualStrings(msgs, by_jsonl.msgs);

    // Permissions on POSIX must be 0o600.
    if (@import("builtin").os.tag != .windows) {
        const st = try f.tmp.dir.statFile(io, "1750000000000000000.msgs.json", .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    }
}

test "loadConversation with last picks the newest session snapshot" {
    var f = try StoreFixture.init(std.testing.allocator);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();
    const store = try f.path();

    // Empty store returns SessionNotFound.
    try std.testing.expectError(error.SessionNotFound, loadConversation(io, arena, store, "last"));

    // Write snapshots with numeric stamps (including multi-digit and -attempt suffix)
    // plus an unrelated .jsonl file with a higher stamp that has no snapshot.
    try f.tmp.dir.writeFile(io, .{ .sub_path = "900.msgs.json", .data = "[{\"role\":\"user\",\"content\":\"old\"}]" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "1000.msgs.json", .data = "[{\"role\":\"user\",\"content\":\"mid\"}]" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "1000-1.msgs.json", .data = "[{\"role\":\"user\",\"content\":\"newest\"}]" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "9999.jsonl", .data = "{}\n" });

    const loaded = try loadConversation(io, arena, store, "last");
    try std.testing.expectEqualStrings("1000-1", loaded.id);
    try std.testing.expectEqualStrings("{\"role\":\"user\",\"content\":\"newest\"}", loaded.msgs);
}

test "loadConversation rejects path traversal, invalid selectors, missing and malformed snapshots" {
    var f = try StoreFixture.init(std.testing.allocator);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();
    const store = try f.path();

    const bad_selectors = [_][]const u8{
        "",
        ".",
        "..",
        "../evil",
        "a/b",
        "a\\b",
        "foo..bar",
        "foo\x00bar",
        "foo\nbar",
        "foo\x7fbar",
        ".msgs.json",
        ".jsonl",
    };
    for (bad_selectors) |sel| {
        try std.testing.expectError(error.InvalidSessionId, loadConversation(io, arena, store, sel));
    }

    // Missing session and missing directory return SessionNotFound.
    try std.testing.expectError(error.SessionNotFound, loadConversation(io, arena, store, "does-not-exist"));
    const missing_dir = try std.fs.path.join(arena, &.{ store, "no-such-dir" });
    try std.testing.expectError(error.SessionNotFound, loadConversation(io, arena, missing_dir, "last"));
    try std.testing.expectError(error.SessionNotFound, loadConversation(io, arena, "", "last"));

    // Invalid JSON, non-array JSON, and invalid UTF-8 return InvalidSessionData.
    try f.tmp.dir.writeFile(io, .{ .sub_path = "not-array.msgs.json", .data = "{\"role\":\"user\"}" });
    try std.testing.expectError(error.InvalidSessionData, loadConversation(io, arena, store, "not-array"));

    try f.tmp.dir.writeFile(io, .{ .sub_path = "broken-json.msgs.json", .data = "[{\"role\":]" });
    try std.testing.expectError(error.InvalidSessionData, loadConversation(io, arena, store, "broken-json"));

    try f.tmp.dir.writeFile(io, .{ .sub_path = "bad-utf8.msgs.json", .data = "[\xff]" });
    try std.testing.expectError(error.InvalidSessionData, loadConversation(io, arena, store, "bad-utf8"));
}

test "reopen appends to existing session jsonl and updates msgs snapshot" {
    var f = try StoreFixture.init(std.testing.allocator);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();
    const store = try f.path();

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();

    const stamp: i128 = 1_750_000_000_000_000_001;
    var first = openAt(io, arena, &env, store, "model-a", stamp);
    try std.testing.expect(first != null);
    const id = first.?.id;

    var r1: chat.ChatResult = .{ .prompt_tokens = 10, .completion_tokens = 5, .total_tokens = 15, .http_status = 200, .attempts = 1 };
    writeRecord(io, arena, &first, 42, &r1);
    saveConversation(io, arena, &first, "{\"role\":\"user\",\"content\":\"turn1\"}");
    close(io, &first);

    // Reopen the same session ID and append a second record + updated conversation.
    var resumed = reopen(io, arena, &env, store, id, "model-a");
    try std.testing.expect(resumed != null);
    try std.testing.expectEqualStrings(id, resumed.?.id);
    try std.testing.expectEqual(@as(u64, 1), resumed.?.turn);

    var r2: chat.ChatResult = .{ .prompt_tokens = 20, .completion_tokens = 8, .total_tokens = 28, .http_status = 200, .attempts = 1 };
    writeRecord(io, arena, &resumed, 55, &r2);
    const updated_msgs = "{\"role\":\"user\",\"content\":\"turn1\"},{\"role\":\"assistant\",\"content\":\"ok\"},{\"role\":\"user\",\"content\":\"turn2\"}";
    saveConversation(io, arena, &resumed, updated_msgs);
    close(io, &resumed);

    // Verify both JSONL lines are present in order with turns 1 and 2.
    const log_name = try arena.print("{s}.jsonl", .{id});
    const bytes = try f.tmp.dir.readFileAlloc(io, log_name, arena, .limited(64 * 1024));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "\n"));
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const line1 = lines.next().?;
    const line2 = lines.next().?;
    const p1 = try std.json.parseFromSlice(std.json.Value, arena, line1, .{});
    const p2 = try std.json.parseFromSlice(std.json.Value, arena, line2, .{});
    try std.testing.expectEqual(@as(i64, 1), p1.value.object.get("turn").?.integer);
    try std.testing.expectEqual(@as(i64, 2), p2.value.object.get("turn").?.integer);

    // Verify the snapshot was updated.
    const loaded = try loadConversation(io, arena, store, id);
    try std.testing.expectEqualStrings(id, loaded.id);
    try std.testing.expectEqualStrings(updated_msgs, loaded.msgs);

    // Invalid IDs return null from reopen.
    try std.testing.expect(reopen(io, arena, &env, store, "../escape", "model-a") == null);
    try std.testing.expect(reopen(io, arena, &env, "", id, "model-a") == null);
}

test "prune removes sibling msgs.json when deleting old session logs" {
    var f = try StoreFixture.init(std.testing.allocator);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();
    const store = try f.path();

    try f.tmp.dir.writeFile(io, .{ .sub_path = "100.jsonl", .data = "{}\n" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "100.msgs.json", .data = "[{\"role\":\"user\",\"content\":\"old\"}]" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "200.jsonl", .data = "{}\n" });
    try f.tmp.dir.writeFile(io, .{ .sub_path = "200.msgs.json", .data = "[{\"role\":\"user\",\"content\":\"keep\"}]" });

    const removed = pruneSessionsTo(io, arena, store, 1, 300);
    try std.testing.expectEqual(@as(usize, 1), removed);

    // 100.jsonl and its sibling 100.msgs.json are gone; 200.* remain.
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.statFile(io, "100.jsonl", .{}));
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.statFile(io, "100.msgs.json", .{}));
    _ = try f.tmp.dir.statFile(io, "200.jsonl", .{});
    _ = try f.tmp.dir.statFile(io, "200.msgs.json", .{});
}

test "saveConversation strips leading bracket and redacts embedded image data URIs" {
    var f = try StoreFixture.init(std.testing.allocator);
    defer f.deinit();
    const io = f.io();
    const arena = f.arena();
    const store = try f.path();

    var env = std.process.Environ.Map.init(arena);
    var session = openAt(io, arena, &env, store, "m", 1_760_000_000_000_000_000);
    defer close(io, &session);

    // Open-array conversation (starts with `[`) containing an image_url data URI.
    const open_msgs =
        "[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"check\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,iVBORw0KGgoAAAANSUhEUg==\"}}]}";
    saveConversation(io, arena, &session, open_msgs);

    const loaded = try loadConversation(io, arena, store, session.?.id);
    try std.testing.expect(std.mem.indexOf(u8, loaded.msgs, "data:image/png;base64,") == null);
    try std.testing.expect(std.mem.indexOf(u8, loaded.msgs, "[image omitted in saved session]") != null);

    // Must be valid JSON array on disk.
    const full = try arena.print("[{s}]", .{loaded.msgs});
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, full, .{});
    const parts = parsed.value.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqualStrings("text", parts[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("[image omitted in saved session]", parts[1].object.get("text").?.string);
}
