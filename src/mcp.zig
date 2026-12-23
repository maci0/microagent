//! MCP servers: tools the run reaches over a child process's stdin and stdout,
//! or over HTTP.
//!
//! A Model Context Protocol server speaks JSON-RPC 2.0. A local one is a child
//! process, one JSON object per line on its pipes; a remote one is a
//! streamable-HTTP endpoint, one POST per object, answered as a JSON body or as
//! an event stream. This connects to the ones a config file names, asks each for
//! its tool list, and exposes every tool to the provider under
//! `mcp__<server>__<tool>`. A call is a `tools/call` request; the text the
//! server returns is the tool result, exactly as a built-in's output is. The
//! two transports differ only in how a frame travels: ids, the handshake, the
//! tool table and the reading of a result are the same code.
//!
//! Where the servers come from is `config.zig`: one `[[mcp]]` table in the run's
//! TOML config, or one `[tools.<preset>]` switched on, read into an `Entry` per
//! server, so this module only speaks the protocol and never reads a config
//! file. A remote entry's key is looked up by `withKeys`, from the environment
//! as it came.
//!
//! A server that cannot be started or reached, or that fails the handshake, is
//! reported on stderr and skipped: one broken entry costs the run that entry,
//! not the run. The same is true of a tool whose name cannot be spelled in the
//! schema, and of a call that times out -- the answer is an error string the
//! model reads, which is how every other tool failure reaches it. What a remote
//! server sends is as untrusted as what a local one does, and passes through the
//! same readers and caps.
//!
//! A local server's own stderr is piped and drained by a thread that
//! writes it to this process's stderr through `chat.terminalSafe`: it is
//! where an MCP server writes its diagnostics, and a pipe nobody drains is
//! a server that blocks once it has logged a few kilobytes. Draining costs
//! the escaping every other untrusted byte this program prints gets; the
//! alternative was the one unescaped path to the operator's terminal.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const chat = @import("chat.zig");
const net = @import("net.zig");
const tool_mod = @import("tool.zig");

/// Every exposed tool name starts with this, so dispatch can tell a remote
/// name from a built-in one without consulting a table. The double underscore
/// is the separator because a server name and a tool name may each hold one,
/// while neither may hold the pair as a whole: a name is checked at connect
/// time for exactly that.
pub const tool_prefix = "mcp__";

/// Ceiling on one protocol line. A `tools/list` answer for a large server is
/// the biggest frame there is; past this the connection is not one this run
/// can follow, and the server is skipped rather than grown for.
const max_frame_bytes: usize = 4 * 1024 * 1024;

/// Matches std.json.Stringify's maximum depth. A byte cap alone permits
/// replies whose schemas, structured results or errors crash serialization.
const max_frame_depth: usize = 256;

/// The buffer a line is split out of is grown to hold the largest line a
/// server sends, and it keeps that capacity for the run. A `tools/list` answer
/// is the one line that is ever large, so the excess is handed back once the
/// line is out and the remainder is small.
const pending_keep_bytes: usize = 64 * 1024;

/// That buffer's own allocator, rather than the run arena: an arena cannot
/// hand memory back, so the ladder of buffers a megabyte line is read through
/// would stay in the run for its whole life. This one frees as it grows past
/// each step and when the line is out.
const pending_allocator = std.heap.page_allocator;
/// How long a server has to answer `initialize` and `tools/list`. A process
/// that starts and then says nothing is the ordinary way a server is broken,
/// and a run that waits on it forever is worse than one that skips it.
const handshake_timeout_ms: u64 = 20_000;
/// The preferred stdio revision. Shared tool operations also support
/// 2025-03-26, and stdio supports 2024-11-05 and 2025-11-25. HTTP stays on the
/// two revisions whose response streams do not require polling/resumption.
const protocol_version = "2025-06-18";
/// The revision spoken over HTTP, which is the one the public streamable-HTTP
/// servers are known to accept, and the one named in `MCP-Protocol-Version`
/// after `initialize`.
const http_protocol_version = "2025-03-26";
/// One read of a response body, and the transfer buffer the body reader is
/// given. Both are small because the body is consumed as it arrives.
const http_read_chunk_bytes: usize = 8 * 1024;
const http_transfer_bytes: usize = 4 * 1024;
/// The longest `Mcp-Session-Id` echoed back. A server's own is a UUID or a
/// JWT; past this it is not a value this run sends on every request.
const max_session_id_bytes: usize = 512;
/// The longest server or tool name this run spells into a tool name. The
/// complete prefixed name must also fit this limit at the provider.
const max_name_bytes: usize = 64;
/// The separator between the server half and the tool half of an exposed name,
/// so the bytes a name spends on the prefix and on the split.
const exposed_name_separator_bytes: usize = 2;
/// The longest server description kept. A description is what the model picks
/// a tool by, and every later turn pays for it.
const max_mcp_description_bytes: usize = 1024;
/// How many tools one server may put on the offer. The catalog byte cap
/// bounds a `tools/list` answer, and the schema cap bounds one entry, but
/// neither bounds the count: a server listing hundreds of tools at the
/// schema ceiling fills megabytes of every later request, while a model's
/// tool list that long is too long to choose from anyway. Past this, the
/// first tools stand and the rest are skipped, as an unspellable name is.
const max_tools_per_server: usize = 128;
/// The window one compressed answer is inflated through. A server is asked
/// for `gzip` and `deflate` on every request, so the window is a stack frame
/// rather than something off the call's arena: an allocation failure is the
/// one wrong answer to a frame the server did send, and the buffer is the one
/// size that decides it.
const decompress_window_bytes: usize = std.compress.flate.max_window_len;
/// The most bytes one tool's `inputSchema` contributes to the request. A
/// description is bounded because it is a sentence; a schema is whatever the
/// server chose to serialize, and a server that embeds a large `description`,
/// `examples` or `enum` in it wrote megabytes into the constant prefix of every
/// request this run makes, for the whole run. Past this the tool is advertised
/// with the empty object schema rather than the server's own, which is the
/// shape a tool with no schema already gets: the model sees a tool whose
/// arguments it has to infer, rather than a run billed for a schema nobody
/// reads.
const max_schema_bytes: usize = 16 * 1024;
/// What a schema past the ceiling above is replaced with, and the shape a tool
/// with no schema is already advertised under. The `description` is the model's
/// warning that the server's own schema is not here, so a tool it finds no
/// arguments for is one this run cut rather than one the server described
/// badly.
const omitted_schema_json =
    \\{"type":"object","description":"The MCP server sent a schema too large to send (over 16 KB), so the arguments are not described here. Ask the operator what this tool takes."}
;

/// One tool a server offers.
const Tool = struct {
    /// The server's own name for it, which is what a `tools/call` sends.
    name: []const u8,
    /// What the model calls: `mcp__<server>__<tool>`.
    exposed: []const u8,
    /// The server's description, or a line saying where the tool came from.
    description: []const u8,
    /// The tool's `inputSchema`, as JSON, or an empty object schema. Kept as
    /// the bytes the server sent rather than as a parsed value, because the
    /// schema is copied into the request whole and nothing here reads it.
    schema: []const u8,
};

/// A connected server, and what it offers.
pub const Server = struct {
    name: []const u8,
    /// Where every byte this server keeps is allocated: the run's, never a
    /// call's. The tool table, the session id and the note on a failure are
    /// read back on later turns, and a turn's arena is handed back at the top
    /// of the next one, so a field written from a turn arena is a pointer into
    /// memory the arena has already handed out again. Every other buffer here
    /// is a call's and dies with it.
    run_arena: std.mem.Allocator,
    transport: Transport,
    /// Serializes one request at a time per server. `request` is a
    /// read-modify-write over `next_id`, the stdio read-ahead buffer and the
    /// HTTP session state, and the lazy handshake is a check-then-act over
    /// `lazy`/`tools`: two calls on one server at once would hand the same
    /// id to two frames, interleave their reads, and publish a torn tool
    /// table. Held only for the round trip in `Servers.call`, never across
    /// `connect`'s parallel handshakes (each owns a distinct server), and
    /// uncancelable so a cancelled waiter cannot skip its turn half-way
    /// through that sequence.
    call_mutex: Io.Mutex = .init,
    /// Guards `tools` publication. `call_mutex` serializes writers among
    /// themselves and `shutdown`, but `resolve`/`toolCount`/`toolsJson`
    /// take no `io` mutex (they have no `io`), and a lazy handshake
    /// publishes a fresh table inside `call` while the dispatch thread
    /// may resolve another call or build the next request's schema on a
    /// second thread. A brief atomic spinlock: held only to swap or copy
    /// the slice header, never across a round trip. Readers copy the
    /// header under it, then walk the immutable published array.
    tools_lock: std.atomic.Value(bool) = .init(false),
    next_id: u64 = 1,
    tools: []const Tool,
    /// Pre-serialized `toolsJson` fragment for this server, built in
    /// `publishTools` and swapped atomically with `tools` under `tools_lock`
    /// so turns 2..N copy or reuse it without re-walking/re-escaping schemas.
    tools_json: ?[]const u8 = null,
    /// Reusable scratch arena for `Servers.call` (serialized by `call_mutex`),
    /// reset with a 64 KiB retain limit after each call to avoid per-call
    /// `mmap`/`munmap`.
    call_scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    /// Why the last request failed, when it did. Set and read by `request`
    /// and the caller that formats the error, which is why it is a field and
    /// not a returned union: a JSON-RPC error is a message, not a variant.
    last_error: []const u8 = "",
    /// A server that exited or timed out is not asked again. The first failure
    /// already cost the call its deadline; the second would cost another.
    dead: bool = false,
    /// A preset this run has not spoken to: its tools came from the table in
    /// this binary, so the first request carries them without a handshake, and
    /// the server is asked for its own list the first time one is called.
    lazy: bool = false,
    /// This build's version, kept for a handshake that happens after `connect`.
    client_version: []const u8 = "",
    /// Wire byte length of the last parsed JSON-RPC frame's `"result"` value
    /// (or the full frame when `"result"` is not a top-level container), used
    /// by `readTools` to bound catalog size without re-stringifying the DOM.
    last_result_bytes: usize = 0,

    /// How the server is reached. Both carry the same JSON-RPC frames, and
    /// everything above the transport (ids, the handshake, the tool table,
    /// reading a result) is shared.
    pub const Transport = union(enum) {
        stdio: Stdio,
        http: Http,
    };

    /// A child process, one JSON object per line on its pipes.
    pub const Stdio = struct {
        child: std.process.Child,
        /// The group the child leads, so the whole tree is signalled on the way
        /// out the way every other child this program spawns is.
        pgid: std.posix.pid_t,
        to_server: Io.File,
        from_server: Io.File,
        /// Bytes read ahead of the line being assembled: a server may write two
        /// frames between one read and the next, and dropping the second would
        /// desynchronize every request after it.
        pending: std.ArrayList(u8) = .empty,
        /// Read cursor into `pending.items`, advancing past consumed lines
        /// without shifting the tail on every line.
        pending_head: usize = 0,
        /// Set once `reap` has stopped the child and handed back the buffer
        /// above. A server is reaped by whichever comes first, the request that
        /// found it gone or the run's shutdown, and both can name the same
        /// server.
        reaped: bool = false,
        /// The thread draining this child's stderr pipe to our own stderr,
        /// escaped. Null until `spawnOne` starts it, and joined in `reap`
        /// after the child is killed, which is what closes the pipe and
        /// ends the drain.
        stderr_thread: ?std.Thread = null,
    };

    /// A streamable-HTTP endpoint: one POST per frame, the answer in the
    /// response body. The connection is the client's, pooled and shared with
    /// the provider path, so nothing here holds a socket between requests.
    pub const Http = struct {
        client: *std.http.Client,
        /// Borrows from the config entry's url, which lives as long as the run.
        uri: std.Uri,
        /// The header the key travels in and its whole value, both empty when
        /// the server needs no key.
        key_header: []const u8 = "",
        key_value: []const u8 = "",
        /// Every header the caller configured, including the credential one.
        /// ACP clients describe HTTP MCP servers as a list of headers rather
        /// than as one key, so the transport carries both shapes.
        headers: []const [2][]const u8 = &.{},
        /// The longest one request may take, from the first byte sent to the
        /// last one read.
        timeout_ms: u64,
        /// The `Mcp-Session-Id` the server assigned on `initialize`, sent back
        /// on every later request. Empty for a server that assigns none.
        session_id: []const u8 = "",
        /// Set once `initialize` is answered: from then on every request
        /// names the protocol revision in use.
        negotiated_version: ?[]const u8 = null,
    };

    /// Stops the child this server leads and hands back what it held, once.
    ///
    /// Idempotent, and it has to be. `shutdown` reaps every server the run
    /// connected, and a server that stopped answering is reaped the moment it
    /// stopped: a long run holds a dead server's process group, its slot in the
    /// interrupt table and a pipe nobody reads for every remaining turn, and
    /// the child itself keeps running until the run ends. A second reap would
    /// free `pending` twice, which a debug build traps on, and signal a pid the
    /// operating system has already handed to something else. So the flag is
    /// set first and the rest of the function reads what is left to do.
    fn reap(self: *Server, io: Io) void {
        const stdio = switch (self.transport) {
            .stdio => |*s| s,
            .http => return,
        };
        if (stdio.reaped) return;
        stdio.reaped = true;
        // The child is stopped next, and a call that started before this reap
        // may still be parked reading its stdout: mark the server dead first,
        // so when that call unwinds it reads a server that is gone rather
        // than one whose pipes `kill` is about to close under it. Every
        // other death site sets `dead` before retiring; `reap` reached from
        // `shutdown` on a live server is the one path that did not, and the
        // next `call` would then write a fresh frame to a killed child.
        self.dead = true;
        tool_mod.retireChildGroup(stdio.pgid);
        // Detach the stderr pipe before the kill: `Child.kill` cleanup closes
        // every non-null pipe handle it finds, this one included, while the
        // drain thread may be blocked reading that same descriptor. Closing
        // an fd under a blocked reader races reuse of the number. Detached,
        // the handle is this function's to close exactly once, after the
        // join; the child's death closes the pipe's write end, which is the
        // drain's end of stream. The drain owns and closes the handle itself
        // on every exit path, so nothing here closes it.
        stdio.child.stderr = null;
        net.killProcessGroup(stdio.pgid, .KILL);
        stdio.child.kill(io);
        if (stdio.stderr_thread) |thread| {
            thread.join();
            stdio.stderr_thread = null;
        }
        // The buffer is this allocator's, not the arena's, so it is handed
        // back here rather than with the run.
        stdio.pending.deinit(pending_allocator);
        stdio.pending_head = 0;
    }

    /// A server that is not answering any more stops holding its child
    /// process, its process-group slot and its read buffer. Called where a
    /// server is marked `dead`, so a run of many turns is not what pays for
    /// the process a dead server left behind.
    fn retireIfDead(self: *Server, io: Io) void {
        if (!self.dead) return;
        // No lock here, deliberately: every caller either holds `call_mutex`
        // already (`Servers.call`, and `request`/`post` reached from it --
        // the mutex is not recursive, so acquiring it here would deadlock
        // against itself) or owns the server outright (a `connect`
        // handshake task, one server per task, before the server is
        // published). The one caller that arrives with neither guarantee,
        // `shutdown`, takes `call_mutex` itself before reaping (see there).
        self.reap(io);
    }

    /// One JSON-RPC frame without its terminator: a request when `id` is set,
    /// a notification when it is not.
    fn writeFrame(w: *Io.Writer, id: ?u64, method: []const u8, params_json: []const u8) !void {
        try w.writeAll("{\"jsonrpc\":\"2.0\"");
        if (id) |n| try w.print(",\"id\":{d}", .{n});
        try w.writeAll(",\"method\":");
        try chat.writeJsonString(w, method);
        if (params_json.len != 0) {
            try w.writeAll(",\"params\":");
            try w.writeAll(params_json);
        }
        try w.writeAll("}");
    }

    /// Sends one frame. Over stdio that is the write; over HTTP it is the
    /// whole POST, so an id-less frame is a notification the server has
    /// accepted by the time this returns.
    fn send(self: *Server, io: Io, arena: std.mem.Allocator, id: ?u64, method: []const u8, params_json: []const u8, timeout: Io.Timeout) !void {
        switch (self.transport) {
            .stdio => |*stdio| {
                var jb = chat.JsonBuf.init(arena);
                const w = jb.writer();
                try writeFrame(w, id, method, params_json);
                try w.writeAll("\n");
                writeStdio(io, stdio.to_server, jb.items(), timeout) catch |err| {
                    self.last_error = @errorName(err);
                    self.dead = true; // A partial frame cannot be resumed by a later request.
                    return err;
                };
            },
            .http => |*http| _ = try self.post(io, arena, http, id, method, params_json, timeout),
        }
    }

    fn writeStdio(io: Io, file: Io.File, bytes: []const u8, timeout: Io.Timeout) !void {
        if (bytes.len == 0) return;
        if (timeout == .none) {
            try file.writeStreamingAll(io, bytes);
            return;
        }
        const deadline = timeout.toDeadline(io);
        if (deadline.toDurationFromNow(io)) |left| {
            if (left.raw.nanoseconds <= 0) return error.Timeout;
        }
        var offset: usize = 0;
        // Fast path on POSIX: if the pipe is immediately writable and the
        // payload fits within PIPE_BUF, write directly without spawning a
        // concurrent worker task via `net.withDeadline`.
        if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
            const pipe_buf: usize = if (builtin.os.tag == .linux) 4096 else 512;
            if (bytes.len <= pipe_buf) {
                var pfd = [1]std.posix.pollfd{.{
                    .fd = file.handle,
                    .events = std.posix.POLL.OUT,
                    .revents = 0,
                }};
                const ready = std.posix.system.poll(&pfd, 1, 0);
                if (std.posix.errno(ready) == .SUCCESS and ready == 1 and
                    (pfd[0].revents & std.posix.POLL.OUT) != 0 and
                    (pfd[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) == 0)
                {
                    while (true) {
                        const wrote = std.posix.system.write(file.handle, bytes.ptr, bytes.len);
                        switch (std.posix.errno(wrote)) {
                            .SUCCESS => {
                                offset = @intCast(wrote);
                                if (offset == bytes.len) return;
                                break;
                            },
                            .INTR => continue,
                            else => break,
                        }
                    }
                }
            }
        }
        try net.withDeadline(io, deadline, Io.File.writeStreamingAll, .{ file, io, bytes[offset..] });
    }

    /// Drains one stdio server's stderr pipe to this process's stderr,
    /// through the same escaping every other untrusted byte gets
    /// (`chat.terminalSafe`): control bytes, C1 controls and invisible
    /// format characters become dots, so a hostile or compromised server
    /// cannot repaint the operator's terminal or answer a terminal query.
    /// Reads until the pipe closes -- the child exits, or `reap` kills it --
    /// and a read error ends the drain the same way, because there is
    /// nothing left to forward. The scratch arena is this thread's own and
    /// is handed back when it ends. This thread owns the pipe handle and
    /// closes it on every exit path: `reap` joins before it hands the
    /// number back to the operating system, so no other thread ever reads
    /// a descriptor this one still holds, and a read interrupted by the
    /// io's cancelation (a batch or group cancel that reaches this thread)
    /// is retried rather than taken as end of stream, since the pipe is
    /// still open. Where the io cannot cancel a thread it did not spawn
    /// (`ConcurrencyUnavailable`), the read runs without a cancel point
    /// and the child's death remains the only way out, as before.
    fn drainStderr(io: Io, file: Io.File) void {
        defer file.close(io);
        var state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer state.deinit();
        const arena = state.allocator();
        var buf: [4096]u8 = undefined;
        var storage: [1]Io.Operation.Storage = undefined;
        while (true) {
            var batch: Io.Batch = .init(&storage);
            batch.addAt(0, .{ .file_read_streaming = .{ .file = file, .data = &.{&buf} } });
            batch.awaitConcurrent(io, .none) catch |err| switch (err) {
                error.ConcurrencyUnavailable => {
                    const n = file.readStreaming(io, &.{&buf}) catch |read_err| {
                        // The drain dying is said, not silent: a server whose
                        // diagnostics stop draining blocks on its full pipe
                        // and reads as a handshake or call timeout, so the
                        // verdict would blame the server's answers for the
                        // measuring tool's own death. The spawn failure in
                        // `spawnOne` already refuses the server for this; a
                        // mid-run read failure leaves the process running
                        // with nobody reading, which is the same block with
                        // no line naming it.
                        net.note(io, arena, "microagent: an MCP server's diagnostics could not be drained further ({s}); its stderr is no longer read and it may block on its own logging\n", .{@errorName(read_err)});
                        return;
                    };
                    if (n == 0) return;
                    net.writeErr(io, chat.terminalSafe(arena, buf[0..n]));
                    _ = state.reset(.retain_capacity);
                    continue;
                },
                error.Canceled => {
                    batch.cancel(io);
                    continue;
                },
                else => {
                    net.note(io, arena, "microagent: an MCP server's diagnostics could not be drained further ({s}); its stderr is no longer read and it may block on its own logging\n", .{@errorName(err)});
                    return;
                },
            };
            const completion = batch.next() orelse return;
            batch.cancel(io);
            const n = completion.result.file_read_streaming catch |read_err| {
                net.note(io, arena, "microagent: an MCP server's diagnostics could not be drained further ({s}); its stderr is no longer read and it may block on its own logging\n", .{@errorName(read_err)});
                return;
            };
            if (n == 0) return;
            net.writeErr(io, chat.terminalSafe(arena, buf[0..n]));
            _ = state.reset(.retain_capacity);
        }
    }

    /// The next line the server wrote, held across reads. `error.Timeout` from
    /// the deadline and `error.ServerGone` from its end of the pipe are the
    /// two ways this fails, and both leave the server marked dead by the
    /// caller's error path.
    fn readLine(stdio: *Stdio, io: Io, line_arena: std.mem.Allocator, deadline: Io.Timeout) ![]u8 {
        // Only the bytes appended since the last look can hold the newline, so
        // the scan resumes where it stopped. Restarting it at the front re-reads
        // the whole buffer once per chunk, which is quadratic in a line that
        // arrives in many chunks: a one megabyte `tools/list` answer is 128
        // reads, and the scans before this add up to about 66 megabytes of the
        // same bytes. `net.nextLineEnd` is the cursor the streaming reader and
        // the ranged read keep.
        var scanned: usize = 0;
        while (true) {
            const avail = stdio.pending.items[stdio.pending_head..];
            if (net.nextLineEnd(avail, &scanned)) |at| {
                if (at > max_frame_bytes) return error.FrameTooLong;
                const line = try line_arena.dupe(u8, avail[0..at]);
                stdio.pending_head += at + 1;
                const rest = stdio.pending.items.len - stdio.pending_head;
                if (rest == 0) {
                    stdio.pending.items.len = 0;
                    stdio.pending_head = 0;
                    if (stdio.pending.capacity > pending_keep_bytes)
                        stdio.pending.shrinkAndFree(pending_allocator, 0);
                } else if (stdio.pending.capacity > pending_keep_bytes and rest <= pending_keep_bytes) {
                    std.mem.copyForwards(u8, stdio.pending.items[0..rest], stdio.pending.items[stdio.pending_head..]);
                    stdio.pending.items.len = rest;
                    stdio.pending_head = 0;
                    stdio.pending.shrinkAndFree(pending_allocator, rest);
                }
                return line;
            }
            if (avail.len > max_frame_bytes) return error.FrameTooLong;
            if (stdio.pending_head > 0 and stdio.pending.capacity - stdio.pending.items.len < http_read_chunk_bytes) {
                const rest = stdio.pending.items.len - stdio.pending_head;
                if (rest > 0) std.mem.copyForwards(u8, stdio.pending.items[0..rest], stdio.pending.items[stdio.pending_head..]);
                stdio.pending.items.len = rest;
                stdio.pending_head = 0;
            }
            try stdio.pending.ensureUnusedCapacity(pending_allocator, http_read_chunk_bytes);
            var vec: [1][]u8 = .{stdio.pending.unusedCapacitySlice()};
            var storage: [1]Io.Operation.Storage = undefined;
            var batch: Io.Batch = .init(&storage);
            defer batch.cancel(io);
            batch.addAt(0, .{ .file_read_streaming = .{ .file = stdio.from_server, .data = &vec } });
            try batch.awaitConcurrent(io, deadline);
            while (batch.next()) |completion| {
                const n = completion.result.file_read_streaming catch |err| switch (err) {
                    // The pipe ending is how a server exits, not a fault.
                    error.EndOfStream => return error.ServerGone,
                    else => return err,
                };
                // A read may return zero bytes without ending the stream, so
                // the loop re-reads either way; a positive read advances tail
                // and the scan above runs again.
                if (n > 0) {
                    stdio.pending.items.len += n;
                }
            }
        }
    }

    /// One request and its answer, with the notifications and server requests
    /// in between skipped. The answer's line and parsed tree are allocated
    /// from `scratch`, which the caller may drop as soon as it has copied what
    /// it keeps: a `tools/list` answer is the largest document this program
    /// reads, and its parsed tree is several times the size of its text.
    /// `scratch` holds the request and the buffer the answer arrives in, both
    /// dead once the answer is parsed. The note about a failure outlives the
    /// call, so it is written from `self.run_arena` and not from here.
    fn request(
        self: *Server,
        io: Io,
        scratch: std.mem.Allocator,
        method: []const u8,
        params_json: []const u8,
        timeout: Io.Timeout,
    ) !std.json.Value {
        defer self.retireIfDead(io);
        // Ids start at 1 and climb; 0 is never assigned, so a frame carrying
        // id 0 cannot be mistaken for an answer. At the u64 ceiling the next
        // increment would trap in a checked build or wrap to 0 in a fast one
        // and collide with that never-assigned id, so the server is dead
        // instead: honest exhaustion, not a reused id.
        if (self.next_id == 0 or self.next_id == std.math.maxInt(u64)) {
            self.last_error = "request id exhausted";
            self.dead = true;
            return error.IdExhausted;
        }
        const id = self.next_id;
        self.next_id += 1;
        switch (self.transport) {
            .http => |*http| return (try self.post(io, scratch, http, id, method, params_json, timeout)).?,
            .stdio => {},
        }
        const deadline = timeout.toDeadline(io);
        try self.send(io, scratch, id, method, params_json, deadline);
        var received: usize = 0;
        while (true) {
            const line = readLine(&self.transport.stdio, io, scratch, deadline) catch |err| {
                self.last_error = @errorName(err);
                self.dead = true;
                // A server that stopped answering is not asked again, and its
                // child process is not left running for the turns that are.
                // Only the stdio transport holds one: a remote server has no
                // child to stop, and the flag it set is all that it has.
                self.retireIfDead(io);
                return err;
            };
            // Notifications and unrelated replies consume the same response
            // allowance as the answer, matching the HTTP transport's cap.
            received +|= line.len;
            if (received > max_frame_bytes) {
                self.last_error = @errorName(error.ResponseTooLarge);
                self.dead = true;
                return error.ResponseTooLarge;
            }
            if (try self.answerFor(scratch, line, id)) |result| return result;
        }
    }

    /// What one frame says about request `id`: its result, or null when the
    /// frame is anything else (a notification, a server request, another id,
    /// bytes that are not JSON). `error.ServerRefused`, with `last_error` set,
    /// when it is the server's error answer.
    fn answerFor(self: *Server, scratch: std.mem.Allocator, frame: []const u8, id: u64) !?std.json.Value {
        const value = self.parseFrame(scratch, frame) catch |err| {
            if (err == error.FrameTooDeep) return err;
            self.last_error = try self.run_arena.print("not JSON ({s})", .{@errorName(err)});
            return null;
        };
        return self.answerIn(value, id);
    }

    /// Whether a frame nests `{}` or `[]` deeper than `max_frame_depth`, read
    /// from its own bytes.
    ///
    /// The walk tracks whether it is inside a string, because a brace in one
    /// opens nothing: only a structural byte raises the depth. That is the
    /// depth itself for every frame the parse accepts, not a bound on it, so a
    /// frame the walk clears is parsed once and nothing else. The walk is a
    /// byte loop, while `refuseDeepFrame` below tokenizes the whole frame: a
    /// `tools/list` answer with a few hundred objects in it is past the ceiling
    /// on its byte count, so counting bytes sent every ordinary answer to the
    /// tokenizer and then to the parse, two walks of the same frame.
    ///
    /// An unterminated string is the one case where this reads a shallower
    /// frame than a JSON parser would, and it is a frame no parser accepts: it
    /// reports the syntax error rather than recursing, and every container the
    /// parse opened before that point is outside a string here and counted.
    const FrameScan = struct {
        exceeds_depth: bool,
        result_bytes: usize,
    };

    fn exceedsFrameDepth(frame: []const u8) bool {
        return scanFrame(frame).exceeds_depth;
    }

    fn scanFrame(frame: []const u8) FrameScan {
        var depth: usize = 0;
        var at: usize = 0;
        var expect_result_val = false;
        var result_start: ?usize = null;
        var result_bytes: usize = 0;
        while (at < frame.len) {
            const c = frame[at];
            at += 1;
            switch (c) {
                '"' => {
                    expect_result_val = false;
                    const str_start = at;
                    var str_end: usize = frame.len;
                    // Inside a string only a backslash or the closing quote
                    // can change the read, so the next such byte is found as
                    // one span rather than tested byte by byte: a long
                    // `tools/list` string cost one iteration per ordinary
                    // byte to learn it held no quote. A backslash skips the
                    // byte after it, which cannot close the string.
                    while (at < frame.len) {
                        const next = std.mem.indexOfAny(u8, frame[at..], "\"\\") orelse {
                            at = frame.len;
                            break;
                        };
                        const sc = frame[at + next];
                        at += next + 1;
                        if (sc == '\\') {
                            at += 1;
                        } else {
                            str_end = at - 1;
                            break;
                        }
                    }
                    if (depth == 1 and result_start == null and result_bytes == 0 and std.mem.eql(u8, frame[str_start..str_end], "result")) {
                        var peek = at;
                        while (peek < frame.len and (frame[peek] == ' ' or frame[peek] == '\t' or frame[peek] == '\r' or frame[peek] == '\n')) : (peek += 1) {}
                        if (peek < frame.len and frame[peek] == ':') {
                            at = peek + 1;
                            expect_result_val = true;
                        }
                    }
                },
                '{', '[' => {
                    if (expect_result_val and depth == 1) {
                        result_start = at - 1;
                        expect_result_val = false;
                    }
                    depth += 1;
                    if (depth > max_frame_depth) return .{ .exceeds_depth = true, .result_bytes = 0 };
                },
                '}', ']' => {
                    depth -|= 1;
                    if (result_start) |rs| {
                        if (depth == 1) {
                            result_bytes = at - rs;
                            result_start = null;
                        }
                    }
                },
                ' ', '\t', '\r', '\n' => {},
                else => {
                    if (expect_result_val and depth == 1) expect_result_val = false;
                },
            }
        }
        return .{ .exceeds_depth = false, .result_bytes = result_bytes };
    }

    /// Reads a frame, refusing one nested past `max_frame_depth`.
    ///
    /// The bound is what a run hands `std.json.Stringify` later, so a reply the
    /// parser accepts but the serializer recurses through is a crash rather than
    /// a skipped server. It is checked before the parse rather than by the parse,
    /// because the parse has no depth limit of its own to consult: the two used
    /// to be two passes over every frame, the counting one with a `Scanner`
    /// whose `stackHeight` is a bit length, and the second pass cost as much as
    /// the first. A frame within the bound is parsed once. A frame that is not
    /// -- a hostile or broken server, and no ordinary answer -- is still walked,
    /// so the refusal is unchanged and still lands before the parse that would
    /// have recursed.
    fn parseFrame(self: *Server, scratch: std.mem.Allocator, frame_in: []const u8) !std.json.Value {
        // A server that writes its frames through a BOM-emitting writer puts
        // the mark ahead of the first reply only, and the JSON parser refuses
        // it there, so the connection died on a healthy server's first answer.
        const frame = chat.stripBom(frame_in);
        const scan = scanFrame(frame);
        if (scan.exceeds_depth) return self.refuseDeepFrame(frame, scratch);
        self.last_result_bytes = if (scan.result_bytes != 0) scan.result_bytes else frame.len;
        return std.json.parseFromSliceLeaky(std.json.Value, scratch, frame, .{});
    }

    /// The depth walk, for the frames the byte walk above read as too deep. A
    /// frame that is not JSON at all is left to the parse to report, which is
    /// what says so; a frame that is JSON and too deep is refused here.
    fn refuseDeepFrame(self: *Server, frame: []const u8, scratch: std.mem.Allocator) !std.json.Value {
        var scanner = std.json.Scanner.initCompleteInput(scratch, frame);
        defer scanner.deinit();
        while (try scanner.next() != .end_of_document) {
            if (scanner.stackHeight() > max_frame_depth) {
                self.last_error = "JSON frame nesting exceeds 256 levels";
                self.dead = true;
                return error.FrameTooDeep;
            }
        }
        self.last_result_bytes = frame.len;
        return std.json.parseFromSliceLeaky(std.json.Value, scratch, frame, .{});
    }

    fn answerIn(self: *Server, value: std.json.Value, id: u64) !?std.json.Value {
        const object = switch (value) {
            .object => |o| o,
            else => return null,
        };
        const answer = object.get("id") orelse return null;
        // A float id (1.0, 1e2) never matches: JSON-RPC ids we send are
        // integers, and accepting a float would route through f64, which
        // cannot represent ids past 2^53 exactly and would silently alias
        // distinct ids onto one answer. An integer past i64's largest
        // parses as `.number_string` -- the exact digits we sent, kept as
        // text -- so those digits are read back as the integer they spell
        // rather than refused: a server echoing our own id past that
        // bound answered this request, and refusing it would wait out
        // the deadline on an answer already in hand. Digits past u64's
        // largest fail the read and match nothing, as a float does.
        const answer_id: u64 = switch (answer) {
            .integer => |n| std.math.cast(u64, n) orelse return null,
            .number_string => |digits| std.fmt.parseInt(u64, digits, 10) catch return null,
            else => return null,
        };
        if (answer_id != id) return null;
        if (object.get("error")) |err_value| {
            self.last_error = try describeError(self.run_arena, err_value);
            return error.ServerRefused;
        }
        return object.get("result") orelse {
            self.last_error = "response carried no result";
            return error.ServerRefused;
        };
    }

    /// One POST, raced against the clock, with the failure recorded the way the
    /// stdio path records it: `last_error` says why, and a server that ran out
    /// the clock is dead.
    ///
    /// The timeout is the smaller of the server's own and the caller's. The
    /// clock winning cancels the exchange, which is what interrupts a read
    /// blocked on a server that went quiet, and a connect or a TLS handshake
    /// that never finishes: `std.http` takes no deadline of its own.
    fn post(
        self: *Server,
        io: Io,
        scratch: std.mem.Allocator,
        http: *Http,
        id: ?u64,
        method: []const u8,
        params_json: []const u8,
        timeout: Io.Timeout,
    ) !?std.json.Value {
        var timeout_ms = http.timeout_ms;
        if (timeout.toDurationFromNow(io)) |left| {
            // Saturating, like `Budget.remainingMs`: a caller clock past
            // every `u64` millisecond (a deadline centuries out, carried in
            // `i96` nanoseconds) is no wait at all, and reading it as zero
            // would answer `error.Timeout` for a call that had almost its
            // whole window left. A left that is already spent is negative
            // and clamps to zero here, which is the expiry the check below
            // reads; only the overflow end saturates.
            const left_ns = @divTrunc(left.raw.nanoseconds, std.time.ns_per_ms);
            // Round a positive remainder up: truncating 999_999ns to 0ms
            // would read a live deadline as expired and refuse to send at
            // all. One extra millisecond at most is the race's own clock.
            // The sign is tested on the nanoseconds, not on the quotient:
            // a deadline under a millisecond in the past truncates to a
            // zero quotient with a negative remainder, and rounding that
            // up read a spent deadline as one millisecond of life left,
            // sending a call the caller had already timed out.
            const left_ms: u64 = if (left.raw.nanoseconds <= 0) 0 else blk: {
                const ms = std.math.cast(u64, left_ns) orelse std.math.maxInt(u64);
                const has_sub_ms = @rem(left.raw.nanoseconds, std.time.ns_per_ms) != 0;
                break :blk if (has_sub_ms) ms +| 1 else ms;
            };
            timeout_ms = @min(timeout_ms, left_ms);
            // A caller clock already spent resolves to a whole zero, which
            // `race` reads as an expiry. Nothing has been sent, so
            // the server has not gone quiet: answering `error.Timeout` here
            // keeps the caller's own deadline from marking a server that
            // answered every other call dead for the rest of the run.
            if (timeout_ms == 0) {
                self.last_error = @errorName(error.Timeout);
                return error.Timeout;
            }
        }
        return self.race(io, scratch, http, id, method, params_json, timeout_ms) catch |err| {
            switch (err) {
                // These two say why themselves.
                error.ServerRefused, error.HttpStatus => {},
                else => self.last_error = @errorName(err),
            }
            // A server that did not answer in time is not asked again, as a
            // stdio one that went quiet is not. Neither keeps its process
            // group for the rest of the run once it is known to be gone.
            if (err == error.Timeout) {
                self.dead = true;
                self.retireIfDead(io);
            }
            return err;
        };
    }

    fn race(
        self: *Server,
        io: Io,
        scratch: std.mem.Allocator,
        http: *Http,
        id: ?u64,
        method: []const u8,
        params_json: []const u8,
        timeout_ms: u64,
    ) !?std.json.Value {
        if (timeout_ms == 0) return error.Timeout;
        return net.withDeadline(io, net.durationMs(timeout_ms), exchange, .{ self, scratch, http, id, method, params_json });
    }

    /// One POST. A request (`id` set) returns its answer, read from a JSON
    /// body or from an event stream; a notification returns null once the
    /// server has accepted it. Everything the answer is built from is in
    /// `scratch`; what is kept (the session id, the note on a failure) is
    /// written from `self.run_arena`, because it is read on a later turn.
    /// It has no deadline of its own: `post` cancels it.
    fn exchange(
        self: *Server,
        scratch: std.mem.Allocator,
        http: *Http,
        id: ?u64,
        method: []const u8,
        params_json: []const u8,
    ) !?std.json.Value {
        var jb = chat.JsonBuf.init(scratch);
        try writeFrame(jb.writer(), id, method, params_json);
        const body = jb.items();

        // The header list dies with the request. `run_arena` is the run's
        // allocator and an arena, so a list grown there on every call keeps
        // its storage until the run ends: one request's headers a request,
        // for every server this run talks to.
        var extra: std.ArrayList(std.http.Header) = .empty;
        defer extra.deinit(scratch);
        // One reservation for the list instead of its growth ladder: every
        // header it can hold is named here -- the two constants, the three
        // conditional ones, and the configured list (a configured duplicate
        // of the key header is skipped below, so this can only over-reserve
        // by that count). On the caller's arena each abandoned rung would
        // otherwise stay held until the arena is handed back.
        try extra.ensureTotalCapacity(scratch, 2 + @as(usize, @intFromBool(http.negotiated_version != null)) + @as(usize, @intFromBool(http.session_id.len != 0)) + @as(usize, @intFromBool(http.key_value.len != 0)) + http.headers.len);
        try extra.append(scratch, .{ .name = "content-type", .value = "application/json" });
        try extra.append(scratch, .{ .name = "accept", .value = "application/json, text/event-stream" });
        if (http.negotiated_version) |selected| {
            try extra.append(scratch, .{ .name = "mcp-protocol-version", .value = selected });
        }
        if (http.session_id.len != 0) {
            try extra.append(scratch, .{ .name = "mcp-session-id", .value = http.session_id });
        }
        // Not a `privileged` header: this client never writes those. Nothing
        // is redirected, so the key goes to the one host the entry names.
        if (http.key_value.len != 0) {
            try extra.append(scratch, .{ .name = http.key_header, .value = http.key_value });
        }
        // Directly configured headers. The key pair above is already in this
        // list when the caller described it that way; a client that sends an
        // Authorization header through `headers` must not have it sent twice.
        // Whether a key rides in a header is fixed for every header here, so
        // testing it once keeps the per-header loop to the name compare alone.
        const has_key = http.key_value.len != 0;
        for (http.headers) |header| {
            if (has_key and std.ascii.eqlIgnoreCase(header[0], http.key_header)) continue;
            try extra.append(scratch, .{ .name = header[0], .value = header[1] });
        }

        var req = try http.client.request(.POST, http.uri, .{
            // A redirect is an error rather than a second request: this
            // request may carry a key, and the answer to it is not a page.
            .redirect_behavior = .unhandled,
            .headers = .{ .user_agent = .{ .override = net.user_agent } },
            .extra_headers = extra.items,
        });
        defer req.deinit();
        const connection = req.connection.?;

        try req.sendBodyComplete(body);
        var no_redirect: [0]u8 = .{};
        var response = try req.receiveHead(&no_redirect);

        var transfer: [http_transfer_bytes]u8 = undefined;
        const status = response.head.status;
        // Only the refusing classes are refusals. A `202` to a request is the
        // transport saying it has accepted the request and will answer it out
        // of band, and the answer is the frame in the body like any other, so
        // treating it as a fault refuses a call the server did answer. A `1xx`
        // is answered by the client itself and never reaches here.
        if (status.class() != .success) {
            if (response.head.content_encoding == .identity) {
                try self.noteRefusal(scratch, response.reader(&transfer), status);
            } else {
                try self.noteRefusalDecompressing(scratch, &response, &transfer, status);
            }
            connection.closing = true;
            return error.HttpStatus;
        }
        if (http.session_id.len == 0) http.session_id = try sessionId(self.run_arena, response.head);
        const content_type = response.head.content_type orelse "";
        const is_sse = std.ascii.startsWithIgnoreCase(content_type, "text/event-stream");
        const is_json = std.ascii.startsWithIgnoreCase(content_type, "application/json");

        const want = id orelse {
            // A notification's answer is an empty 202. Anything else may be a
            // stream nobody reads, which would be drained on the way out.
            if (status != .accepted) connection.closing = true;
            return null;
        };
        if (!is_sse and !is_json) {
            // The body is still on the wire, and a connection handed back to
            // the client with bytes unread behind it hands the next request
            // this body as its response head.
            connection.closing = true;
            return error.UnexpectedContentType;
        }

        // Bypass the decompressing reader when the response is uncompressed
        // (`.identity`); otherwise inflate in a cold helper so the 64 KiB
        // window is never allocated on the `.identity` fast path's stack.
        var stopped_early = false;
        defer connection.closing = connection.closing or stopped_early;
        if (response.head.content_encoding == .identity) {
            return try self.readAnswer(scratch, response.reader(&transfer), is_sse, want, &stopped_early);
        }
        return try self.readAnswerDecompressing(scratch, &response, &transfer, is_sse, want, &stopped_early);
    }

    noinline fn noteRefusalDecompressing(
        self: *Server,
        scratch: std.mem.Allocator,
        response: *std.http.Client.Response,
        transfer: []u8,
        status: std.http.Status,
    ) !void {
        @branchHint(.cold);
        var decompress: std.http.Decompress = undefined;
        var decompress_buffer: [decompress_window_bytes]u8 = undefined;
        try self.noteRefusal(scratch, response.readerDecompressing(transfer, &decompress, &decompress_buffer), status);
    }

    noinline fn readAnswerDecompressing(
        self: *Server,
        scratch: std.mem.Allocator,
        response: *std.http.Client.Response,
        transfer: []u8,
        is_sse: bool,
        want: u64,
        stopped_early: *bool,
    ) !std.json.Value {
        @branchHint(.cold);
        var decompress: std.http.Decompress = undefined;
        var decompress_buffer: [decompress_window_bytes]u8 = undefined;
        return try self.readAnswer(scratch, response.readerDecompressing(transfer, &decompress, &decompress_buffer), is_sse, want, stopped_early);
    }

    /// Reads the response body until `id` is answered, as a whole JSON value
    /// or event by event. A body past the frame ceiling is an error rather
    /// than a cut, because a cut result is half a JSON document.
    fn readAnswer(
        self: *Server,
        scratch: std.mem.Allocator,
        reader: *Io.Reader,
        is_sse: bool,
        id: u64,
        stopped_early: *bool,
    ) !std.json.Value {
        // Both buffers are grown from `scratch`, which for a remote call is
        // the run's arena. An arena never hands back what it grew, so a list
        // that is not freed keeps its storage until the run ends: one
        // response body a request, for every server this run talks to.
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(scratch);
        var event: std.ArrayList(u8) = .empty;
        defer event.deinit(scratch);
        var data_seen = false;
        var scanned: usize = 0;
        var total: usize = 0;
        // Every way out of this function that is not the answer leaves the
        // body part-read, and the caller's `closing` flag only carries the
        // stream that ended early on purpose. An error is the other way to
        // stop mid-body, so it counts the same way.
        errdefer stopped_early.* = true;
        while (true) {
            try pending.ensureUnusedCapacity(scratch, http_read_chunk_bytes);
            var vec: [1][]u8 = .{pending.unusedCapacitySlice()};
            const n = reader.readVec(&vec) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return error.ReadFailed,
            };
            pending.items.len += n;
            total +|= n;
            if (total > max_frame_bytes) return error.ResponseTooLarge;
            if (!is_sse) continue;

            var start: usize = 0;
            while (net.nextLineEnd(pending.items, &scanned)) |at| {
                const line = std.mem.trimEnd(u8, pending.items[start..at], "\r");
                start = at + 1;
                if (try self.sseLine(scratch, &event, &data_seen, line, id)) |result| {
                    // The stream may stay open past its answer, and the rest of
                    // it is not read, so the connection is not reused.
                    stopped_early.* = true;
                    return result;
                }
            }
            net.dropPending(&pending, &scanned, start);
        }
        if (!is_sse) {
            const value = self.parseFrame(scratch, pending.items) catch |err| {
                if (err == error.FrameTooDeep) return err;
                self.last_error = try self.run_arena.print("not JSON ({s})", .{@errorName(err)});
                return error.ServerRefused;
            };
            switch (value) {
                // A batch answers a request with an array of frames.
                .array => |frames| for (frames.items) |frame| {
                    if (try self.answerIn(frame, id)) |result| return result;
                },
                else => if (try self.answerIn(value, id)) |result| return result,
            }
            return error.StreamEndedWithoutAnswer;
        }
        // A last line with no newline, and a last event with no blank line
        // after it, are still what the server said.
        const tail = std.mem.trimEnd(u8, pending.items, "\r");
        if (tail.len != 0) if (try self.sseLine(scratch, &event, &data_seen, tail, id)) |result| return result;
        if (try self.sseLine(scratch, &event, &data_seen, "", id)) |result| return result;
        return error.StreamEndedWithoutAnswer;
    }

    /// One line of an event stream. `data` lines are joined into the event,
    /// which ends at a blank line; comments and the other fields are not
    /// needed. Returns the result when the finished event answers `id`.
    fn sseLine(self: *Server, scratch: std.mem.Allocator, event: *std.ArrayList(u8), seen: *bool, line: []const u8, id: u64) !?std.json.Value {
        if (line.len != 0) {
            const data = std.mem.cutPrefix(u8, line, "data:") orelse return null;
            // Whether a `data:` line has been seen, not whether the event holds
            // bytes: an empty `data:` is a line of the event, and joining the
            // next one to it without the separator would drop the line break
            // the event says sits there.
            if (seen.*) try event.append(scratch, '\n');
            seen.* = true;
            try event.appendSlice(scratch, std.mem.trimStart(u8, data, " "));
            return null;
        }
        if (!seen.*) return null;
        defer {
            event.clearRetainingCapacity();
            seen.* = false;
        }
        return self.answerFor(scratch, event.items, id);
    }

    /// Why a refusing status happened, written to `last_error` the way a
    /// `200` carrying an error frame is: the server's own JSON-RPC `error`
    /// says why, and a bare "HTTP 400" throws that away and leaves the model
    /// with nothing it can act on but a number. A server that answers a refusal
    /// with an HTML error page, or with no body at all, has said no such thing,
    /// so the status stands alone for it. The status is kept on the end either
    /// way, because it is the part this client knows and the server's own code
    /// is the part it cannot check.
    ///
    /// The body is read once and held to the frame ceiling a whole answer is
    /// held to, and the connection is closed by the caller either way, so an
    /// error page larger than any answer this client would have read is
    /// refused rather than walked. A body that will not parse is not the
    /// server's reason either way, so it falls back with everything else.
    fn noteRefusal(self: *Server, scratch: std.mem.Allocator, reader: *Io.Reader, status: std.http.Status) !void {
        const prefix = try self.run_arena.print("HTTP {d}", .{@backingInt(status)});
        const body = reader.allocRemaining(scratch, .limited(max_frame_bytes)) catch {
            self.last_error = prefix;
            return;
        };
        const value = self.parseFrame(scratch, body) catch {
            self.last_error = prefix;
            return;
        };
        const object = switch (value) {
            .object => |o| o,
            else => {
                self.last_error = prefix;
                return;
            },
        };
        const err_value = object.get("error") orelse {
            self.last_error = prefix;
            return;
        };
        self.last_error = try self.run_arena.print("{s} ({s})", .{ try describeError(self.run_arena, err_value), prefix });
    }
};

/// The `Mcp-Session-Id` a response carries, copied out of the head, or empty.
/// The value goes back out as a header, so anything but visible ASCII is
/// dropped rather than echoed.
fn sessionId(arena: std.mem.Allocator, head: std.http.Client.Response.Head) ![]const u8 {
    var headers = head.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) continue;
        if (header.value.len == 0 or header.value.len > max_session_id_bytes) return "";
        for (header.value) |c| if (c < 0x21 or c > 0x7e) return "";
        return arena.dupe(u8, header.value);
    }
    return "";
}

// A response head a server can send, and the shapes of a session id that would
// be refused rather than carried. `std.testing.fuzz` runs this corpus through
// the harness on every `zig build test`, and through the fuzzer's mutations
// when the test binary is built in fuzz mode. A header the transport accepted,
// one spelled in either case, an id of every length the bound decides, an id
// carrying a byte no header value may hold (a NUL, a CR, an LF, a tab, a DEL
// and a byte above the visible range), a folding continuation, a duplicate, and
// heads that are not heads at all.
const session_id_corpus = [_][]const u8{
    "HTTP/1.1 200 OK\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: sess-7f3a\r\n\r\n",
    "HTTP/1.1 200 OK\r\nmcp-session-id: sess-7f3a\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMCP-SESSION-ID: sess\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: \r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id:\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: a\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: !\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: sess\r\nMcp-Session-Id: other\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: sess\r\nContent-Type: application/json\r\n\r\n",
    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nMcp-Session-Id: sess\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: sess\tvalue\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: sess\x00\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: ses\rs\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: ses\ns\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: ses\x7fs\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: ses\xffs\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: ses\u{80}s\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: ses\u{e9}s\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id:  \r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: sess \r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: sess-7f3a\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: sess-7f3a",
    "HTTP/1.1 200\r\nMcp-Session-Id: sess\r\n\r\n",
    "HTTP/1.1 200 OK\nMcp-Session-Id: sess\n\n",
    "garbage",
    "",
    "\r\n\r\n",
    "HTTP/1.1 200 OK\r\nMcp-Session-Id: sess\r\n folded\r\n\r\n",
    "HTTP/1.1 200 OK\r\nOther: x\r\n\r\n",
};

test "a fuzzed response head carries a session id that is safe to send back" {
    try std.testing.fuzz({}, fuzzSessionId, .{ .corpus = &session_id_corpus });
}

fn fuzzSessionId(_: void, smith: *std.testing.Smith) !void {
    var scratch: [4 * 1024]u8 = undefined;
    const raw: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // A head the transport refuses carries no header this client can read, so
    // there is nothing to copy out of it and the run proceeds without a session
    // rather than reading a head that was never a head.
    const head = std.http.Client.Response.Head.parse(raw) catch return;
    const id = try sessionId(arena, head);
    if (id.len == 0) return;

    // The id goes back out as a header value on the next request, so every byte
    // of it has to be one a header value may hold: a value carrying a CR or an
    // LF ends the header it rides in, and a NUL or a byte above the visible
    // range is not a header value at all.
    for (id) |c| {
        if (c < 0x21 or c > 0x7e) {
            std.debug.print("\nsession_id: '{s}' carries the byte {x}\n", .{ raw, c });
            return error.TestUnexpectedResult;
        }
    }
    // It is the head's own bytes rather than a span of the read buffer, which
    // the next response overwrites while the run still holds the id.
    try std.testing.expect(std.mem.indexOf(u8, raw, id) != null);
    // And the same head read twice says the same thing: nothing here holds
    // state across calls, and the fuzzer would find it if it did.
    try std.testing.expectEqualStrings(id, try sessionId(arena, head));
}

/// The tool `exposed` names on this server, or null. A lazy preset's table is
/// replaced by the server's own answer at its first call, so the tool the model
/// named is looked up again there rather than trusted from the table it was
/// advertised out of.
/// The published tool table, copied under `tools_lock`. The array it
/// names is never mutated after publication (a lazy handshake builds a
/// fresh one), so callers walk it lock-free once they hold the header.
fn lockTools(server: *Server) void {
    // Brief spinlock for the header swap/copy only: no allocation, no
    // callout, so the holder always releases promptly. `std.Thread` in
    // this Zig has no Mutex and these readers have no `io` for
    // `Io.Mutex`, hence the atomic.
    var spins: u32 = 0;
    while (server.tools_lock.cmpxchgWeak(false, true, .acquire, .monotonic)) |_| {
        if (spins < 64) {
            spins += 1;
            std.atomic.spinLoopHint();
        } else {
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
    }
}

fn unlockTools(server: *Server) void {
    server.tools_lock.store(false, .release);
}

fn publishedTools(server: *Server) []const Tool {
    lockTools(server);
    defer unlockTools(server);
    return server.tools;
}

const ToolsSnapshot = struct {
    tools: []const Tool,
    tools_json: ?[]const u8,
};

fn publishedToolsSnapshot(server: *Server) ToolsSnapshot {
    lockTools(server);
    defer unlockTools(server);
    return .{ .tools = server.tools, .tools_json = server.tools_json };
}

fn writeToolsEntries(w: *std.Io.Writer, tools: []const Tool, first: *bool) !void {
    for (tools) |tool| {
        if (!first.*) try w.writeByte(',');
        first.* = false;
        try w.writeAll("{\"type\":\"function\",\"function\":{\"name\":\"");
        // `exposed` is built only from `validName`-held halves (the server's
        // and the tool's) behind `tool_prefix`: no byte of it needs a JSON
        // escape, so quoting it directly is byte for byte what
        // `writeJsonString` emits.
        try w.writeAll(tool.exposed);
        try w.writeAll("\",\"description\":");
        try chat.writeJsonString(w, tool.description);
        try w.writeAll(",\"parameters\":");
        try w.writeAll(tool.schema);
        try w.writeAll("}}");
    }
}

fn serializeServerTools(arena: std.mem.Allocator, tools: []const Tool) ![]const u8 {
    if (tools.len == 0) return "";
    var size: usize = 0;
    for (tools) |tool| {
        size += tool.exposed.len + tool.description.len + tool.schema.len + Servers.mcp_tool_entry_bytes;
    }
    var buf: std.ArrayList(u8) = .empty;
    try buf.ensureTotalCapacity(arena, size);
    var aw = std.Io.Writer.Allocating.fromArrayList(arena, &buf);
    var first = true;
    try writeToolsEntries(&aw.writer, tools, &first);
    buf = aw.toArrayList();
    return buf.items;
}

/// Publishes a built table atomically under `tools_lock`: a concurrent
/// `resolve`/`toolsJson` sees the whole old table or the whole new one,
/// never a torn slice header. Pre-serializes the server's `toolsJson`
/// fragment into `server.run_arena` so later turns avoid re-walking and
/// re-escaping schemas.
fn publishTools(server: *Server, tools: []const Tool) void {
    const cached: ?[]const u8 = serializeServerTools(server.run_arena, tools) catch null;
    lockTools(server);
    defer unlockTools(server);
    server.tools = tools;
    server.tools_json = cached;
}

fn findTool(server: *Server, exposed: []const u8) ?*const Tool {
    for (publishedTools(server)) |*tool| {
        if (std.mem.eql(u8, tool.exposed, exposed)) return tool;
    }
    return null;
}

/// The servers one run connected to, in config order.
pub const Servers = struct {
    items: []Server = &.{},

    /// The server and tool an exposed name resolves to, or null. Resolved by
    /// prefix rather than by a table, because the name the model sends and
    /// the name the schema advertised are built from the same three parts.
    pub const Call = struct { server: *Server, tool: *const Tool };

    pub fn resolve(self: *Servers, exposed: []const u8) ?Call {
        // The name between the prefix and the first `__` is the server's:
        // neither half may spell that pair (`validName`), so the split is
        // unambiguous and the search need not compare every tool of every
        // server. A name without the prefix, or without a second separator,
        // names no server and resolves to null as the full scan did.
        if (!std.mem.startsWith(u8, exposed, tool_prefix)) return null;
        const rest = exposed[tool_prefix.len..];
        const at = std.mem.indexOf(u8, rest, "__") orelse return null;
        const server_name = rest[0..at];
        for (self.items) |*server| {
            if (!std.mem.eql(u8, server.name, server_name)) continue;
            for (publishedTools(server)) |*tool| {
                if (std.mem.eql(u8, tool.exposed, exposed)) return .{ .server = server, .tool = tool };
            }
            // The named server does not offer it; scanning the other
            // servers cannot find this exposed name under another server's
            // half, so the answer is null here rather than after the rest.
            return null;
        }
        return null;
    }

    /// How many tools the servers offer, which is what the schema adds.
    pub fn toolCount(self: Servers) usize {
        var n: usize = 0;
        for (self.items) |*server| n += publishedTools(server).len;
        return n;
    }

    /// The schema entries for every remote tool, comma-separated and without
    /// the surrounding brackets, ready to append to the built-in entries.
    /// `schema` is copied verbatim, so an inputSchema this client never
    /// understood still reaches the model as the server wrote it.
    pub fn toolsJson(self: Servers, arena: std.mem.Allocator) ![]const u8 {
        if (self.items.len == 0) return "";
        if (self.items.len == 1) {
            const snap = publishedToolsSnapshot(&self.items[0]);
            if (snap.tools.len == 0) return "";
            if (snap.tools_json) |cached| return cached;
            return serializeServerTools(arena, snap.tools);
        }
        var stack_snaps: [16]ToolsSnapshot = undefined;
        const snaps = if (self.items.len <= stack_snaps.len)
            stack_snaps[0..self.items.len]
        else
            try arena.alloc(ToolsSnapshot, self.items.len);
        var non_empty_count: usize = 0;
        var single_cached: ?[]const u8 = null;
        var size: usize = 0;
        for (self.items, snaps) |*server, *snap| {
            snap.* = publishedToolsSnapshot(server);
            if (snap.tools.len == 0) continue;
            non_empty_count += 1;
            if (snap.tools_json) |cached| {
                single_cached = cached;
                size += cached.len + 1;
            } else {
                single_cached = null;
                for (snap.tools) |tool| {
                    size += tool.exposed.len + tool.description.len + tool.schema.len + mcp_tool_entry_bytes;
                }
            }
        }
        if (non_empty_count == 0) return "";
        if (non_empty_count == 1) {
            if (single_cached) |cached| return cached;
        }
        var buf: std.ArrayList(u8) = .empty;
        try buf.ensureTotalCapacity(arena, size);
        var aw = std.Io.Writer.Allocating.fromArrayList(arena, &buf);
        var first = true;
        for (snaps) |snap| {
            if (snap.tools.len == 0) continue;
            if (snap.tools_json) |cached| {
                if (!first) try aw.writer.writeByte(',');
                first = false;
                try aw.writer.writeAll(cached);
            } else {
                try writeToolsEntries(&aw.writer, snap.tools, &first);
            }
        }
        buf = aw.toArrayList();
        return buf.items;
    }

    /// Everything in one entry that is not one of the three strings: the
    /// wrapper, the two member names, the commas, the quotes around the
    /// escaped name and description, and the closing braces. Escaping can make
    /// the two strings longer than they arrived, so this is headroom rather
    /// than a bound, and the buffer still grows when a name or description
    /// needs it to.
    const mcp_tool_entry_bytes = 64;

    /// One remote call: the model's argument text is sent as the tool's
    /// `arguments`, and the text the server returns becomes the tool result.
    /// The argument text is checked as JSON before it is embedded, so a model
    /// that streamed a truncated object gets an error string rather than a
    /// server-side parse failure reported as the server's fault.
    pub fn call(io: Io, arena: std.mem.Allocator, call_: Call, args_text: []const u8, timeout: Io.Timeout) ![]const u8 {
        // One in-flight request per server (see `call_mutex`): the lazy
        // handshake, the id assignment and the stdio read-ahead are one
        // sequence whose steps must not interleave with a second call's.
        call_.server.call_mutex.lockUncancelable(io);
        defer call_.server.call_mutex.unlock(io);
        const deadline = timeout.toDeadline(io);
        var tool_call = call_;
        const server = tool_call.server;
        if (server.dead) return arena.print("error: MCP server {s} is no longer running ({s})", .{ server.name, server.last_error });
        // A preset's tools were advertised from this binary's table without a
        // handshake, so this is the first thing it is asked. The tool is looked
        // up again in what it answers: a server that renamed or dropped it gets
        // a sentence saying so rather than a `tools/call` for a name it no
        // longer has.
        if (server.lazy) {
            if (!handshake(io, arena, server, server.client_version, deadline)) {
                server.dead = true;
                // A handshake that failed before the first request never passed
                // through `request`, which is where every other death is
                // followed by the retirement that stops the child. Without it a
                // stdio server whose `initialize` answer was refused keeps its
                // process-group slot and its read buffer for the rest of the
                // run, and `reap` is idempotent so shutdown still lands.
                server.retireIfDead(io);
                return arena.print("error: MCP server {s} did not answer ({s})", .{
                    server.name,
                    if (server.last_error.len != 0) server.last_error else "no answer",
                });
            }
            server.lazy = false;
            tool_call.tool = findTool(server, tool_call.tool.exposed) orelse
                return arena.print("error: MCP server {s} no longer offers {s}", .{ server.name, tool_call.tool.exposed });
        }
        const pb = callParams(arena, tool_call.tool.name, args_text) catch |err| switch (err) {
            error.ArgumentsNotJson => return "error: tool arguments are not valid JSON",
            else => |e| return e,
        };

        net.writeErr(io, try arena.print("\u{23fa} {s}\n", .{chat.safeText(arena, tool_call.tool.exposed, net.shown_name_bytes)}));
        // The answer is parsed in the server's reusable scratch arena (already
        // serialized by `call_mutex`) and only the text built from it is kept;
        // retaining up to 64 KiB avoids per-call `mmap`/`munmap` syscalls.
        defer if (server.dead) {
            server.call_scratch.deinit();
            server.call_scratch = .init(std.heap.page_allocator);
        } else {
            _ = server.call_scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        };
        const result = server.request(io, server.call_scratch.allocator(), "tools/call", pb, deadline) catch |err| {
            if (err == error.ServerRefused or err == error.HttpStatus)
                return arena.print("error: MCP server {s} refused {s}: {s}", .{ server.name, tool_call.tool.exposed, server.last_error });
            return arena.print("error: MCP server {s} did not answer {s} ({s})", .{ server.name, tool_call.tool.exposed, @errorName(err) });
        };
        return resultText(arena, server.name, result);
    }

    /// Closes every connection: stdin first, so a server that is waiting for
    /// more input sees end of stream and can exit on its own, then the whole
    /// process group, so one that does not is not left behind. A remote server
    /// holds nothing between requests, so there is nothing to close.
    pub fn shutdown(self: *Servers, io: Io) void {
        for (self.items) |*server| {
            // A call in flight holds `call_mutex` across its round trip (see
            // `call`): reaping underneath it would free the read-ahead buffer
            // and kill the child while `request` is still reading through
            // them, and closing stdin would hand that call a write on a closed
            // descriptor. Take the same mutex, so shutdown waits for the call
            // to finish -- or, for a waiter still queued on the mutex, runs
            // first and that call then reads `dead` set below and refuses.
            // Uncancelable for the same reason `call` waits uncancelably: a
            // cancelled shutdown must not leave a server half-closed.
            server.call_mutex.lockUncancelable(io);
            defer server.call_mutex.unlock(io);
            // The child's own cleanup closes stdin as well, so the handle is
            // handed over by clearing the field rather than closed twice: a
            // second close of the same descriptor is a use-after-free the
            // runtime traps on. `to_server` keeps the dead handle, and nothing
            // sends on it after this.
            switch (server.transport) {
                .stdio => |*stdio| if (stdio.child.stdin) |stdin| {
                    stdin.close(io);
                    stdio.child.stdin = null;
                },
                .http => {},
            }
            server.reap(io);
            server.call_scratch.deinit();
            server.call_scratch = .init(std.heap.page_allocator);
        }
    }
};

/// The `params` of one `tools/call`: the server's own name for the tool, and
/// the argument object the model wrote. The arguments are spliced in as the
/// bytes the model sent rather than re-serialized, which is only safe because
/// they were parsed as JSON first: a truncated or a double-spelled object is
/// refused here rather than handed to a server that would answer with its own
/// parse error. Empty arguments become `{}`, so a call with none still carries
/// the member a server reading `params.arguments` expects.
///
/// The name and the arguments are the two halves of the frame a model
/// reaches a third party with, and they cross that boundary as text neither
/// this binary nor the server wrote, so the fuzz harness below drives this
/// function and reads the frame back the way a server's parser does.
fn callParams(arena: std.mem.Allocator, tool_name: []const u8, args_text: []const u8) ![]u8 {
    const args = std.mem.trim(u8, args_text, " \t\r\n");
    if (args.len != 0) {
        // The check is here only to decide whether the request can be sent,
        // so it tokenizes rather than parses: the tree a parse builds is
        // thrown away before the round trip, and building it allocates its
        // share of the argument text (every string, number and container)
        // on a scratch arena per call. The scanner walks the same grammar
        // and refuses the same bytes; what it does not do is check number
        // ranges or duplicate keys, neither of which the spliced bytes
        // need decided here, because the server parses them itself.
        // `args` is trimmed, so the scanner's complete-input read starts
        // at the first byte of the value.
        var scanner = std.json.Scanner.initCompleteInput(arena, args);
        defer scanner.deinit();
        while (scanner.next()) |token| {
            if (token == .end_of_document) break;
        } else |_| return error.ArgumentsNotJson;
    }
    var pb = chat.JsonBuf.init(arena);
    try pb.writer().writeAll("{\"name\":");
    try chat.writeJsonString(pb.writer(), tool_name);
    try pb.writer().writeAll(",\"arguments\":");
    try pb.writer().writeAll(if (args.len == 0) "{}" else args);
    try pb.writer().writeAll("}");
    return pb.items();
}

/// What a `tools/call` result says, as the model reads it: the text blocks in
/// order, and a note for a block that is not text. An `isError` result keeps
/// its text and says the server called it an error, because the model decides
/// what to do next and a server's own failure often quotes the reason.
fn resultText(arena: std.mem.Allocator, server_name: []const u8, result: std.json.Value) ![]const u8 {
    const object = switch (result) {
        .object => |o| o,
        else => return arena.print("error: MCP server {s} answered with {s}, not a result object", .{ server_name, @tagName(result) }),
    };
    var buf: std.ArrayList(u8) = .empty;
    const cap = chat.max_tool_output;
    if (object.get("isError")) |flag| {
        if (flag == .bool and flag.bool)
            try buf.appendSlice(arena, "(the MCP server marked this result an error)\n");
    }
    // A member spelled as JSON `null` carries no text, which is what a member
    // that is not there at all carries, so it takes the same branch. A server
    // answering `content: null` beside a `structuredContent` payload was losing
    // the payload, because `get` returns a present optional for both.
    var maybe_content = object.get("content");
    if (maybe_content != null and maybe_content.? == .null) maybe_content = null;
    const content = maybe_content orelse {
        // The same bound the text path below builds to, for the same reason. A
        // server that answers with a structured payload of a megabyte was
        // stringified whole and clamped a moment later by the caller, so the
        // copy, the clamp and the bytes in between were all work over text
        // nobody keeps, on a value this run cannot bound before the stringify
        // allocates it.
        if (object.get("structuredContent")) |value| {
            const text = try cappedJson(arena, value, cap - buf.items.len);
            if (buf.items.len == 0) return text;
            try buf.appendSlice(arena, text);
            return buf.items;
        }
        return "error: MCP result carried no content";
    };
    // A non-array content carries no items to walk: the loop below would
    // add nothing, so the empty result is answered without entering it.
    // `buf` here can hold only the error prefix, already counted in `total`.
    const items = switch (content) {
        .array => |a| a.items,
        else => return if (buf.items.len == 0) "(the MCP server returned no text)" else buf.items,
    };
    // The text stops at the ceiling the caller clamps a tool result to, while
    // it is built rather than after it: a server that answers with a megabyte
    // was otherwise copied into the turn whole and clamped a moment later, so
    // the copy, the clamp and the bytes in between were all work over text
    // nobody keeps. The note the cut below carries is `tool`'s own wording,
    // because that is the one a parser reads; this side is where the size the
    // whole text would have had is known.
    var total: usize = buf.items.len;
    var started = false;
    // The note for a non-text block cannot reach the output once the buffer is
    // at the cap -- the append below is gated on `buf.items.len < cap` -- but
    // its length still counts into `total`, which the truncation note names.
    // Count it without formatting it: the formatted length is the fixed frame
    // around `kind` and `server_name`, so only the count is work per item here,
    // and the bytes handed on are unchanged on both sides of the cap.
    const non_text_note_len = "[ content from MCP server , not shown]".len;
    // One reservation instead of the growth ladder: the appends below copy
    // each rung's bytes again into the next, and on an arena the abandoned
    // rungs stay held until the call's arena is handed back. The pieces are
    // already in hand as parsed values, so their lengths sum to the reserve
    // without copying any of them; every piece the loop keeps is at most
    // `cap` bytes of buffer in all, and a reserve that undershoots only
    // leaves the ladder to grow the rest, so the sum need not mirror the
    // loop's spacing exactly. A failed reserve spends nothing and the
    // appends grow as they did.
    var want: usize = buf.items.len;
    for (items) |item| {
        const entry = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const kind = chat.str(entry.get("type")) orelse "";
        if (std.mem.eql(u8, kind, "text")) {
            if (chat.str(entry.get("text"))) |piece| want += piece.len + 1;
        } else {
            want += non_text_note_len + kind.len + server_name.len + 1;
        }
        if (want >= cap) break;
    }
    buf.ensureTotalCapacity(arena, @min(want, cap)) catch {};
    for (items) |item| {
        const entry = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const kind = chat.str(entry.get("type")) orelse "";
        var piece: []const u8 = undefined;
        var piece_len: usize = undefined;
        if (std.mem.eql(u8, kind, "text")) {
            piece = chat.str(entry.get("text")) orelse continue;
            piece_len = piece.len;
        } else if (buf.items.len < cap) {
            piece = try arena.print("[{s} content from MCP server {s}, not shown]", .{ kind, server_name });
            piece_len = piece.len;
        } else {
            piece = "";
            piece_len = non_text_note_len + kind.len + server_name.len;
        }
        total += piece_len + @intFromBool(started);
        if (buf.items.len < cap) {
            if (started) try buf.append(arena, '\n');
            const room = cap - buf.items.len;
            // The cut here is a byte count and lands wherever it lands, and it
            // needs no care of its own: a result this cut shortened is over the
            // cap, so the whole of what it left is clamped again on a codepoint
            // boundary below, which is what the model is handed.
            try buf.appendSlice(arena, piece[0..@min(piece.len, room)]);
        }
        started = true;
    }
    if (total == 0) return "(the MCP server returned no text)";
    if (total > cap) {
        const kept = chat.clamp(buf.items, cap -| chat.truncation_note_room);
        return chat.truncationNote(arena, kept, cap, total);
    }
    return buf.items;
}

/// A structured MCP result as the model reads it: the value as the server
/// wrote it, under `cap`, with the same note the text path uses when it cut.
///
/// The value is one this run did not write, so it is bounded on the way out
/// rather than trusted to be small. `chat.clamp` cuts on a code point boundary,
/// so the result is JSON no longer; a structured result the cap reached is
/// reported as such instead, because a tool result that is half an object reads
/// to the model as the whole of one.
///
/// Written into a fixed buffer of `cap` so the run keeps only the prefix even
/// when the scratch value is much larger than the cap; the full length is
/// counted only on the path that overflowed, where the note needs it.
fn cappedJson(arena: std.mem.Allocator, value: std.json.Value, cap: usize) ![]const u8 {
    // Serialized once into a stack buffer (when `cap` fits) so the arena only
    // pays for the exact buffered slice, not the full `cap` reservation.
    var stack_buf: [64 * 1024]u8 = undefined;
    const on_stack = cap <= stack_buf.len;
    const buffer: []u8 = if (on_stack) stack_buf[0..cap] else try arena.alloc(u8, cap);
    var writer: Io.Writer = .fixed(buffer);
    std.json.Stringify.value(value, .{}, &writer) catch |err| switch (err) {
        // A fixed writer reports a full buffer as WriteFailed, which is the
        // one error this function treats as the cut rather than a failure.
        error.WriteFailed => {
            var count: Io.Writer.Discarding = .init(&.{});
            try std.json.Stringify.value(value, .{}, &count.writer);
            const total: usize = @intCast(count.fullCount());
            const text = writer.buffered();
            const kept = chat.clamp(text, cap -| chat.truncation_note_room);
            return chat.truncationNote(arena, kept, cap, total);
        },
    };
    const out = writer.buffered();
    if (on_stack) return try arena.dupe(u8, out);
    return out;
}

/// A JSON-RPC error value as a line: its message, with the code when there is
/// one, and capped JSON when it is not an object. A server's error text is
/// untrusted too, so it is escaped before it reaches a tool result the model
/// reads and a gutter line the operator reads.
fn describeError(arena: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    const object = switch (value) {
        .object => |o| o,
        else => return chat.safeTextAll(arena, try cappedJson(arena, value, max_mcp_description_bytes)),
    };
    const message = chat.str(object.get("message")) orelse "no message";
    if (object.get("code")) |code| switch (code) {
        .integer => |n| return arena.print("{s} (code {d})", .{ chat.safeText(arena, message, max_mcp_description_bytes), n }),
        // A code spelled as a float by a server whose JSON writer emits
        // every number through an f64 (`-32602.0`) is still the integer it
        // spells when it is integral and in i64 range; a fractional or
        // out-of-range float would alias through the cast, so it adds no
        // code. Digits past i64's range parse as `.number_string` and are
        // printed as spelled, never through a float.
        .float => |f| {
            // `@floatFromInt(maxInt(i64))` rounds up to 2^63, so the upper
            // bound is strict: 2^63 itself does not fit an i64.
            if (f == @trunc(f) and f >= -9223372036854775808.0 and f < 9223372036854775808.0) {
                return arena.print("{s} (code {d})", .{ chat.safeText(arena, message, max_mcp_description_bytes), @as(i64, @intFromFloat(f)) });
            }
        },
        // Only a spelling an i64/u64 could carry is printed; a longer digit
        // string from a hostile frame adds no code rather than a second
        // unbounded text beside the capped message.
        .number_string => |digits| {
            if (digits.len <= 20) return arena.print("{s} (code {s})", .{ chat.safeText(arena, message, max_mcp_description_bytes), digits });
        },
        else => return chat.safeText(arena, message, max_mcp_description_bytes),
    };
    return chat.safeText(arena, message, max_mcp_description_bytes);
}

/// The header a remote server's key is sent in unless the entry names another,
/// and the only one whose value is a `Bearer` credential.
pub const default_key_header = "Authorization";
/// Seconds one remote request may take unless the entry says otherwise, and the
/// most it may be told to take: the same ceiling a tool call answers to.
pub const default_timeout_s: u32 = 30;
pub const max_timeout_s: u32 = 600;

/// One server out of the config file: one `[[mcp]]` table, or one enabled
/// `[tools.<preset>]`. A local server has a `command`, a remote one a `url`
/// and the options after it; the config reader refuses an entry with both or
/// with neither.
pub const Entry = struct {
    name: []const u8,
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    env: []const [2][]const u8 = &.{},
    url: []const u8 = "",
    /// The NAME of the environment variable that holds the key, never the key.
    api_key_env: []const u8 = "",
    api_key_header: []const u8 = default_key_header,
    timeout_s: u32 = default_timeout_s,
    /// The key itself, read out of the environment by `withKeys`. Empty when
    /// the entry names no variable or the variable is unset or empty.
    api_key: []const u8 = "",
    /// Headers supplied directly rather than through a variable, as ACP's
    /// `mcpServers` entries do. Each is `{ name, value }`; the credential
    /// fields above still describe the one this client treats as a key.
    headers: []const [2][]const u8 = &.{},
};

/// The public remote servers `[tools.<name>]` can switch on. They are served
/// through the same machinery as a configured server named the same, so their
/// tools reach the model as `mcp__<preset>__<tool>`.
pub const Preset = enum {
    web_search,
    context7,
    grep_app,
    deepwiki,

    pub fn url(preset: Preset) []const u8 {
        return switch (preset) {
            .web_search => "https://mcp.exa.ai/mcp",
            .context7 => "https://mcp.context7.com/mcp",
            .grep_app => "https://mcp.grep.app",
            .deepwiki => "https://mcp.deepwiki.com/mcp",
        };
    }
};

/// What a preset's server sends about one of its tools, replaced by a compact
/// form. The servers' own descriptions and schemas run to a kilobyte or more
/// each of examples and emphasis, and every request carries them. These say
/// what the tool does and what each argument is. An entry applies to the
/// preset's own url and to a tool named here, so a server that changes its
/// tools, or another server that happens to share a name, is shown as it sent
/// them.
const Terse = struct { preset: Preset, tool: []const u8, description: []const u8, schema: []const u8 };

/// Appended to every preset tool's description, so it reaches the model with
/// the tool rather than as a note the description could leave out.
///
/// A call to one of these four is a copy leaving the machine into a third
/// party's log, and its arguments are the model's own bytes, chosen from the
/// files in the tree. The tree is what the run was asked about and its operator
/// did not offer to publish it, so a snippet, a path, a file name or a name
/// belonging to somebody in it does not go to a search index or a wiki to answer
/// a coding task. A preset is off until the config names it, and once it is on the
/// guidance is its own to carry, since the arguments are the model's own words and
/// a server an operator configured is a server they chose and can describe.
const off_host_note = chat.coldBytes(
    " A call here leaves the machine, so put nothing in an argument that belongs to the repository under review: no code, no path, no file content, no repository name, and nothing that names a person in it.",
);

/// What the model is told one preset tool is, which is the table's own line
/// and `off_host_note`. The note is added here rather than written into the
/// eight lines so it cannot be left off one of them, and so the test that bounds
/// the description bounds the bytes that are actually sent.
fn presetDescription(arena: std.mem.Allocator, entry: Terse) ![]const u8 {
    return arena.print("{s}{s}", .{ entry.description, off_host_note });
}

const terse_tools = [_]Terse{
    // Exa's own description for this tool also carries `category:people` and
    // `category:company`, which turn a query into a search of a person's or a
    // company's profiles, and neither is carried here. Nothing in this run
    // needs a profile index: the tool is here to find documentation and code,
    // and a query naming an individual would put that name in a third party's
    // search log to answer a coding task. The categories stay usable, an
    // operator whose task is a profile search can say so in the task text.
    .{
        .preset = .web_search,
        .tool = "web_search_exa",
        .description = chat.coldBytes(
            "Search the web; returns clean text from the top results. Describe the ideal page instead of using keywords. " ++
                "If highlights are not enough, read the best URLs with web_fetch_exa.",
        ),
        .schema = chat.coldBytes(
            \\{"type":"object","properties":{"query":{"type":"string","description":"The ideal page, described in natural language"},"numResults":{"type":"number","description":"Results to return, default 10"},"objective":{"type":"string","description":"What this search is for: which documents should rank first or be excluded, and which facts to pull out"}},"required":["query","objective"]}
        ),
    },
    .{
        .preset = .web_search,
        .tool = "web_fetch_exa",
        .description = chat.coldBytes("Read webpages as clean markdown. Use after web_search_exa when highlights are not enough, or for any URL; batch URLs in one call."),
        .schema = chat.coldBytes(
            \\{"type":"object","properties":{"urls":{"type":"array","items":{"type":"string"},"description":"URLs to read"},"maxCharacters":{"type":"number","description":"Characters to extract per page, default 3000"}},"required":["urls"]}
        ),
    },
    .{
        .preset = .context7,
        .tool = "resolve-library-id",
        .description = chat.coldBytes(
            "Resolve a library name to a Context7 library ID (/org/project or /org/project/version), with each match's reputation, benchmark score, snippet count and versions. " ++
                "Call it before query-docs unless the user gave an ID. Choose by name match, reputation and snippet coverage.",
        ),
        .schema = chat.coldBytes(
            \\{"type":"object","properties":{"query":{"type":"string","description":"What you want to do with the library, to rank the matches; never include secrets or code"},"libraryName":{"type":"string","description":"The official name with its punctuation, e.g. Next.js not nextjs"}},"required":["query","libraryName"]}
        ),
    },
    .{
        .preset = .context7,
        .tool = "query-docs",
        .description = chat.coldBytes("Fetch current documentation and code examples for a library by its Context7 ID from resolve-library-id, or one the user gave. At most 3 calls per question."),
        .schema = chat.coldBytes(
            \\{"type":"object","properties":{"libraryId":{"type":"string","description":"Context7 ID such as /vercel/next.js or /vercel/next.js/v14.3.0"},"query":{"type":"string","description":"One specific concept per call, e.g. 'JWT authentication in Express.js', not 'auth'; never include secrets or code"}},"required":["libraryId","query"]}
        ),
    },
    .{
        .preset = .grep_app,
        .tool = "searchGitHub",
        .description = chat.coldBytes(
            "Search public GitHub code for literal patterns, like grep, not keywords: 'useState(' or '(?s)try {.*await', not 'react tutorial'. " ++
                "Use it to see real usage of an unfamiliar API, syntax or configuration. The search covers public code, not one repository.",
        ),
        .schema = chat.coldBytes(
            // The server's own schema also offers `repo` and `path`, a repository
            // filter and a file path filter. Neither is carried, for the reason
            // Exa's `category:people` is not: each is a field whose only use is to
            // name the thing the run is working on, and the run is working on a tree
            // the operator did not offer to publish. A private repository's name and
            // the paths inside a public one are both data about the operator rather
            // than about the API being looked up, and grep.app indexes public code
            // only, so neither narrows the answer the tool is here for. A task that
            // wants one repository's own code says so in the task text.
            \\{"type":"object","properties":{"query":{"type":"string","description":"Literal code as it would appear in a file"},"matchCase":{"type":"boolean"},"matchWholeWords":{"type":"boolean"},"useRegexp":{"type":"boolean","description":"Treat the query as a regular expression"},"language":{"type":"array","items":{"type":"string"},"description":"Languages, e.g. ['TypeScript','TSX']"}},"required":["query"]}
        ),
    },
    .{
        .preset = .deepwiki,
        .tool = "read_wiki_structure",
        .description = chat.coldBytes("List the documentation topics DeepWiki holds for a GitHub repository. Use it to see what a repository's wiki covers before reading one page or asking a question."),
        .schema = chat.coldBytes(
            \\{"type":"object","properties":{"repoName":{"type":"string","description":"GitHub repository in owner/repo format, e.g. facebook/react"}},"required":["repoName"]}
        ),
    },
    .{
        .preset = .deepwiki,
        .tool = "read_wiki_contents",
        .description = chat.coldBytes("Read a GitHub repository's DeepWiki documentation whole. Use read_wiki_structure first when only one topic is wanted, or ask_wiki_question for one answer."),
        .schema = chat.coldBytes(
            \\{"type":"object","properties":{"repoName":{"type":"string","description":"GitHub repository in owner/repo format, e.g. facebook/react"}},"required":["repoName"]}
        ),
    },
    .{
        .preset = .deepwiki,
        .tool = "ask_wiki_question",
        .description = chat.coldBytes("Ask a question about a GitHub repository and get an answer grounded in its DeepWiki. Ask one question per call; repoName may name up to ten repositories."),
        .schema = chat.coldBytes(
            \\{"type":"object","properties":{"repoName":{"anyOf":[{"type":"string"},{"type":"array","items":{"type":"string"}}],"description":"A GitHub repository in owner/repo format, or a list of up to 10 of them"},"question":{"type":"string","description":"The question about the repository"}},"required":["repoName","question"]}
        ),
    },
};

/// The host a preset's url names: the authority between the scheme and the
/// first path separator. These urls are this binary's own, so that is all the
/// grammar needed.
fn presetHost(url: []const u8) []const u8 {
    const after_scheme = (std.mem.indexOf(u8, url, "://") orelse return "") + 3;
    const rest = url[after_scheme..];
    return rest[0..(std.mem.indexOfScalar(u8, rest, '/') orelse rest.len)];
}

/// Every preset's host, spelled once. These four urls are compile-time
/// constants, so their hosts do not move between lookups; recomputing them
/// inside the scan below redid the `://` and `/` searches per preset per
/// lookup. Derived from `url` here, so a url edit cannot leave a stale
/// host behind: this block is the only place the spelling is made.
const preset_hosts = blk: {
    var hosts: [std.enums.values(Preset).len][]const u8 = undefined;
    for (std.enums.values(Preset), 0..) |preset, i| hosts[i] = presetHost(preset.url());
    break :blk hosts;
};

/// The preset a host belongs to, or null for an endpoint a config wrote.
fn presetForHost(host: []const u8) ?Preset {
    for (std.enums.values(Preset), preset_hosts) |preset, preset_host| {
        if (std.ascii.eqlIgnoreCase(preset_host, host)) return preset;
    }
    return null;
}

/// The compact form of `tool` for `preset`, or null when the table does
/// not know the pair. The table is grouped by preset in enum order —
/// asserted at comptime below, so reordering an entry fails to compile
/// rather than silently narrowing this scan — and the scan stops at the
/// end of the preset's own run rather than walking the other presets'
/// entries and testing a tag that cannot match.
fn terseForPreset(preset: Preset, tool: []const u8) ?Terse {
    for (terse_tools) |t| {
        if (@backingInt(t.preset) < @backingInt(preset)) continue;
        if (@backingInt(t.preset) > @backingInt(preset)) break;
        if (std.mem.eql(u8, t.tool, tool)) return t;
    }
    return null;
}

// `terseForPreset` stops its scan at the first entry past the preset it
// seeks, which is exact only while `terse_tools` never goes backwards in
// enum order. Asserted here, next to the ordering it protects, so a
// reordered entry is a compile error instead of a tool quietly losing
// its compact form.
comptime {
    var previous: ?Preset = null;
    for (terse_tools) |t| {
        if (previous) |p| {
            if (@backingInt(t.preset) < @backingInt(p)) @compileError("terse_tools must stay grouped in Preset enum order");
        }
        previous = t.preset;
    }
}

/// The compact form of `tool` on the host of `preset`, or null when the table
/// does not know the pair.
fn terseFor(host: []const u8, tool: []const u8) ?Terse {
    const preset = presetForHost(host) orelse return null;
    return terseForPreset(preset, tool);
}

/// The preset a connected server's host names, or null for stdio and for a
/// host the table does not know. Decoded once for the whole `tools/list`
/// loop in `buildTools`: the server and its uri do not change across that
/// loop, so re-deriving the host percent-decoding and scanning the preset
/// urls per tool was invariant work per item.
fn presetForServer(server: *const Server) ?Preset {
    const http = switch (server.transport) {
        .http => |h| h,
        .stdio => return null,
    };
    // Decoded, for the same reason `fillPresetTools` decodes: the table names
    // the host the request is sent to, not the percent-encoded spelling the
    // component stores.
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = (http.uri.host orelse return null).toRaw(&host_buf) catch return null;
    return presetForHost(host);
}

test "the compact preset tools are valid schemas for exactly the tools they name" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // Every preset has at least one tool and `url` knows every member, so a
    // preset added to the enum without a table entry is caught here rather
    // than offered to the model with no tools.
    try std.testing.expectEqual(@as(usize, 8), terse_tools.len);
    for (std.enums.values(Preset)) |preset| {
        try std.testing.expect(presetHost(preset.url()).len > 0);
        var offered: usize = 0;
        for (terse_tools) |t| {
            if (t.preset == preset) offered += 1;
        }
        try std.testing.expect(offered > 0);
    }
    for (terse_tools) |t| {
        try std.testing.expect(t.description.len > 0 and t.description.len < 400);
        const description = try presetDescription(arena, t);
        try std.testing.expect(description.len < 700);
        try std.testing.expect(std.mem.endsWith(u8, description, off_host_note));
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, t.schema, .{});
        const object = schema.object;
        try std.testing.expectEqualStrings("object", object.get("type").?.string);
        // Every required argument is a declared property, and the compact schema is far smaller
        // than the 1.4 KB to 2.5 KB the servers send.
        const properties = object.get("properties").?.object;
        for (object.get("required").?.array.items) |name| try std.testing.expect(properties.contains(name.string));
        try std.testing.expect(t.schema.len < 900);
    }
    // Only the preset's own host and a tool the table names get the compact form.
    try std.testing.expect(terseFor("mcp.grep.app", "searchGitHub") != null);
    try std.testing.expect(terseFor("MCP.GREP.APP", "searchGitHub") != null);
    try std.testing.expect(terseFor("mcp.grep.app", "somethingNew") == null);
    try std.testing.expect(terseFor("127.0.0.1", "searchGitHub") == null);
    try std.testing.expect(terseFor("mcp.exa.ai", "query-docs") == null);
    try std.testing.expect(terseFor("mcp.deepwiki.com", "ask_wiki_question") != null);
}

test "grep_app is offered no argument that names a repository or a path inside one" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // `off_host_note` tells the model to keep the tree's names out of a call,
    // and a note is only as good as the fields around it: an argument whose
    // purpose is to carry a repository name or a path has the name one step
    // from the wire whatever the model was told. DeepWiki is the exception and
    // is not covered here, because a repository name is how its wiki is
    // addressed and the wiki holds nothing but documentation.
    var saw_grep_app = false;
    for (terse_tools) |t| {
        if (t.preset != .grep_app) continue;
        saw_grep_app = true;
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, t.schema, .{});
        const properties = schema.object.get("properties").?.object;
        try std.testing.expect(properties.count() > 0);
        for (properties.keys()) |name| {
            try std.testing.expect(!isRepositoryOrPathArgument(name));
        }
    }
    // Without this floor, dropping the grep_app rows from `terse_tools`
    // empties the loop above and the test passes asserting nothing.
    try std.testing.expect(saw_grep_app);
    const search = terseFor("mcp.grep.app", "searchGitHub").?;
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, search.schema, .{});
    const properties = schema.object.get("properties").?.object;
    try std.testing.expect(properties.contains("query"));
}

/// An argument that exists to name the repository or a path inside it, so a
/// call carrying one puts data about the operator's tree in a third party's log.
fn isRepositoryOrPathArgument(name: []const u8) bool {
    const names = [_][]const u8{ "repo", "repoName", "repos", "owner", "org", "path", "filePath", "filename", "directory" };
    for (names) |n| if (std.ascii.eqlIgnoreCase(name, n)) return true;
    return false;
}

test "a preset with no key is offered without a handshake, and one with a key is not" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    // No key: the tools come from the table in this binary and the endpoint is
    // not spoken to. Defeating this -- handshaking at start-up -- sends a real
    // request here, and a machine with no route to the server answers with no
    // servers at all, which is the failure this asserts against.
    var env: std.process.Environ.Map = .init(arena);
    var servers = connect(io, arena, &env, &client, &.{
        .{ .name = "docs", .url = "https://mcp.context7.com/mcp" },
    }, "test");
    defer servers.shutdown(io);
    try std.testing.expectEqual(@as(usize, 1), servers.items.len);
    try std.testing.expect(servers.items[0].lazy);
    try std.testing.expectEqual(@as(usize, 2), servers.items[0].tools.len);
    const resolved = servers.resolve("mcp__docs__query-docs") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("query-docs", resolved.tool.name);

    // A key unlocks tools this table has never seen, so a keyed preset is
    // still handshaken. `openRemote` alone records it, without a request.
    var keyed: std.ArrayList(Server) = .empty;
    openRemote(io, arena, &client, .{
        .name = "docs",
        .url = "https://mcp.context7.com/mcp",
        .api_key = "s3cret",
        .api_key_env = "K",
    }, "test", &keyed);
    try std.testing.expectEqual(@as(usize, 1), keyed.items.len);
    try std.testing.expect(!keyed.items[0].lazy);
    try std.testing.expectEqual(@as(usize, 0), keyed.items[0].tools.len);

    // The host is matched after percent-decoding: `mcp%2egrep%2eapp` is the
    // same host the table names, and the encoded spelling is what a config
    // that wrote the dots as escapes stores.
    var encoded: std.ArrayList(Server) = .empty;
    openRemote(io, arena, &client, .{
        .name = "grep",
        .url = "https://mcp%2egrep%2eapp/mcp",
    }, "test", &encoded);
    try std.testing.expectEqual(@as(usize, 1), encoded.items.len);
    try std.testing.expect(encoded.items[0].lazy);
    try std.testing.expect(encoded.items[0].tools.len > 0);
}

/// Whether the name a tool is offered under fits the provider's limit once
/// `tool_prefix` and the separator are counted. The half-names are held to
/// `max_name_bytes` on their own, and a name that fits that limit is not
/// therefore one whose exposed form does: the prefix and the split are spent
/// out of the same budget, and a server whose name is long enough leaves a tool
/// the model cannot be shown.
///
/// Spelled once so the check the builder below makes and the oracle the fuzz
/// test checks against cannot disagree about where the boundary is: the two ask
/// the same question, and a second copy of the arithmetic is a second answer to
/// it the moment the prefix or the limit is edited.
fn exposedNameFits(server_name: []const u8, tool_name: []const u8) bool {
    return tool_prefix.len + server_name.len + exposed_name_separator_bytes + tool_name.len <= max_name_bytes;
}

/// The name a tool is offered to the model under: the prefix, the server, the
/// split and the tool. An exposed name past the provider's limit is refused
/// rather than sent, and the refusal names the tool so an operator can see
/// which of a server's tools went unshown.
fn exposedToolName(io: Io, arena: std.mem.Allocator, server_name: []const u8, tool_name: []const u8) ![]u8 {
    if (!exposedNameFits(server_name, tool_name)) {
        net.note(io, arena, "microagent: MCP server {s}: tool {s} exceeds the {d}-byte provider name limit after prefixing; it is skipped\n", .{
            chat.safeTextAll(arena, server_name), chat.safeTextAll(arena, tool_name), max_name_bytes,
        });
        return error.NameTooLong;
    }
    return arena.print("{s}{s}__{s}", .{ tool_prefix, server_name, tool_name });
}

test "MCP tool names include the server prefix in the provider name limit" {
    const io = std.testing.io;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const answer = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"tools\":[{\"name\":\"" ++ chat.repeat(54, "x").* ++ "\"},{\"name\":\"" ++ chat.repeat(55, "x").* ++ "\"}]}", .{});
    const server: Server = .{ .name = "srv", .run_arena = arena, .transport = .{ .stdio = undefined }, .tools = &.{} };
    const tools = buildTools(io, arena, arena, &server, answer).?;
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    try std.testing.expectEqual(@as(usize, 64), tools[0].exposed.len);
    // The predicate and the format string are two halves of one answer: the
    // limit is what the predicate measures and the name is what is sent, so a
    // name the predicate accepted is held to being the length that was
    // measured. 54 is the last tool that fits behind a three-byte server name.
    try std.testing.expect(exposedNameFits("srv", chat.repeat(54, "x")));
    try std.testing.expect(!exposedNameFits("srv", chat.repeat(55, "x")));
    try std.testing.expectEqual(tools[0].exposed.len, tool_prefix.len + "srv".len + exposed_name_separator_bytes + 54);
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    var preset: Server = .{ .name = chat.repeat(56, "s"), .run_arena = arena, .tools = &.{}, .transport = .{ .http = .{
        .client = &client,
        .uri = try std.Uri.parse(Preset.context7.url()),
        .timeout_ms = 1000,
    } } };
    try std.testing.expect(try fillPresetTools(io, arena, &preset, "test"));
    try std.testing.expectEqual(@as(usize, 0), preset.tools.len);
}

/// Fills a preset's tool table from the table above, so its tools can be
/// offered without the run talking to it. True when the host is one of the four
/// preset hosts, whether a preset table or a `[[mcp]]` url named it; a server
/// on any other host has tools only its own `tools/list` can name.
///
/// A preset with a key is not filled here. A key unlocks tools this binary has
/// never seen -- exa's company and people search, deepwiki's private mode -- and
/// a table that named only the public ones would hide them from the model until
/// one of them was called, which it cannot do if it cannot see one.
fn fillPresetTools(io: Io, arena: std.mem.Allocator, server: *Server, client_version: []const u8) !bool {
    const http = switch (server.transport) {
        .http => |h| h,
        .stdio => return false,
    };
    // The stored component keeps its percent-encoding, and `presetForHost`
    // compares the host the request is sent to: `mcp%2egrep%2eapp` is
    // `mcp.grep.app` once decoded, and the encoded spelling matches nothing in
    // the table.
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = (http.uri.host orelse return false).toRaw(&host_buf) catch return false;
    const preset = presetForHost(host) orelse return false;
    var tools: std.ArrayList(Tool) = .empty;
    for (terse_tools) |entry| {
        if (entry.preset != preset) continue;
        const exposed = exposedToolName(io, arena, server.name, entry.tool) catch |err| switch (err) {
            error.NameTooLong => continue,
            else => return err,
        };
        try tools.append(arena, .{
            .name = entry.tool,
            .exposed = exposed,
            .description = try presetDescription(arena, entry),
            .schema = entry.schema,
        });
    }
    publishTools(server, tools.items);
    server.lazy = true;
    server.client_version = client_version;
    return true;
}

/// Whether a remote url is one this run will POST to: https, or http to this
/// machine, with a host and no `user:password@` in front of it (the client
/// would send that as basic authorization, beside the entry's own key).
pub fn validUrl(url: []const u8) bool {
    return validUrlParsed(url, std.Uri.parse(url) catch return false);
}

/// `validUrl` over a URI the caller already parsed, so `openRemote` does not
/// parse the same url six times (once for itself, once here, and once in each
/// of the three `net` guards below, each of which re-parses). One parse here,
/// with the host checks read off that parse, keeps the same refusals: a
/// control byte, a missing host or userinfo, a space or empty host, a
/// bracketed IP literal, and a scheme that does not carry the key.
fn validUrlParsed(url: []const u8, uri: std.Uri) bool {
    // The url goes into the request line as parsed, so a control byte in one
    // ends that line and the rest of the value is a request line of the
    // config's own making. `std.Uri.parse` keeps such a byte in the path.
    if (net.hasHeaderControlBytes(url)) return false;
    if (uri.host == null or uri.user != null or uri.password != null) return false;
    if (std.mem.indexOfScalar(u8, url, ' ') != null) return false;
    const host_comp = uri.host orelse return false;
    var host_buf: [Io.net.HostName.max_len]u8 = undefined;
    const host = host_comp.toRaw(&host_buf) catch return false;
    if (host.len == 0) return false;
    // A bracketed IP literal parses and is loopback, but the http client
    // cannot dial one (see `net.hasIpLiteralHost`): the server would be
    // skipped a turn later, mid-tool-call, instead of here.
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    return net.isLoopbackHost(host);
}

/// Whether text can name an environment variable. The key is looked up by
/// this name and the name is what the tool environment is scrubbed of, so a
/// name with an `=` in it could not be either.
pub fn validEnvName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// Whether text is an HTTP header field name: a token, holding no colon, no
/// space and no control character a header line could be split on.
pub fn validHeaderName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |c| {
        // The token set as a switch, not a scan of it per byte: the scan
        // tested up to fifteen bytes for every character of a name that is
        // read once per configured header, and a character outside the set
        // paid the whole scan before the refusal.
        const ok = std.ascii.isAlphanumeric(c) or switch (c) {
            '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

/// Whether text can be an HTTP header field value: no byte that would end the
/// line it is written into, and no DEL. Tab is the one control a value may
/// carry, and it is allowed for that reason. The C1 range refuses too: UTF-8
/// spells U+0080..U+009F as `C2 80..9F`, above every byte test here, and a
/// terminal acts on U+009B (CSI) exactly as on ESC, while U+0085 (NEL) is a
/// line break a peer may split on. `C2 A0` is NO-BREAK SPACE text and passes.
///
/// This and the name rule above are the pair every header line this program
/// writes is held to, so the config file's `headers` table and the header list
/// an ACP client sends are judged by one rule rather than by two that drift. A
/// value is bytes from outside either way, and a client is as much outside as
/// a file is.
pub fn validHeaderValue(value: []const u8) bool {
    var at: usize = 0;
    while (at < value.len) : (at += 1) {
        const c = value[at];
        if ((c < 0x20 and c != '\t') or c == 0x7f) return false;
        if (c == 0xc2 and at + 1 < value.len and value[at + 1] >= 0x80 and value[at + 1] <= 0x9f) return false;
    }
    return true;
}

/// The entries with each `api_key_env` looked up in `environ_map`. Called
/// before the tool environment is scrubbed of those names, so the keys are
/// read from the run's real environment and only the copy here survives.
pub fn withKeys(arena: std.mem.Allocator, environ_map: *const std.process.Environ.Map, entries: []const Entry) ![]Entry {
    const out = try arena.dupe(Entry, entries);
    for (out) |*entry| {
        if (entry.api_key_env.len == 0) continue;
        const value = net.trimEnvValue(environ_map.get(entry.api_key_env) orelse continue);
        entry.api_key = try arena.dupe(u8, value);
    }
    return out;
}

/// The line for a key variable the environment holds no value for, or null
/// when the entry names no variable or carries a key. An unset, an empty and a
/// whitespace-only variable are the same case here, because `withKeys` trims
/// and leaves all three as no key.
///
/// The line is a note rather than a refusal: the server may be one that
/// answers without a key, and dropping it would cost the run tools the model
/// could have called. What it buys is that a server connected with less than
/// its table asked for says so at startup, where a reader is looking, rather
/// than at the first call a turn later.
fn missingKeyNote(arena: std.mem.Allocator, entry: Entry) ?[]const u8 {
    if (entry.api_key.len != 0 or entry.api_key_env.len == 0) return null;
    return arena.print("microagent: MCP server {s}: {s} is not set in the environment, so the server is connected without the key it names\n", .{
        chat.safeTextAll(arena, entry.name), chat.safeTextAll(arena, entry.api_key_env),
    }) catch null;
}

/// Whether a name can be half of an exposed tool name: the letters, digits,
/// dash and underscore a tool name may hold, with no `__` in it, because
/// that pair is what separates the three parts of an exposed name. The config
/// reader holds a server's name to the same rule, since it is half of every
/// name that server's tools are offered under.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    if (std.mem.indexOf(u8, name, "__") != null) return false;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
        if (!ok) return false;
    }
    return true;
}

/// The client's trust store, populated before any handshake runs in
/// parallel. `std.http.Client` fills an empty one on the first TLS request:
/// it checks `now` under a shared lock, rescans outside any lock, then sets
/// `now` and swaps the bundle under the exclusive lock — and the connection
/// that follows reads `now` holding no lock at all. Two handshakes racing
/// that first fill can therefore read a torn multi-word timestamp while the
/// other writes it, and both pay a full system-store rescan. Filling it
/// here, on this thread, leaves every parallel request on the locked fast
/// path. A store that cannot be scanned stays empty, and each request then
/// fails the way it would have without the pre-warm.
fn ensureCaBundle(io: Io, client: *std.http.Client) void {
    if (std.http.Client.disable_tls) return;
    client.ca_bundle_lock.lockSharedUncancelable(io);
    const filled = client.now != null;
    client.ca_bundle_lock.unlockShared(io);
    if (filled) return;
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = Io.Clock.real.now(io);
    bundle.rescan(client.allocator, io, now) catch return;
    client.ca_bundle_lock.lockUncancelable(io);
    defer client.ca_bundle_lock.unlock(io);
    if (client.now == null) {
        client.now = now;
        std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
    }
}

/// Connects to every server the config declared, in the order the tables
/// appeared. An entry that cannot run, or that fails its handshake, is said on
/// stderr and skipped, because a server the operator wrote down and this run
/// does not connect to is a silent no-op otherwise. A remote entry is spoken to
/// through `client`, the run's own, which already trusts the CA bundle.
pub fn connect(
    io: Io,
    run_arena: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    client: *std.http.Client,
    entries: []const Entry,
    client_version: []const u8,
) Servers {
    var locked: chat.LockedArena = .{ .io = io, .inner = run_arena };
    const arena = locked.allocator();
    // A server's kept bytes are written from this same locked arena during
    // the parallel handshakes below, not from the bare run arena: several
    // handshakes run at once, and each allocates its `last_error` and session
    // id from `run_arena` while it runs. An arena grown from two workers at
    // once hands the same bytes to both, so one server's error line comes
    // back as another's. The adapter lives on this frame until every
    // handshake joins, and kept servers are re-pointed at the bare arena
    // below, on the serial path that follows.
    const shared_arena = arena;
    // Every local server is started before any of them is asked to initialize.
    // What a handshake mostly waits for is the server's own boot -- `npx`
    // resolving a package, a node or python interpreter coming up -- and that
    // is the server's work, not a message the client is waiting on. Started
    // one at a time, N servers cost the sum of their boot times before the run
    // can send its first request; started together, they cost the slowest one.
    var spawned: std.ArrayList(Server) = .empty;
    for (entries) |entry| {
        if (entry.url.len != 0) openRemote(io, arena, client, entry, client_version, &spawned) else spawnOne(io, arena, environ_map, entry, &spawned);
    }
    // Servers built above carry `arena` as their kept-bytes allocator; give
    // the parallel handshakes the locked spelling of that same arena, so
    // their `run_arena` allocations are serialized too.
    for (spawned.items) |*server| server.run_arena = shared_arena;

    // The remote handshakes are round trips over the network, so each runs as
    // its own task and they cost the slowest one, not the sum. The local ones
    // are handshaken on this thread while those are in flight. Each task owns
    // one server and one slot of `ready`; the tool list, the notes and which
    // server answers for a name still follow the order the file wrote, because
    // the results are read back in that order once every task has finished.
    // Every server is reaped and the run carries on with none, which is the
    // same thing this function does with a server it cannot start. The line
    // says so, because a run with no MCP tools at all and nothing on stderr is
    // a run whose operator cannot tell from a missing config.
    const ready = arena.alloc(bool, spawned.items.len) catch |err| {
        for (spawned.items) |*server| server.reap(io);
        net.note(io, arena, "microagent: the {d} configured MCP server(s) could not be connected ({s}); none of them is in this run\n", .{ spawned.items.len, @errorName(err) });
        return .{ .items = &.{} };
    };
    @memset(ready, false);
    // One thread fills the shared client's trust store before the parallel
    // handshakes below race its first TLS request (see `ensureCaBundle`).
    // Only HTTPS endpoints need the CA bundle: plain `http://` servers never
    // perform TLS, so skipping `ensureCaBundle` avoids reading and parsing
    // `/etc/ssl/certs/ca-certificates.crt` on local HTTP MCP runs.
    for (spawned.items) |*server| {
        if (server.transport == .http and std.ascii.eqlIgnoreCase(server.transport.http.uri.scheme, "https")) {
            ensureCaBundle(io, client);
            break;
        }
    }
    var non_lazy_http_count: usize = 0;
    var stdio_count: usize = 0;
    for (spawned.items) |*server| {
        switch (server.transport) {
            .http => if (!server.lazy) {
                non_lazy_http_count += 1;
            },
            .stdio => stdio_count += 1,
        }
    }
    const inline_remote = non_lazy_http_count == 1 and stdio_count == 0;
    var remote: Io.Group = .init;
    defer remote.cancel(io);
    for (spawned.items, ready) |*server, *ok| {
        if (server.transport != .http) continue;
        // A preset with no key was already given its tools from the table in
        // this binary, so there is nothing to ask it yet: the first call to one
        // of them runs the handshake. Every other remote server is unknown
        // until it answers.
        if (server.lazy) {
            ok.* = true;
            continue;
        }
        if (inline_remote) {
            handshakeInto(io, arena, server, client_version, ok);
        } else {
            // Without a thread to run it on, the handshake runs here instead.
            remote.concurrent(io, handshakeInto, .{ io, arena, server, client_version, ok }) catch handshakeInto(io, arena, server, client_version, ok);
        }
    }
    for (spawned.items, ready) |*server, *ok| {
        if (server.transport == .http) continue;
        handshakeInto(io, arena, server, client_version, ok);
    }
    // A cancelation here ends the tasks, and a task that did not finish left
    // its slot false, so its server is skipped below. The cancelled tasks
    // are joined before any slot is read: a task that had not reached a
    // cancellation point when `cancel` returned is still writing its server
    // and its ready slot, and the loop below reads both (and reaps, and
    // copies) as if joined. `await` on an already-cancelled io reports the
    // cancellation again, so retry until it joins or the tasks are done.
    if (non_lazy_http_count > 0 and !inline_remote) {
        remote.await(io) catch {
            remote.cancel(io);
            var joined = false;
            while (!joined) {
                remote.await(io) catch |err| {
                    if (err != error.Canceled) joined = true;
                    continue;
                };
                joined = true;
            }
        };
    }

    var connected: std.ArrayList(Server) = .empty;
    for (spawned.items, ready) |*server, ok| {
        // The temporary adapter cannot outlive connect(). All remote tasks
        // are joined now, and later calls dispatch serially.
        server.run_arena = run_arena;
        if (!ok) {
            // A handshake that gave up before it could record why leaves the
            // field empty, and a line reading "server X: ; it is skipped"
            // names the server without saying one word about what stopped it.
            // The wording is the one the lazy handshake's own refusal uses.
            net.note(io, arena, "microagent: MCP server {s}: {s}; it is skipped\n", .{
                chat.safeTextAll(arena, server.name),
                if (server.last_error.len != 0) server.last_error else "no answer",
            });
            server.reap(io);
            continue;
        }
        connected.append(arena, server.*) catch |err| {
            net.note(io, arena, "microagent: MCP server {s}: it could not be recorded ({s}); it is stopped and skipped\n", .{
                chat.safeTextAll(arena, server.name), @errorName(err),
            });
            server.reap(io);
        };
    }
    return .{ .items = connected.items };
}

test "ensureCaBundle fills an empty client trust store once, before parallel handshakes" {
    // The parallel handshakes share one http client. Its first TLS request
    // would fill the store from several workers at once — rescanning outside
    // the lock, then publishing `now` under it while another worker's
    // connection reads that timestamp holding no lock — so `connect` fills
    // it on one thread first. This pins the fill itself: a fresh client has
    // no store, and after the call it has one, with `now` set, which is the
    // state every later request reads under the shared lock.
    const io = std.testing.io;
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    if (std.http.Client.disable_tls) return;
    try std.testing.expect(client.now == null);
    ensureCaBundle(io, &client);
    try std.testing.expect(client.now != null);
    try std.testing.expect(client.ca_bundle.map.count() > 0);
    // A second call is the fast path: the store it filled stands.
    const filled_at = client.now.?;
    ensureCaBundle(io, &client);
    try std.testing.expectEqual(filled_at.nanoseconds, client.now.?.nanoseconds);
}

/// `handshake`, with the answer stored where a task can leave it.
fn handshakeInto(io: Io, arena: std.mem.Allocator, server: *Server, client_version: []const u8, ok: *bool) void {
    ok.* = handshake(io, arena, server, client_version, .none);
}

test "concurrent handshakes allocate distinct buffers from a shared run arena" {
    const io = std.testing.io;
    // Pause backing allocations to expose simultaneous arena growth even on
    // a host where each worker could otherwise finish in one scheduler slice.
    const Backing = struct {
        io: Io,
        active: std.atomic.Value(u32) = .init(0),
        overlapped: std.atomic.Value(bool) = .init(false),
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.active.fetchAdd(1, .acq_rel) != 0) self.overlapped.store(true, .release);
            defer _ = self.active.fetchSub(1, .acq_rel);
            net.durationMs(1).sleep(self.io) catch {};
            return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
        }
        fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            std.testing.allocator.rawFree(memory, alignment, ret_addr);
        }
    };
    var backing: Backing = .{ .io = io };
    var state = std.heap.ArenaAllocator.init(backing.allocator());
    defer state.deinit();
    var locked: chat.LockedArena = .{ .io = io, .inner = state.allocator() };
    var buffers: [4][128][]u8 = undefined;
    var gate: Io.Event = .unset;
    const Worker = struct {
        fn fill(io_: Io, gate_: *Io.Event, allocator: std.mem.Allocator, output: *[128][]u8, marker: u8) void {
            gate_.wait(io_) catch return;
            for (output) |*slot| {
                slot.* = allocator.alloc(u8, 8192) catch @panic("test allocation failed");
                @memset(slot.*, marker);
            }
        }
    };
    var tasks: Io.Group = .init;
    defer tasks.cancel(io);
    for (&buffers, 0..) |*output, index|
        try tasks.concurrent(io, Worker.fill, .{ io, &gate, locked.allocator(), output, @as(u8, @intCast(index + 1)) });
    gate.set(io);
    try tasks.await(io);
    try std.testing.expect(!backing.overlapped.load(.acquire));
    for (buffers, 0..) |output, index| {
        for (output) |bytes|
            try std.testing.expect(std.mem.allEqual(u8, bytes, @intCast(index + 1)));
    }
}

test "MCP commands and arguments refuse embedded NUL before spawning" {
    const io = std.testing.io;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var env: std.process.Environ.Map = .init(arena);
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    for ([_]bool{ true, false }) |bad_command| {
        const name = if (bad_command) "command" else "argument";
        const marker = try std.fs.path.join(arena, &.{ root, name });
        const arg = if (bad_command) marker else try std.mem.concat(arena, u8, &.{ marker, "\x00ignored" });
        var servers = connect(io, arena, &env, &client, &.{.{
            .name = name,
            .command = if (bad_command) "/usr/bin/touch\x00ignored" else "/usr/bin/touch",
            .args = &.{arg},
        }}, "test");
        defer servers.shutdown(io);
        try std.testing.expectEqual(@as(usize, 0), servers.items.len);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, name, .{}));
    }
}

test "concurrent jobs run exactly once and match the inline result byte for byte" {
    // The remote-handshake fork in `connect` runs each job on a pool thread
    // when the io has threads and inline otherwise (`remote.concurrent(...)
    // catch handshakeInto(...)`). Both shapes owe the same answer: every job
    // exactly once, and bytes identical to the one-thread form, read back in
    // the order the jobs were submitted, not completion order. A job dropped
    // or run twice shows up as a wrong count; a slot written from the wrong
    // job shows up as bytes that differ from the inline reference. Batch
    // sizes cover fewer jobs than workers (1), a pair, and more jobs than
    // workers (17), so a pool that drops or repeats the tail of a batch
    // fails here rather than in a run. Each job holds itself "active" for a
    // few milliseconds, so a multi-job batch on a multi-CPU machine must
    // show two jobs active at once: without that, every assertion below
    // would also pass if the pool silently fell back to running the jobs
    // one at a time on this thread, comparing the one-thread code with
    // itself.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cpu_count = std.Thread.getCpuCount() catch 1;

    const Job = struct {
        fn run(io_: Io, gate_: *Io.Event, m: u8, runs_: *std.atomic.Value(u32), active: *std.atomic.Value(u32), max_active: *std.atomic.Value(u32), out: []u8) void {
            gate_.wait(io_) catch return;
            _ = runs_.fetchAdd(1, .acq_rel);
            const now = active.fetchAdd(1, .acq_rel) + 1;
            var seen = max_active.load(.acquire);
            while (now > seen) {
                if (max_active.cmpxchgWeak(seen, now, .acq_rel, .acquire)) |prev| {
                    seen = prev;
                    continue;
                }
                break;
            }
            net.durationMs(20).sleep(io_) catch {};
            _ = active.fetchSub(1, .acq_rel);
            for (out, 0..) |*byte, at| byte.* = m +% @as(u8, @intCast(at % 251));
        }
    };
    for ([_]usize{ 1, 2, 5, 17 }) |count| {
        var gate: Io.Event = .unset;
        const runs = try gpa.alloc(std.atomic.Value(u32), count);
        defer gpa.free(runs);
        for (runs) |*counter| counter.* = .init(0);
        var active: std.atomic.Value(u32) = .init(0);
        var max_active: std.atomic.Value(u32) = .init(0);
        const threaded_out = try gpa.alloc([64]u8, count);
        defer gpa.free(threaded_out);
        for (threaded_out) |*slot| @memset(slot, 0xaa);
        var group: Io.Group = .init;
        defer group.cancel(io);
        for (threaded_out, runs, 0..) |*out, *counter, index| {
            try group.concurrent(io, Job.run, .{ io, &gate, @as(u8, @intCast(index + 1)), counter, &active, &max_active, out });
        }
        gate.set(io);
        try group.await(io);
        for (runs) |*counter| try std.testing.expectEqual(@as(u32, 1), counter.load(.acquire));
        if (count > 1 and cpu_count > 1)
            try std.testing.expect(max_active.load(.acquire) >= 2);

        // Inline reference: the same job body on this thread, no pool.
        // Threaded slots were pre-filled with 0xaa, so a slot no job wrote,
        // or a write past its slot, shows as bytes that differ from this
        // reference.
        const inline_out = try gpa.alloc([64]u8, count);
        defer gpa.free(inline_out);
        for (inline_out) |*slot| @memset(slot, 0xaa);
        const inline_runs = try gpa.alloc(std.atomic.Value(u32), count);
        defer gpa.free(inline_runs);
        for (inline_runs) |*counter| counter.* = .init(0);
        for (inline_out, inline_runs, 0..) |*out, *counter, index| {
            Job.run(io, &gate, @as(u8, @intCast(index + 1)), counter, &active, &max_active, out);
        }
        for (inline_runs) |*counter| try std.testing.expectEqual(@as(u32, 1), counter.load(.acquire));
        for (threaded_out, inline_out) |*got_slot, *want_slot| try std.testing.expectEqualSlices(u8, want_slot, got_slot);
    }
}

test "a refused concurrent handshake runs inline exactly once, byte for byte" {
    // `connect` forks each remote handshake with `remote.concurrent(...)
    // catch handshakeInto(...)`: when the pool refuses a job mid-batch --
    // its concurrent limit reached, or no thread to run it on -- that job
    // runs inline on this thread while the accepted ones are already in
    // flight. The mixed batch owes the same answer as the all-threaded
    // batch above: every job exactly once (a refused job is not queued, so
    // the catch is its only run; an accepted job must not also run inline),
    // pre-filled slots fully overwritten, and bytes identical to the
    // one-thread form read back in submission order. A limit of two makes
    // the refusal deterministic: the third job on can only be refused
    // while the first two hold their slots behind the gate, so the batch
    // provably mixes both shapes rather than falling back wholesale, which
    // would compare the one-thread code with itself.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(2) });
    defer threaded.deinit();
    const io = threaded.io();

    const Job = struct {
        fn run(io_: Io, gate_: *Io.Event, m: u8, runs_: *std.atomic.Value(u32), out: []u8) void {
            gate_.wait(io_) catch return;
            _ = runs_.fetchAdd(1, .acq_rel);
            for (out, 0..) |*byte, at| byte.* = m +% @as(u8, @intCast(at % 251));
        }
    };
    const count = 5;
    // Two gates: `gate` holds the accepted jobs behind the limit, while
    // `open_gate` is already set for the inline fallback -- a refused job
    // runs on this thread in the catch, so waiting on the shut gate there
    // would park the submitter before it could ever open it (the real
    // handshake has no such gate; it runs to completion inline).
    var gate: Io.Event = .unset;
    var open_gate: Io.Event = .unset;
    open_gate.set(io);
    const runs = try gpa.alloc(std.atomic.Value(u32), count);
    defer gpa.free(runs);
    for (runs) |*counter| counter.* = .init(0);
    const mixed_out = try gpa.alloc([64]u8, count);
    defer gpa.free(mixed_out);
    for (mixed_out) |*slot| @memset(slot, 0xaa);
    var group: Io.Group = .init;
    defer group.cancel(io);
    var refused: usize = 0;
    for (mixed_out, runs, 0..) |*out, *counter, index| {
        group.concurrent(io, Job.run, .{ io, &gate, @as(u8, @intCast(index + 1)), counter, out }) catch {
            refused += 1;
            Job.run(io, &open_gate, @as(u8, @intCast(index + 1)), counter, out);
        };
    }
    // The gate is still shut, so no accepted job can have freed its slot:
    // every refusal past the limit is a job `connect` would run inline.
    try std.testing.expectEqual(@as(usize, count - 2), refused);
    gate.set(io);
    try group.await(io);
    for (runs) |*counter| try std.testing.expectEqual(@as(u32, 1), counter.load(.acquire));

    // Inline reference: the same job body on this thread, no pool. Slots
    // were pre-filled with 0xaa, so a slot no job wrote -- an accepted job
    // lost, a refused job neither queued nor run inline -- shows as bytes
    // that differ from this reference rather than passing over stale data.
    var set_gate: Io.Event = .unset;
    set_gate.set(io);
    const inline_out = try gpa.alloc([64]u8, count);
    defer gpa.free(inline_out);
    for (inline_out) |*slot| @memset(slot, 0xaa);
    const inline_runs = try gpa.alloc(std.atomic.Value(u32), count);
    defer gpa.free(inline_runs);
    for (inline_runs) |*counter| counter.* = .init(0);
    for (inline_out, inline_runs, 0..) |*out, *counter, index| {
        Job.run(io, &set_gate, @as(u8, @intCast(index + 1)), counter, out);
    }
    for (mixed_out, inline_out) |*got_slot, *want_slot| try std.testing.expectEqualSlices(u8, want_slot, got_slot);
}

test "concurrent handshakes each keep their own tool table on the shared run arena" {
    // The rest of this file connects through `std.testing.io`, which has no
    // threads, so `Group.concurrent` refuses and every remote handshake runs
    // inline instead. That leaves the one path where several servers share the
    // run arena untested: an arena grown from two handshakes at once hands the
    // same bytes to both when its bookkeeping is not serialized, and each
    // server's tool table comes back as the other server's name. Four loopback
    // servers over a threaded io is the run's own shape, and the tool table is
    // read back by exposed name because that is the string every server writes
    // differently.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const count = 4;
    const fakes = try gpa.alloc(*FakeMcp, count);
    defer gpa.free(fakes);
    for (fakes) |*slot| slot.* = try FakeMcp.start(gpa, io, .normal);
    defer for (fakes) |fake| fake.finish();

    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    var env: std.process.Environ.Map = .init(state.allocator());
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const arena = state.allocator();
    const entries = try arena.alloc(Entry, count);
    for (entries, fakes, 0..) |*entry, fake, index| {
        entry.* = .{ .name = try arena.print("fake{d}", .{index}) };
        entry.url = try fake.url(arena);
    }
    var servers = connect(io, arena, &env, &client, entries, "test");
    defer servers.shutdown(io);

    try std.testing.expectEqual(count, servers.items.len);
    for (entries) |entry| {
        // Every server named its own tool `echo`, so a table that crossed
        // servers resolves under the wrong exposed name, or not at all.
        const exposed = try arena.print("mcp__{s}__echo", .{entry.name});
        const resolved = servers.resolve(exposed) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(entry.name, resolved.server.name);
        try std.testing.expectEqualStrings("pong", try Servers.call(io, arena, resolved, "{\"text\":\"hi\"}", net.durationMs(10_000)));
    }
}

/// Records a remote server. Nothing is sent yet: the handshake runs later,
/// over the whole list. An entry whose url or key cannot be used is named and
/// left out, the reasons never quoting the url, which may carry a token in its
/// query, or the key.
fn openRemote(
    io: Io,
    arena: std.mem.Allocator,
    client: *std.http.Client,
    entry: Entry,
    client_version: []const u8,
    out: *std.ArrayList(Server),
) void {
    const shown = chat.safeTextAll(arena, entry.name);
    const uri = std.Uri.parse(entry.url) catch null;
    if (uri == null or !validUrlParsed(entry.url, uri.?)) {
        net.note(io, arena, "microagent: MCP server {s}: the url is not https, or http on this machine; it is skipped\n", .{shown});
        return;
    }
    // The key is written into a header line, so a byte that ends the line would
    // split the request.
    if (net.hasHeaderControlBytes(entry.api_key)) {
        net.note(io, arena, "microagent: MCP server {s}: the key in {s} holds a control character; it is skipped\n", .{ shown, chat.safeTextAll(arena, entry.api_key_env) });
        return;
    }
    // A `api_key_env` the environment does not answer is the one way this entry
    // is connected with less than the file asked for, and nothing else names
    // it: a server whose tools are not in the table is connected without a
    // handshake, so the request that would be refused comes at the first tool
    // call, a turn into the run, as a 401 from a server the model was offered
    // by name. The variable is the operator's own spelling of where the key
    // comes from, so it is named here, at the only place a reader of the
    // startup output is still looking.
    if (missingKeyNote(arena, entry)) |msg| net.note(io, arena, "{s}", .{msg});
    // Every way this can leave an entry out says so, the way the two above do:
    // an entry the operator wrote down and this run drops without a line reads
    // from outside as a server that was never configured.
    const key_value = if (entry.api_key.len == 0)
        ""
    else if (std.ascii.eqlIgnoreCase(entry.api_key_header, default_key_header))
        arena.print("Bearer {s}", .{entry.api_key}) catch |err| {
            net.note(io, arena, "microagent: MCP server {s}: the key in {s} could not be prepared for the request ({s}); it is skipped\n", .{
                shown, chat.safeTextAll(arena, entry.api_key_env), @errorName(err),
            });
            return;
        }
    else
        entry.api_key;
    var server: Server = .{
        .name = entry.name,
        .run_arena = arena,
        .transport = .{ .http = .{
            .client = client,
            .uri = uri.?,
            .key_header = entry.api_key_header,
            .key_value = key_value,
            .headers = entry.headers,
            .timeout_ms = @as(u64, entry.timeout_s) * std.time.ms_per_s,
        } },
        .tools = &.{},
    };
    // A keyless preset is offered from the table this binary carries: no
    // request is made for it now, and the first call to one of its tools is
    // where it is asked to initialize. That is what keeps four public servers
    // off the path between the process and its first provider request. False
    // is the ordinary answer for a host this binary carries no table for, and
    // such a server is handshaken before its first use instead; an error is
    // not ordinary, so it is named rather than read as the same thing.
    if (entry.api_key.len == 0) {
        _ = fillPresetTools(io, arena, &server, client_version) catch |err| blk: {
            net.note(io, arena, "microagent: MCP server {s}: its tools could not be prepared ({s}); it will use a server handshake instead\n", .{
                shown, @errorName(err),
            });
            break :blk false;
        };
    }
    out.append(arena, server) catch |err| {
        net.note(io, arena, "microagent: MCP server {s}: it could not be recorded ({s}); it is skipped\n", .{ shown, @errorName(err) });
    };
}

/// Starts one server and records it, whether or not it will answer: the
/// handshake runs later, over the whole list, so one server's boot overlaps
/// the next one's. A server that cannot be spawned is named and left out.
fn spawnOne(
    io: Io,
    arena: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
    entry: Entry,
    out: *std.ArrayList(Server),
) void {
    const shown = chat.safeTextAll(arena, entry.name);
    if (std.mem.indexOfScalar(u8, entry.command, 0) != null)
        return skipped(io, arena, shown, "its command contains a NUL byte", error.InvalidArguments);
    for (entry.args) |arg| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null)
            return skipped(io, arena, shown, "an argument contains a NUL byte", error.InvalidArguments);
    }
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(arena, entry.command) catch |err| return skipped(io, arena, shown, "its command line could not be built", err);
    argv.appendSlice(arena, entry.args) catch |err| return skipped(io, arena, shown, "its command line could not be built", err);

    // The server inherits the scrubbed environment the tool children get --
    // the provider key is not in it -- plus whatever the entry names, which is
    // how a server is handed its own configuration. When the entry declares no
    // overrides, pass the scrubbed map directly without cloning it.
    var cloned_env: std.process.Environ.Map = undefined;
    const spawn_env: *const std.process.Environ.Map = if (entry.env.len == 0) environ_map else blk: {
        cloned_env = .init(arena);
        var it = environ_map.iterator();
        while (it.next()) |pair| cloned_env.put(pair.key_ptr.*, pair.value_ptr.*) catch |err|
            return skipped(io, arena, shown, "the environment it would inherit could not be built", err);
        for (entry.env) |pair| cloned_env.put(pair[0], pair[1]) catch |err|
            return skipped(io, arena, shown, "the environment it names could not be built", err);
        break :blk &cloned_env;
    };

    const child = std.process.spawn(io, .{
        .argv = argv.items,
        // Its own group, so the whole tree is signalled on the way out the way
        // every other child this program spawns is.
        .pgid = 0,
        .stdin = .pipe,
        .stdout = .pipe,
        // Piped and drained (`drainStderr`): it is where an MCP server
        // writes its own diagnostics, and inheriting it put a hostile or
        // compromised server's escape sequences on the operator's terminal
        // unescaped, the one untrusted byte path this program did not scrub.
        .stderr = .pipe,
        .environ_map = spawn_env,
    }) catch |err| {
        net.note(io, arena, "microagent: MCP server {s}: cannot run {s}: {s}; it is skipped\n", .{ shown, chat.safeTextAll(arena, entry.command), @errorName(err) });
        return;
    };

    const pgid: std.posix.pid_t = @intCast(child.id.?);
    var server: Server = .{
        .name = entry.name,
        .run_arena = arena,
        .transport = .{ .stdio = .{
            .child = child,
            .pgid = pgid,
            .to_server = child.stdin.?,
            .from_server = child.stdout.?,
        } },
        .tools = &.{},
    };
    // Drain before anything can write a pipeful: a server that logs at
    // startup blocks on a full pipe if nobody reads it, which reads as a
    // handshake timeout rather than as its own diagnostics. A thread that
    // cannot start costs the server its diagnostics, not the run, and the
    // honest fallback is to name it and stop the server rather than leave
    // it blocking on its own logging with a pipe nobody reads.
    server.transport.stdio.stderr_thread = std.Thread.spawn(.{}, Server.drainStderr, .{ io, child.stderr.? }) catch |err| {
        net.note(io, arena, "microagent: MCP server {s}: its diagnostics could not be drained ({s}); it is stopped and skipped\n", .{ shown, @errorName(err) });
        server.reap(io);
        return;
    };
    // Published for the interrupt handler, for the same reason a tool call's
    // child is: a server leads its own process group, so the terminal's Ctrl+C
    // never reaches it, and the `std.process.exit` the handler runs skips the
    // `shutdown` that would have stopped it. A server the table cannot hold is
    // stopped here rather than left outside the handler.
    if (!tool_mod.publishChildGroup(pgid)) {
        net.note(io, arena, "microagent: MCP server {s}: this run already tracks as many child process groups as it can; it is stopped and skipped\n", .{shown});
        server.reap(io);
        return;
    }
    out.append(arena, server) catch |err| {
        net.note(io, arena, "microagent: MCP server {s}: it could not be recorded ({s}); it is stopped and skipped\n", .{ shown, @errorName(err) });
        server.reap(io);
    };
}

/// Why a server was not started, named the way every other skipped server is:
/// a line on stderr, so an entry the operator wrote down does not read from
/// outside as one that was never configured.
fn skipped(io: Io, arena: std.mem.Allocator, shown: []const u8, what: []const u8, err: anyerror) void {
    net.note(io, arena, "microagent: MCP server {s}: {s} ({s}); it is skipped\n", .{ shown, what, @errorName(err) });
}

/// The three frames a usable connection is made of: `initialize`, the
/// initialized notification, and `tools/list`. False with `server.last_error`
/// set when any of them fails.
fn handshake(io: Io, arena: std.mem.Allocator, server: *Server, client_version: []const u8, limit: Io.Timeout) bool {
    var duration = net.durationMs(handshake_timeout_ms).duration;
    if (limit.toDurationFromNow(io)) |left| {
        duration.raw.nanoseconds = @min(duration.raw.nanoseconds, left.raw.nanoseconds);
        duration.clock = left.clock;
    }
    const timeout = (Io.Timeout{ .duration = duration }).toDeadline(io);
    // Both answers are parsed here and nothing but the tool table survives
    // them, so they are parsed in an arena that is handed back at the end of
    // the handshake rather than in the run's. A megabyte of schema text turns
    // into several megabytes of parsed values, and the run does not read any
    // of them: it copies the schema bytes into the request as they came.
    var scratch_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    // The version is this build's own, from build.zig.zon: it holds no byte
    // that needs escaping in a JSON string, so it is written as it is.
    const wire_version = switch (server.transport) {
        .stdio => protocol_version,
        .http => http_protocol_version,
    };
    var params_buf: [256]u8 = undefined;
    const init_params = std.mem.print(&params_buf, "{{\"protocolVersion\":\"{s}\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"microagent\",\"version\":\"{s}\"}}}}", .{
        wire_version,
        client_version,
    }) catch "{\"protocolVersion\":\"" ++ protocol_version ++ "\",\"capabilities\":{},\"clientInfo\":{\"name\":\"microagent\"}}";
    const initialized = server.request(io, scratch, "initialize", init_params, timeout) catch return false;
    if (initialized != .object) {
        server.last_error = "initialize answered with no result object";
        return false;
    }
    const selected = chat.str(initialized.object.get("protocolVersion")) orelse {
        server.last_error = "initialize answered without a protocol version string";
        return false;
    };
    // Keep a constant, not the parsed string: the handshake's scratch arena
    // is freed before the next request. Unknown revisions cannot be assumed
    // to use this lifecycle, and a server value must never become a header.
    const negotiated = for ([_][]const u8{ protocol_version, http_protocol_version, "2024-11-05", "2025-11-25" }) |supported| {
        const supported_http = std.mem.eql(u8, supported, protocol_version) or std.mem.eql(u8, supported, http_protocol_version);
        if (std.mem.eql(u8, selected, supported) and (server.transport == .stdio or supported_http)) break supported;
    } else {
        server.last_error = "initialize selected an unsupported protocol version";
        return false;
    };
    switch (server.transport) {
        .http => |*http| http.negotiated_version = negotiated,
        .stdio => {},
    }
    server.send(io, arena, null, "notifications/initialized", "", timeout) catch return false;
    // The tool table is read on every later turn and by every request's
    // schema, so it is built from the run's allocator rather than from the
    // arena this handshake was handed: on a preset that first call arrives
    // with a turn's arena, and that arena is reset at the top of the next turn.
    publishTools(server, readTools(io, scratch, server, timeout) catch |err| {
        switch (err) {
            error.InvalidToolCatalog, error.InvalidToolCursor, error.RepeatedToolCursor, error.ToolCatalogTooLarge => server.last_error = @errorName(err),
            else => if (server.last_error.len == 0) {
                server.last_error = @errorName(err);
            },
        }
        return false;
    });
    return true;
}

/// Read every tools/list page under the handshake's original deadline and
/// one catalog allowance. Only copied tool metadata and cursors survive a page.
fn readTools(io: Io, scratch: std.mem.Allocator, server: *Server, timeout: Io.Timeout) ![]const Tool {
    var page_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer page_state.deinit();
    var found: std.ArrayList(Tool) = .empty;
    var names: std.StringHashMap(void) = .init(scratch);
    defer names.deinit();
    var cursors: std.StringHashMap(void) = .init(scratch);
    defer cursors.deinit();
    var params: Io.Writer.Allocating = .init(scratch);
    defer params.deinit();
    var used: u64 = 0;
    while (true) {
        _ = page_state.reset(.retain_capacity);
        const page = page_state.allocator();
        const listed = try server.request(io, page, "tools/list", params.written(), timeout);
        if (listed != .object or (listed.object.get("tools") orelse return error.InvalidToolCatalog) != .array)
            return error.InvalidToolCatalog;
        // The catalog allowance is bounded directly from the raw wire byte
        // length of the response's `"result"` value captured during frame
        // scanning, avoiding re-stringifying the entire parsed tools/list DOM.
        const page_bytes: u64 = server.last_result_bytes;
        if (page_bytes > max_frame_bytes - used) return error.ToolCatalogTooLarge;
        used += page_bytes;
        const tools = buildTools(io, server.run_arena, page, server, listed) orelse return error.InvalidToolCatalog;
        for (tools) |tool| {
            if ((try names.getOrPut(tool.name)).found_existing) continue;
            try found.append(server.run_arena, tool);
        }
        const next = listed.object.get("nextCursor") orelse {
            chat.sortByKey(Tool, "exposed", found.items);
            return found.items;
        };
        const cursor = chat.str(next) orelse return error.InvalidToolCursor;
        const seen = try cursors.getOrPut(cursor);
        if (seen.found_existing) return error.RepeatedToolCursor;
        seen.key_ptr.* = try scratch.dupe(u8, cursor);
        params.clearRetainingCapacity();
        try params.writer.writeAll("{\"cursor\":");
        try chat.writeJsonString(&params.writer, cursor);
        try params.writer.writeAll("}");
    }
}

/// The tool table a `tools/list` result turns into, in the order the server
/// listed them. Null when the answer is not a result object or an allocation
/// failed, which the caller cannot tell apart and reports the same way.
///
/// Split out of `handshake` because it is the one step of the connection that
/// turns bytes the server chose into names, descriptions and schemas this run
/// offers the model and sends back on every later turn, and it is the only
/// step that can be handed an answer without a server on the other end.
fn buildTools(io: Io, arena: std.mem.Allocator, scratch: std.mem.Allocator, server: *const Server, listed: std.json.Value) ?[]const Tool {
    const object = switch (listed) {
        .object => |o| o,
        else => return null,
    };
    const tools: []std.json.Value = if (object.get("tools")) |value| switch (value) {
        .array => |a| a.items,
        else => &.{},
    } else &.{};
    var found: std.ArrayList(Tool) = .empty;
    var names: std.StringHashMap(void) = .init(scratch);
    defer names.deinit();
    // Invariant across the loop below: one server, one uri. Hoisting it
    // verbatim keeps every per-tool answer byte-identical. The escaped
    // server name is computed lazily only when a diagnostic note is emitted.
    const server_preset = presetForServer(server);
    var shown_server: ?[]const u8 = null;
    for (tools) |item| {
        const entry = switch (item) {
            .object => |o| o,
            else => continue,
        };
        // The name is the one slice of the answer the tool table keeps, so it
        // is copied out of the arena the answer is parsed in.
        const name = chat.str(entry.get("name")) orelse continue;
        if (!validName(name)) {
            const shown = shown_server orelse blk: {
                const s = chat.safeTextAll(arena, server.name);
                shown_server = s;
                break :blk s;
            };
            net.note(io, arena, "microagent: MCP server {s} offers a tool named {s}, which cannot be spelled in a tool name; it is skipped\n", .{ shown, chat.safeText(arena, name, net.shown_name_bytes) });
            continue;
        }
        // The exposed name is the server's name behind the prefix, so two
        // entries the server listed under one name are one tool offered twice:
        // the request would carry two `function.name` values the model cannot
        // tell apart, and `resolve` would answer only the first for the whole
        // run. The first listing wins, as it does for a name the server
        // spells twice under different schemas.
        if ((names.getOrPut(name) catch return null).found_existing) continue;
        if (found.items.len >= max_tools_per_server) {
            const shown = shown_server orelse blk: {
                const s = chat.safeTextAll(arena, server.name);
                shown_server = s;
                break :blk s;
            };
            net.note(io, arena, "microagent: MCP server {s} offers more than {d} tools; the rest past {d} are skipped\n", .{ shown, max_tools_per_server, max_tools_per_server });
            break;
        }
        const kept_name = arena.dupe(u8, name) catch return null;
        const exposed = exposedToolName(io, arena, server.name, kept_name) catch |err| switch (err) {
            error.NameTooLong => continue,
            else => return null,
        };
        const terse_hit = if (server_preset) |preset| terseForPreset(preset, name) else null;
        if (terse_hit) |terse| {
            const terse_description = presetDescription(arena, terse) catch return null;
            found.append(arena, .{ .name = kept_name, .exposed = exposed, .description = terse_description, .schema = terse.schema }) catch return null;
            continue;
        }
        const description = chat.str(entry.get("description")) orelse "";
        // `schemaJson` serializes into a fixed stack buffer and copies only
        // the exact final bytes once into `arena` (or returns a comptime
        // literal directly for missing/oversized schemas).
        const schema = schemaJson(arena, entry.get("inputSchema")) catch return null;
        found.append(arena, .{
            .name = kept_name,
            .exposed = exposed,
            .description = if (description.len == 0)
                arena.print("MCP tool '{s}' from server '{s}'", .{ name, server.name }) catch return null
            else
                chat.safeText(arena, description, max_mcp_description_bytes),
            .schema = schema,
        }) catch return null;
    }
    return found.items;
}

// The shapes a `tools/list` answer really takes: the empty list, one tool, a
// name the model cannot be handed, a name that is not a string, a schema that
// is not an object, a schema over the ceiling, and an answer that is not the
// shape at all. `std.testing.fuzz` runs this corpus on every `zig build test`,
// and through the fuzzer's mutations when the test binary is built in fuzz
// mode.
const tools_corpus = [_][]const u8{
    \\{"tools":[]}
    \\{"tools":[{"name":"search","description":"Search the web","inputSchema":{"type":"object","properties":{"q":{"type":"string"}},"required":["q"]}}]}
    \\{"tools":[{"name":"read_file","description":"Read a file","inputSchema":{"type":"object"}}]}
    \\{"tools":[{"name":"bad name with spaces","description":"skipped"},{"name":"good","inputSchema":{"type":"object"}}]}
    \\{"tools":[{"name":"has__separator"},{"name":"UPPER.case-ok_1"}]}
    \\{"tools":[{"name":123},{"name":null},{"description":"no name at all"},{"name":"kept","description":42,"inputSchema":"not an object"}]}
    \\{"tools":[{"name":"a","inputSchema":{"type":"object"}},{"name":"b","inputSchema":{"type":"object"}},{"name":"c","inputSchema":{"type":"object"}}]}
    \\{"tools":[{"name":"","description":"empty name"},{"name":"kept2","inputSchema":{"type":"object"}}]}
    \\{"tools":"not an array"}
    \\{"tools":[1,2,3,{"name":"after the scalars"}]}
    \\{"result":{"tools":[{"name":"wrapped","description":"inside a result","inputSchema":{"type":"object"}}]}}
    \\{"tools":[{"name":"nul\u0000name"},{"name":"esc\u001b[31mname","description":"ansi"},{"name":"cjk-名前","description":"日本語の説明"}]}
    \\{"tools":[{"name":"dup"},{"name":"dup"}]}
    \\{}
    \\[],
    \\null,
    \\"",
    \\{"tools":[{"name":"schema_far_too_large","inputSchema":{"type":"object","description":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}]}
    ,
};
const tools_corpus_bom = [_][]const u8{
    chat.bom ++ "{\"tools\":[{\"name\":\"kept\"}]}",
    "{\"tools\":[{\"name\":\"lone\\ud800name\"}]}",
};
const tools_corpus_all = tools_corpus ++ tools_corpus_bom;

test "a fuzzed tools/list answer offers only tools the request can name and carry" {
    try std.testing.fuzz({}, fuzzTools, .{ .corpus = &tools_corpus_all });
}

/// A server's own list, read into the table every later turn sends. The
/// assertions are what a crash-only harness cannot say: the answer decides the
/// names, descriptions and schemas the model is offered, so a table that names
/// a tool twice, offers one whose name cannot be spelled, or carries a schema
/// that is not an object the provider accepts is wrong whether or not it
/// crashed.
fn fuzzTools(_: void, smith: *std.testing.Smith) !void {
    var raw: [32 * 1024]u8 = undefined;
    const bytes: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var server: Server = .{ .name = "srv", .run_arena = arena, .transport = .{ .stdio = undefined }, .tools = &.{} };
    // An answer is a result object, and a fuzzer that only ever produced valid
    // ones would never reach the object/array/string arms below it, so bytes
    // that are not an object are carried as the one member a real answer can
    // hold them in.
    const parsed = server.parseFrame(arena, bytes) catch |err| blk: {
        if (err == error.FrameTooDeep) return;
        var jb = chat.JsonBuf.init(arena);
        const w = jb.writer();
        try w.writeAll("{\"tools\":");
        try chat.writeJsonString(w, bytes);
        try w.writeAll("}");
        break :blk try server.parseFrame(arena, jb.items());
    };

    const built = buildTools(std.testing.io, arena, scratch, &server, parsed) orelse {
        // A non-object answer is refused, and a refusal leaves the table empty
        // rather than holding what a previous connection offered.
        try std.testing.expect(parsed != .object);
        return;
    };

    // Count what the answer offered, so the table can be held to it: a build
    // that drops an entry it should keep loses a tool the server has. A name
    // the answer listed twice is one tool, so it is counted once, as
    // `buildTools` keeps it once.
    var offered_names: std.StringHashMap(void) = .init(arena);
    if (parsed == .object) {
        if (parsed.object.get("tools")) |value| {
            if (value == .array) {
                for (value.array.items) |item| {
                    const entry = switch (item) {
                        .object => |o| o,
                        else => continue,
                    };
                    const name = chat.str(entry.get("name")) orelse continue;
                    if (!validName(name)) continue;
                    if (!exposedNameFits(server.name, name)) continue;
                    try offered_names.put(name, {});
                }
            }
        }
    }
    // Past the per-server count ceiling the first tools stand and the rest
    // are skipped, so the table holds the smaller of the offer and the ceiling.
    try std.testing.expectEqual(@min(offered_names.count(), max_tools_per_server), built.len);

    for (built, 0..) |tool, i| {
        // The half of the exposed name the model calls with, so a `tools/call`
        // built from it reaches the tool the server listed.
        try std.testing.expect(validName(tool.name));
        try std.testing.expect(tool.name.len <= max_name_bytes);
        try std.testing.expect(tool.exposed.len <= max_name_bytes);
        var want: [512]u8 = undefined;
        const exposed = try std.mem.print(&want, tool_prefix ++ "{s}__{s}", .{ server.name, tool.name });
        try std.testing.expectEqualStrings(exposed, tool.exposed);

        // Every schema on the table is copied into the request whole, and a
        // provider refuses an entry whose `parameters` is not an object, so the
        // ceiling and the object-ness are the two things asserted here.
        try std.testing.expect(tool.schema.len > 0);
        try std.testing.expect(tool.schema.len <= max_schema_bytes);
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, scratch, tool.schema, .{});
        try std.testing.expect(schema == .object);

        // A description is read by the model and printed on the operator's
        // terminal, so it is bounded and carries no byte a terminal acts on.
        try std.testing.expect(tool.description.len > 0);
        try std.testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, tool.description, 0x1b));

        // Two entries the model cannot tell apart are one tool called two
        // ways, and the second call lands on whichever the table kept.
        for (built[0..i]) |earlier| try std.testing.expect(!std.mem.eql(u8, earlier.name, tool.name));
    }
}

/// A tool's `inputSchema` as the request carries it: the server's own bytes
/// when they are an object and fit the ceiling, and an object schema that
/// names the omission when they are not. A tool with no schema still has to be
/// callable, and a provider refuses an entry whose `parameters` is not an
/// object, so both replacements are objects.
/// The size is checked on the stringified bytes rather than on the value,
/// because the value is what the server sent and the string is what every
/// later turn of the run pays for.
fn schemaJson(arena: std.mem.Allocator, value: ?std.json.Value) ![]const u8 {
    const v = value orelse return "{\"type\":\"object\"}";
    if (v != .object) return "{\"type\":\"object\"}";
    // Serialized into a capped stack buffer so oversized schemas pay zero
    // arena bytes and kept schemas copy only their exact length into `arena`.
    var stack_buf: [max_schema_bytes + 1]u8 = undefined;
    var writer: Io.Writer = .fixed(&stack_buf);
    std.json.Stringify.value(v, .{}, &writer) catch |err| switch (err) {
        error.WriteFailed => return omitted_schema_json,
    };
    return try arena.dupe(u8, writer.buffered());
}

// Every schema the request can carry is bounded, and a server's own bytes
// reach the request whole below that bound. Both ends are here because a cap
// that only rejects leaves the size it accepts untested, and a reader that cut
// too early would pass a test that only checks the cut.
test "a schema over the ceiling is replaced, and one under it is the server's own" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    // No schema, and one that is not an object, are the empty object schema
    // they were: a tool with nothing to say still has to be callable, and a
    // provider refuses an entry whose `parameters` is not an object.
    try std.testing.expectEqualStrings("{\"type\":\"object\"}", try schemaJson(arena, null));
    try std.testing.expectEqualStrings("{\"type\":\"object\"}", try schemaJson(arena, .null));
    try std.testing.expectEqualStrings("{\"type\":\"object\"}", try schemaJson(arena, .{ .integer = 1 }));

    // A schema the model can use reaches the request as the server wrote it,
    // members in the order the server wrote them: a rewrite that reordered them
    // would be a change to the byte prefix the provider caches on.
    const small = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}
    , .{});
    const kept = try schemaJson(arena, small);
    try std.testing.expectEqualStrings(
        \\{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}
    , kept);

    // And one past the ceiling is the replacement, which is short, is an
    // object a provider accepts, and says the arguments are not described
    // rather than leaving the model to infer them from a tool with no schema.
    var big_state = std.heap.ArenaAllocator.init(gpa);
    defer big_state.deinit();
    const big_arena = big_state.allocator();
    const big = try big_arena.print(
        \\{{"type":"object","properties":{{"s":{{"type":"string","description":"{s}"}}}}}}
    , .{chat.repeat((max_schema_bytes + 1024), "x")});
    const omitted = try schemaJson(arena, try std.json.parseFromSliceLeaky(std.json.Value, big_arena, big, .{}));
    try std.testing.expectEqualStrings(omitted_schema_json, omitted);
    try std.testing.expect(omitted.len < max_schema_bytes);
    // A provider parses `parameters` as an object, so the replacement is one.
    try std.testing.expect(try std.json.parseFromSliceLeaky(std.json.Value, arena, omitted, .{}) == .object);
}

test "a server offering more tools than the ceiling keeps only the first of them" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var listed_buf: std.ArrayList(u8) = .empty;
    defer listed_buf.deinit(gpa);
    try listed_buf.appendSlice(gpa, "{\"tools\":[");
    for (0..max_tools_per_server + 5) |i| {
        if (i != 0) try listed_buf.append(gpa, ',');
        try listed_buf.appendSlice(gpa, try arena.print("{{\"name\":\"tool{d}\",\"inputSchema\":{{\"type\":\"object\"}}}}", .{i}));
    }
    try listed_buf.appendSlice(gpa, "]}");
    const listed = try std.json.parseFromSliceLeaky(std.json.Value, arena, listed_buf.items, .{});

    var server: Server = .{ .name = "srv", .run_arena = arena, .transport = .{ .stdio = undefined }, .tools = &.{} };
    const built = buildTools(std.testing.io, arena, scratch, &server, listed) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, max_tools_per_server), built.len);
    try std.testing.expectEqualStrings("tool0", built[0].name);
    try std.testing.expectEqualStrings("tool127", built[built.len - 1].name);
}

// The fake server the connection tests drive. It answers the three calls a
// handshake and one tool call make, with the ids this client assigns them in
// that order, and it reads its stdin the way a real server does: one line at a
// time until end of stream. `sed` and `jq` are not assumed, so the frame is a
// fixed line rather than an echo of the request.
const fake_server =
    \\while IFS= read -r line; do
    \\  case "$line" in
    \\    *'"method":"initialize"'*)
    \\      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}' ;;
    \\    *'"method":"tools/list"'*)
    \\      printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"echo","description":"Echo text back","inputSchema":{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]}}]}}' ;;
    \\    *'"method":"tools/call"'*)
    \\      printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"pong"}]}}' ;;
    \\  esac
    \\done
;

// The handshake is skipped when it is only half-checked: the schema entry, the
// resolved call and the text that comes back are the three things a connected
// server owes the run, so one test drives all of them through a real child.
test "a configured server is connected, listed and called" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "server.sh", .data = fake_server });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const script = try std.fs.path.join(arena, &.{ base, "server.sh" });

    var env: std.process.Environ.Map = .init(arena);
    const entries = [_]Entry{.{ .name = "fake", .command = "/bin/sh", .args = &.{script} }};
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    var servers = connect(io, arena, &env, &client, &entries, "test");
    defer servers.shutdown(io);

    try std.testing.expectEqual(@as(usize, 1), servers.items.len);
    try std.testing.expectEqual(@as(usize, 1), servers.toolCount());
    try std.testing.expectEqualStrings("mcp__fake__echo", servers.items[0].tools[0].exposed);

    const schema = try servers.toolsJson(arena);
    try std.testing.expect(std.mem.indexOf(u8, schema, "\"name\":\"mcp__fake__echo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, schema, "\"description\":\"Echo text back\"") != null);
    // The server's own inputSchema reaches the request verbatim.
    try std.testing.expect(std.mem.indexOf(u8, schema, "\"required\":[\"text\"]") != null);

    const resolved = servers.resolve("mcp__fake__echo").?;
    try std.testing.expectEqualStrings("echo", resolved.tool.name);
    try std.testing.expect(servers.resolve("mcp__fake__nope") == null);
    try std.testing.expectEqualStrings("pong", try Servers.call(io, arena, resolved, "{\"text\":\"hi\"}", net.durationMs(10_000)));

    // An argument payload that is not JSON is refused here, before it reaches
    // the server as a malformed frame.
    try std.testing.expectEqualStrings("error: tool arguments are not valid JSON", try Servers.call(io, arena, resolved, "{", net.durationMs(10_000)));
}

// Two calls on one server at once must not interleave: `request` assigns the
// id, writes the frame and reads the answer through the shared read-ahead
// buffer as one sequence, so a second call started mid-round-trip would take
// the first call's id and answer. `Servers.call` holds the server's mutex
// for the round trip; this drives two real calls from two threads at the
// same stdio server and both must come back with their own answer.
test "concurrent calls on one server are serialized" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `fake_server` answers with a fixed id per method, which only matches
    // the first call a server takes. This responder echoes the request's
    // own id, so the second serialized call is answered as itself.
    const echo_server =
        \\while IFS= read -r line; do
        \\  id=$(printf '%s\n' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
        \\  case "$line" in
        \\    *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
        \\    *'"method":"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echo text back","inputSchema":{"type":"object","properties":{"text":{"type":"string"}}}}]}}\n' "$id" ;;
        \\    *'"method":"tools/call"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"pong"}]}}\n' "$id" ;;
        \\  esac
        \\done
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "server.sh", .data = echo_server });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const script = try std.fs.path.join(arena, &.{ base, "server.sh" });

    var env: std.process.Environ.Map = .init(arena);
    const entries = [_]Entry{.{ .name = "fake", .command = "/bin/sh", .args = &.{script} }};
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    var servers = connect(io, arena, &env, &client, &entries, "test");
    defer servers.shutdown(io);
    const resolved = servers.resolve("mcp__fake__echo") orelse return error.TestUnexpectedResult;

    const Worker = struct {
        fn run(io_: Io, call_: Servers.Call, slot: *?[]const u8, state_: *std.heap.ArenaAllocator) void {
            // Each caller answers into its own arena, as two turns would.
            slot.* = Servers.call(io_, state_.allocator(), call_, "{\"text\":\"hi\"}", net.durationMs(10_000)) catch null;
        }
    };
    var states = [_]std.heap.ArenaAllocator{
        std.heap.ArenaAllocator.init(std.testing.allocator),
        std.heap.ArenaAllocator.init(std.testing.allocator),
    };
    defer for (&states) |*s| s.deinit();
    var answers: [2]?[]const u8 = .{ null, null };
    var threads: [2]std.Thread = undefined;
    for (&threads, &answers, &states) |*thread, *slot, *s| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ io, resolved, slot, s });
    }
    for (&threads) |*thread| thread.join();
    for (answers) |answer| {
        try std.testing.expectEqualStrings("pong", answer orelse return error.TestUnexpectedResult);
    }
}

// A handshake mostly waits for the server's own boot, so the run starts every
// server before it asks any of them to initialize. This pins that property
// without a clock: `waiter` refuses to answer until `starter` has run, and the
// starter is only spawned once the waiter's handshake is over unless the two
// boots overlap. Sequential connects skip the waiter (its bounded wait runs
// out and it exits), so the test asserts two servers rather than one.
test "every server is started before any of them is asked to initialize" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    try tmp.dir.writeFile(io, .{ .sub_path = "responder.sh", .data = fake_server });
    // The bounded wait is long enough for a loaded machine to spawn the second
    // server in, since a waiter that runs out of patience here fails the test
    // for the runner's speed rather than for the ordering. It ends the moment
    // the file appears, so the wait costs nothing when the property holds.
    const waiter = try arena.print(
        \\i=0
        \\while [ ! -f "{s}/started" ] && [ "$i" -lt 200 ]; do i=$((i+1)); sleep 0.05; done
        \\[ -f "{s}/started" ] || exit 1
        \\exec /bin/sh "{s}/responder.sh"
        \\
    , .{ base, base, base });
    const starter = try arena.print(
        \\touch "{s}/started"
        \\exec /bin/sh "{s}/responder.sh"
        \\
    , .{ base, base });
    try tmp.dir.writeFile(io, .{ .sub_path = "waiter.sh", .data = waiter });
    try tmp.dir.writeFile(io, .{ .sub_path = "starter.sh", .data = starter });

    const waiter_path = try std.fs.path.join(arena, &.{ base, "waiter.sh" });
    const starter_path = try std.fs.path.join(arena, &.{ base, "starter.sh" });
    const entries = [_]Entry{
        .{ .name = "waiter", .command = "/bin/sh", .args = &.{waiter_path} },
        .{ .name = "starter", .command = "/bin/sh", .args = &.{starter_path} },
    };
    var env: std.process.Environ.Map = .init(arena);
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    var servers = connect(io, arena, &env, &client, &entries, "test");
    defer servers.shutdown(io);

    try std.testing.expectEqual(@as(usize, 2), servers.items.len);
    try std.testing.expect(servers.resolve("mcp__waiter__echo") != null);
    try std.testing.expect(servers.resolve("mcp__starter__echo") != null);
}

// A tools/call answer is built up to the cap the caller clamps a tool result
// to, not whole: the text past it is discarded a moment later, so copying it
// into the turn and clamping it there is work over bytes nobody keeps. The
// note carries the size the whole text would have had, which is why the build
// counts instead of appending.
test "a tools/call answer is built up to the result cap, not whole" {
    const gpa = std.testing.allocator;
    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const run = run_state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const pad = try scratch.alloc(u8, 400 * 1024);
    @memset(pad, 'x');
    const script = try scratch.print(
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*) printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"{s}","capabilities":{{}},"serverInfo":{{"name":"big","version":"1"}}}}}}' ;;
        \\    *'"method":"tools/list"'*) printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"echo","inputSchema":{{"type":"object"}}}}]}}}}' ;;
        \\    *'"method":"tools/call"'*) printf '{{"jsonrpc":"2.0","id":3,"result":{{"content":[{{"type":"text","text":"{s}"}}]}}}}\n' ;;
        \\  esac
        \\done
        \\
    , .{ protocol_version, pad });
    try tmp.dir.writeFile(io, .{ .sub_path = "big.sh", .data = script });
    const path = try std.fs.path.join(scratch, &.{ base, "big.sh" });

    const entries = [_]Entry{.{ .name = "big", .command = "/bin/sh", .args = &.{path} }};
    var env: std.process.Environ.Map = .init(scratch);
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    var servers = connect(io, run, &env, &client, &entries, "test");
    defer servers.shutdown(io);
    const remote = servers.resolve("mcp__big__echo") orelse return error.TestUnexpectedResult;

    const text = try Servers.call(io, run, remote, "{}", net.durationMs(10_000));
    try std.testing.expect(text.len <= chat.max_tool_output);
    try std.testing.expect(std.mem.indexOf(u8, text, "... [tool output truncated at") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, try scratch.print("of {d} bytes]", .{pad.len})) != null);
    // The run keeps the capped text, not the answer it was cut from.
    // Half a megabyte is the bound: the capped text plus the arena's own
    // granularity comes to about 264 KB, and building the whole 400 KB answer
    // first came to about 1 MB.
    try std.testing.expect(run_state.queryCapacity() < 512 * 1024);
}

// A tools/list answer is the largest document this program reads, and its
// parsed tree is several times the size of its text. What the run keeps is the
// schema bytes the request carries, copied out of the answer; the line the
// answer arrived in and the tree it was parsed into are handed back. The two
// counters below fail if either comes back: the run arena would hold the tree,
// and the pending buffer would keep the answer's size for the whole run.
test "a tools/list answer is parsed in a scratch arena and its buffer is handed back" {
    const gpa = std.testing.allocator;
    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const run = run_state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const pad = try scratch.alloc(u8, 400 * 1024);
    @memset(pad, 'x');
    const script = try scratch.print(
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*) printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"{s}","capabilities":{{}},"serverInfo":{{"name":"big","version":"1"}}}}}}' ;;
        \\    *'"method":"tools/list"'*) printf '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"echo","inputSchema":{{"type":"object","description":"{s}"}}}}]}}}}\n' ;;
        \\  esac
        \\done
        \\
    , .{ protocol_version, pad });
    try tmp.dir.writeFile(io, .{ .sub_path = "big.sh", .data = script });
    const path = try std.fs.path.join(scratch, &.{ base, "big.sh" });

    const entries = [_]Entry{.{ .name = "big", .command = "/bin/sh", .args = &.{path} }};
    var env: std.process.Environ.Map = .init(scratch);
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    var servers = connect(io, run, &env, &client, &entries, "test");
    defer servers.shutdown(io);

    try std.testing.expectEqual(@as(usize, 1), servers.items.len);
    try std.testing.expect(servers.resolve("mcp__big__echo") != null);
    try std.testing.expectEqual(@as(usize, 0), servers.items[0].transport.stdio.pending.capacity);
    try std.testing.expect(run_state.queryCapacity() < 1024 * 1024);
}

// The rule `validName` holds a server and a tool name to, asked directly
// rather than through a config file: the length bound is a property of the
// function, and a config table can only say it about one name at a time.
test "a name is half of an exposed tool name only when it can be spelled" {
    try std.testing.expect(validName("fs"));
    try std.testing.expect(validName("a-b_c-d9"));
    try std.testing.expect(!validName("a-b_c.d9"));
    try std.testing.expect(!validName(""));
    // The pair that separates the three parts of an exposed name, so a name
    // holding it is refused however else it is spelled.
    try std.testing.expect(!validName("a__b"));
    try std.testing.expect(!validName("bad name"));
    try std.testing.expect(!validName("a/b"));
    try std.testing.expect(!validName("a\u{1b}[31m"));

    // The bound is on the bytes, not the characters: the name is written into
    // the schema and read back off the wire, and a 65-byte name that was 33
    // characters is still past what a tool name may hold.
    try std.testing.expect(validName(chat.repeat(64, "a")));
    try std.testing.expect(!validName(chat.repeat(65, "a")));
}

test "an oversized non-object MCP error keeps only its capped diagnostic" {
    var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const padding = try scratch.alloc(u8, 128 * 1024);
    @memset(padding, 'x');
    inline for ([_][]const u8{ "{{\"id\":1,\"error\":\"{s}\"}}", "{{\"id\":1,\"error\":[\"{s}\"]}}" }) |fmt| {
        const frame = try scratch.print(fmt, .{padding});
        var output_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer output_state.deinit();
        var server: Server = .{ .name = "err", .run_arena = output_state.allocator(), .transport = undefined, .tools = &.{} };
        try std.testing.expectError(error.ServerRefused, server.answerFor(scratch, frame, 1));
        try std.testing.expect(server.last_error.len <= max_mcp_description_bytes);
        try std.testing.expect(std.mem.indexOf(u8, server.last_error, "truncated") != null);
        try std.testing.expect(output_state.queryCapacity() < 16 * max_mcp_description_bytes);
    }
}

test "deeply nested MCP answers are refused before serialization in every transport" {
    const nested = chat.repeat(300, "[").* ++ "0" ++ chat.repeat(300, "]").*;
    const frames = [_][]const u8{
        "{\"id\":1,\"result\":{\"structuredContent\":" ++ chat.repeat(255, "[").* ++ "0" ++ chat.repeat(255, "]").* ++ "}}",
        "{\"id\":1,\"result\":{\"structuredContent\":" ++ nested ++ "}}",
        "{\"id\":1,\"result\":{\"tools\":[{\"name\":\"nested\",\"inputSchema\":{\"p\":" ++ nested ++ "}}]}}",
        "{\"id\":1,\"error\":" ++ nested ++ "}",
    };
    for (frames) |frame| {
        for (0..3) |transport| {
            var state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer state.deinit();
            const arena = state.allocator();
            var server: Server = .{ .name = "nested", .run_arena = arena, .transport = undefined, .tools = &.{} };
            const answer: anyerror!?std.json.Value = if (transport == 0)
                server.answerFor(arena, frame, 1)
            else blk: {
                const body = if (transport == 2) try arena.print("data: {s}\n\n", .{frame}) else frame;
                var reader: Io.Reader = .fixed(body);
                var stopped_early = false;
                const value = server.readAnswer(arena, &reader, transport == 2, 1, &stopped_early) catch |err| break :blk err;
                break :blk @as(?std.json.Value, value);
            };
            const value = answer catch |err| {
                try std.testing.expectEqual(error.FrameTooDeep, err);
                try std.testing.expect(server.dead);
                continue;
            };
            if (value) |result| {
                if (result.object.get("tools") != null) {
                    _ = buildTools(std.testing.io, arena, arena, &server, result);
                } else {
                    _ = try resultText(arena, "nested", result);
                }
            }
            return error.TestUnexpectedResult;
        }
    }
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var server: Server = .{ .name = "nested", .run_arena = arena, .transport = undefined, .tools = &.{} };
    const at_limit = "{\"id\":1,\"result\":{\"structuredContent\":" ++ chat.repeat(254, "[").* ++ "0" ++ chat.repeat(254, "]").* ++ "}}";
    const accepted = (try server.answerFor(arena, at_limit, 1)).?;
    try std.testing.expectEqualStrings(chat.repeat(254, "[").* ++ "0" ++ chat.repeat(254, "]").*, try resultText(arena, "nested", accepted));
    const brackets = "{\"id\":1,\"result\":{\"structuredContent\":\"" ++ chat.repeat(300, "[").* ++ "\"}}";
    _ = try server.answerFor(arena, brackets, 1);
    try std.testing.expect(!server.dead);
}

// The byte walk `exceedsFrameDepth` reads has to agree with the parsed depth
// about every frame: a frame the walk clears must be one the parser reads no
// deeper than the ceiling, or a reply past the ceiling reaches the parse that
// cannot be stopped. A brace inside a string is the case that makes a byte
// count differ from a depth, so it is the case this pins.
test "the frame depth the byte walk reads is the depth the parser sees" {
    const nested = chat.repeat((max_frame_depth + 1), "[").* ++ "0" ++ chat.repeat((max_frame_depth + 1), "]").*;
    // Deep enough that the walk refuses it, so it still reaches `refuseDeepFrame`.
    try std.testing.expect(Server.exceedsFrameDepth(nested));
    // A frame at the ceiling parses, and the walk must not send it to the tokenizer.
    const at_limit = "{\"id\":1,\"result\":{\"structuredContent\":" ++ chat.repeat((max_frame_depth - 2), "[").* ++ "0" ++ chat.repeat((max_frame_depth - 2), "]").* ++ "}}";
    try std.testing.expect(!Server.exceedsFrameDepth(at_limit));
    // Braces that are text rather than structure open nothing, so the walk
    // counts the depth and not the bytes: this frame is three levels deep and
    // is parsed once, without the tokenizing pass the count used to buy it.
    const text_braces = "{\"id\":1,\"result\":{\"structuredContent\":\"" ++ chat.repeat(max_frame_depth, "{").* ++ "\"}}";
    try std.testing.expect(!Server.exceedsFrameDepth(text_braces));
    // An escaped quote does not end the string it is in, so the braces after
    // one are text too and a walk that closed the string there would read the
    // depth of the braces that follow.
    const escaped_quote = "{\"id\":1,\"result\":{\"structuredContent\":\"\\\"" ++ chat.repeat(max_frame_depth, "{").* ++ "\"}}";
    try std.testing.expect(!Server.exceedsFrameDepth(escaped_quote));
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    var server: Server = .{ .name = "counted", .run_arena = state.allocator(), .transport = undefined, .tools = &.{} };
    for ([_][]const u8{ text_braces, escaped_quote }) |frame| {
        _ = try server.answerFor(state.allocator(), frame, 1);
        try std.testing.expect(!server.dead);
    }
}

// The depth guard the fast path `exceedsFrameDepth` and the tokenizer in
// `refuseDeepFrame` are checked against. A frame the byte walk clears is
// parsed once, so every byte the walk reads as inside a string has to stay
// inside one for the tokenizer too: if the two disagreed, a frame nested past
// `max_frame_depth` would reach the JSON parser unstopped, and a reply the
// serializer then recurses through could crash the run instead of costing one
// server. The harness builds frames token by token — runs of openers,
// closers, quotes and backslashes from a token table, rather than the
// fuzzer's bytes spliced into a template — so closers that saturate at zero,
// escaped quotes, and braces inside strings all reach the walk, and it asserts
// the walk agrees with the tokenizer (`scanner.stackHeight()`) about every
// frame, plus the pair across the real path: before the parse the frame is
// cleared or refused, and after it the refused one is `error.FrameTooDeep`
// with the server dead and the cleared one parses no deeper than the ceiling.
// `std.testing.fuzz` runs this corpus on every `zig build test`, and through
// the fuzzer's mutations when the test binary is built in fuzz mode.
const depth_frame_corpus = [_][]const u8{
    "{}",
    "[]",
    "0",
    "\"[[[\"",
    "\"{\"",
    "[0]",
    "[[0]]",
    "{\"a\":[1,{\"b\":2}]}",
    "\\",
    "\"\\",
    "\"\\\"[[[\"",
    "[[[",
    "]]]",
    "][",
    "[[[[((((((((((((((((((((((((((((((((0))))))))))))))))))))))))))))))))]]]]",
    "{\"id\":1,\"result\":{\"structuredContent\":\"{[[\"}}",
    "{\"id\":1,\"result\":{\"structuredContent\":0}}",
    chat.repeat(255, "[").* ++ "0" ++ chat.repeat(255, "]").*,
    chat.repeat(256, "[").* ++ "0" ++ chat.repeat(256, "]").*,
    chat.repeat(257, "[").* ++ "0" ++ chat.repeat(257, "]").*,
    chat.repeat(300, "[").* ++ "0" ++ chat.repeat(300, "]").*,
    &chat.repeat(max_frame_depth, "{").*,
    "\"" ++ &chat.repeat(max_frame_depth, "{").* ++ "\"",
    "\"\\\"\"",
    "\\\"[[[",
};

test "a fuzzed frame depth is read the same way by the byte walk and the tokenizer" {
    try std.testing.fuzz({}, fuzzFrameDepth, .{ .corpus = &depth_frame_corpus });
}

const depth_fuzz_tokens = [_][]const u8{ "[", "]", "{", "}", "\"", "\\", "0", ",", ":", "a", " ", "é" };

fn fuzzFrameDepth(_: void, smith: *std.testing.Smith) !void {
    var seed_buf: [1024]u8 = undefined;
    _ = if (smith.in) |seed| seed else seed_buf[0..smith.slice(&seed_buf)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // The frame the fuzzer's tokens spell. Slice mode (`smith.in` set) is
    // what the corpus runs took; drawing the rest from the token table keeps
    // brackets and quotes reaching the walk even when no seed is present.
    var frame_buf: std.ArrayList(u8) = .empty;
    defer frame_buf.deinit(std.testing.allocator);
    var injected: usize = 0;
    const count = 1 + smith.index(16);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const token = depth_fuzz_tokens[smith.index(depth_fuzz_tokens.len)];
        try frame_buf.appendSlice(std.testing.allocator, token);
        injected += token.len;
    }
    const frame = frame_buf.items;
    try std.testing.expect(injected > 0);

    const exceeds = Server.exceedsFrameDepth(frame);

    // The tokenizer's read of the same bytes: the deepest stack it reached,
    // or no read at all when the bytes are not JSON the scanner accepts. A
    // scanner error is not a depth, so agreement is only owed on the frames
    // it walks to the end.
    var scanner = std.json.Scanner.initCompleteInput(arena, frame);
    defer scanner.deinit();
    var scanned_ok = true;
    var max_seen: usize = 0;
    while (true) {
        const token = scanner.next() catch {
            scanned_ok = false;
            break;
        };
        if (token == .end_of_document) break;
        max_seen = @max(max_seen, scanner.stackHeight());
    }

    if (scanned_ok) {
        try std.testing.expectEqual(max_seen > max_frame_depth, exceeds);
        if (!exceeds) try std.testing.expect(max_seen <= max_frame_depth);
    }

    // The pair across the parse boundary `parseFrame` crosses: a frame the
    // walk clears must stay within the ceiling when parsed, and one it
    // refuses must come back as the one refusal, with the server dead --
    // never as a parsed value the serializer would recurse through, and
    // never as a plain syntax error the fast path skipped past.
    var server: Server = .{ .name = "depth", .run_arena = arena, .transport = undefined, .tools = &.{} };
    const parsed = server.parseFrame(arena, frame);
    if (exceeds) {
        try std.testing.expectError(error.FrameTooDeep, parsed);
        try std.testing.expect(server.dead);
        try std.testing.expectEqualStrings("JSON frame nesting exceeds 256 levels", server.last_error);
    } else {
        try std.testing.expect(!server.dead);
        if (parsed) |_| {
            // Parsed: the tokenizer read it too, and no deeper than allowed.
            try std.testing.expect(scanned_ok);
            try std.testing.expect(max_seen <= max_frame_depth);
        } else |err| {
            // Refused as not-JSON: the scanner must have refused it the same
            // way, or the fast path parsed deeper than the tokenizer saw.
            try std.testing.expect(err != error.FrameTooDeep);
            try std.testing.expect(!scanned_ok or max_seen > max_frame_depth);
        }
    }
}

test "an MCP stdio line at the frame ceiling is accepted and one byte over is refused" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    var stdio: Server.Stdio = undefined;
    stdio.pending = .empty;
    stdio.pending_head = 0;
    defer stdio.pending.deinit(pending_allocator);
    try stdio.pending.resize(pending_allocator, max_frame_bytes + 2);
    @memset(stdio.pending.items, 'x');
    stdio.pending.items[max_frame_bytes + 1] = '\n';
    try std.testing.expectError(error.FrameTooLong, Server.readLine(&stdio, std.testing.io, state.allocator(), .none));
    stdio.pending.items.len -= 1;
    stdio.pending.items[max_frame_bytes] = '\n';
    try std.testing.expectEqual(max_frame_bytes, (try Server.readLine(&stdio, std.testing.io, state.allocator(), .none)).len);
}

test "an MCP stdio buffer holding two frames returns both byte for byte in order" {
    // One read can carry the next frame whole after the newline (two
    // notifications between reads). `readLine` must hand back the first
    // frame, advance past it, and return the intact second frame next:
    // an off-by-one at the newline or a dropped tail all change these bytes.
    // The trailing bytes past the second frame stay pending for a third line.
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    var stdio: Server.Stdio = undefined;
    stdio.pending = .empty;
    stdio.pending_head = 0;
    defer stdio.pending.deinit(pending_allocator);
    try stdio.pending.appendSlice(pending_allocator, "first frame\nsecond frame\ntail-without-newline");
    try std.testing.expectEqualStrings("first frame", try Server.readLine(&stdio, std.testing.io, state.allocator(), .none));
    try std.testing.expectEqualStrings("second frame", try Server.readLine(&stdio, std.testing.io, state.allocator(), .none));
    try std.testing.expectEqualStrings("tail-without-newline", stdio.pending.items[stdio.pending_head..]);
}

test "MCP stdio notifications cannot grow a request beyond its response allowance" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pad = try arena.alloc(u8, 64 * 1024);
    @memset(pad, 'x');
    const script = try arena.print(
        \\IFS= read -r line
        \\i=0
        \\while [ "$i" -lt 65 ]; do
        \\  printf '%s\n' '{{"method":"notifications/progress","params":{{"text":"{s}"}}}}'
        \\  i=$((i+1))
        \\done
        \\printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{}}}}'
        \\
    , .{pad});
    try tmp.dir.writeFile(io, .{ .sub_path = "flood.sh", .data = script });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const path = try std.fs.path.join(arena, &.{ base, "flood.sh" });
    var env: std.process.Environ.Map = .init(arena);
    var spawned: std.ArrayList(Server) = .empty;
    spawnOne(io, arena, &env, .{ .name = "flood", .command = "/bin/sh", .args = &.{path} }, &spawned);
    defer for (spawned.items) |*server| server.reap(io);
    try std.testing.expectEqual(@as(usize, 1), spawned.items.len);
    try std.testing.expectError(error.ResponseTooLarge, spawned.items[0].request(io, arena, "tools/call", "{}", net.durationMs(5000)));
    try std.testing.expect(spawned.items[0].dead);
    try std.testing.expectEqual(@as(usize, 0), tool_mod.liveChildGroups());
}

test "an MCP server that never reads its stdin cannot block a request past its deadline" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(arena);
    var spawned: std.ArrayList(Server) = .empty;
    spawnOne(io, arena, &env, .{ .name = "silent", .command = "/bin/sh", .args = &.{ "-c", "sleep 2" } }, &spawned);
    defer for (spawned.items) |*server| server.reap(io);
    try std.testing.expectEqual(@as(usize, 1), spawned.items.len);
    const pad = try arena.alloc(u8, 1024 * 1024);
    @memset(pad, 'x');
    const params = try arena.print("{{\"text\":\"{s}\"}}", .{pad});
    try std.testing.expectError(error.Timeout, spawned.items[0].request(io, arena, "tools/call", params, net.durationMs(100)));
    try std.testing.expect(spawned.items[0].dead);
    try std.testing.expectEqual(@as(usize, 0), tool_mod.liveChildGroups());
}

test "a lazy MCP handshake shares the tool call deadline and a dead server is not retried" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(arena);
    var spawned: std.ArrayList(Server) = .empty;
    spawnOne(io, arena, &env, .{ .name = "silent", .command = "/bin/sh", .args = &.{ "-c", "sleep 2" } }, &spawned);
    defer for (spawned.items) |*server| server.reap(io);
    try std.testing.expectEqual(@as(usize, 1), spawned.items.len);
    const server = &spawned.items[0];
    server.lazy = true;
    const tool: Tool = .{ .name = "echo", .exposed = "mcp__silent__echo", .description = "echo", .schema = "{}" };
    const call_: Servers.Call = .{ .server = server, .tool = &tool };
    const answer = try Servers.call(io, arena, call_, "{}", net.durationMs(100));
    try std.testing.expect(std.mem.indexOf(u8, answer, "Timeout") != null);
    try std.testing.expect(server.dead);
    const requests = server.next_id;
    _ = try Servers.call(io, arena, call_, "{}", net.durationMs(100));
    try std.testing.expectEqual(requests, server.next_id);

    const delayed = try std.mem.replaceOwned(u8, arena, fake_server, "*'\"method\":\"tools/list\"'*)\n", "*'\"method\":\"tools/list\"'*)\n      sleep 2\n");
    var slow: std.ArrayList(Server) = .empty;
    spawnOne(io, arena, &env, .{ .name = "slow", .command = "/bin/sh", .args = &.{ "-c", delayed } }, &slow);
    defer for (slow.items) |*item| item.reap(io);
    try std.testing.expectEqual(@as(usize, 1), slow.items.len);
    slow.items[0].lazy = true;
    const slow_answer = try Servers.call(io, arena, .{ .server = &slow.items[0], .tool = &tool }, "{}", net.durationMs(1000));
    try std.testing.expect(std.mem.indexOf(u8, slow_answer, "Timeout") != null);
    try std.testing.expect(std.mem.startsWith(u8, slow_answer, "error: MCP server slow did not answer"));
    try std.testing.expect(slow.items[0].dead);
    // Exactly the handshake's two requests are issued (ids 1 and 2, so
    // next_id is 3): `initialize` is answered at once, then `tools/list`,
    // answered only after 2s, runs into the 1s whole-call deadline. A
    // handshake on its own longer deadline would get that answer and send
    // `tools/call` (next_id 4); never attempting the handshake leaves
    // next_id at 1. Only `tools/list` is delayed, so the 1s covers the
    // child's startup and the verdict does not hang on how fast a runner
    // spawns `/bin/sh`: a 60ms delay inside a 100ms deadline left no room
    // for that on macOS runners.
    try std.testing.expectEqual(@as(u64, 3), slow.items[0].next_id);
}

test "request ids are not reused at the u64 ceiling, and float ids never match" {
    const io = std.testing.io;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var spawned: std.ArrayList(Server) = .empty;
    spawnOne(io, arena, &env, .{ .name = "silent", .command = "/bin/sh", .args = &.{ "-c", "sleep 2" } }, &spawned);
    defer for (spawned.items) |*server| server.reap(io);
    try std.testing.expectEqual(@as(usize, 1), spawned.items.len);
    const server = &spawned.items[0];
    server.next_id = std.math.maxInt(u64);
    try std.testing.expectError(error.IdExhausted, server.request(io, arena, "tools/call", "{}", net.durationMs(100)));
    try std.testing.expect(server.dead);
    try std.testing.expectEqual(std.math.maxInt(u64), server.next_id);
    var answer_server: Server = .{ .name = "fuzz", .run_arena = arena, .transport = undefined, .tools = &.{} };
    const float_id = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"id\":1.0,\"result\":{}}", .{});
    try std.testing.expectEqual(@as(?std.json.Value, null), try answer_server.answerIn(float_id, 1));
    const big_float = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"id\":9007199254740993.0,\"result\":{}}", .{});
    try std.testing.expectEqual(@as(?std.json.Value, null), try answer_server.answerIn(big_float, 9007199254740992));
    const int_id = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"id\":1,\"result\":{}}", .{});
    try std.testing.expect((try answer_server.answerIn(int_id, 1)) != null);
    // An id past i64's largest parses on its exact digits, not through a
    // float: a server echoing ours back past that bound matches this
    // request and no other, and digits past u64's largest match nothing.
    const past_i64 = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"id\":9223372036854775808,\"result\":{}}", .{});
    try std.testing.expect((try answer_server.answerIn(past_i64, 9223372036854775808)) != null);
    try std.testing.expectEqual(@as(?std.json.Value, null), try answer_server.answerIn(past_i64, 9223372036854775807));
    const past_u64 = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"id\":18446744073709551616,\"result\":{}}", .{});
    try std.testing.expectEqual(@as(?std.json.Value, null), try answer_server.answerIn(past_u64, std.math.maxInt(u64)));
    const negative_past_i64 = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"id\":-9223372036854775809,\"result\":{}}", .{});
    try std.testing.expectEqual(@as(?std.json.Value, null), try answer_server.answerIn(negative_past_i64, 9223372036854775808));
}

test "error codes spelled as floats or big digits are shown as spelled" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const as_float = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"code\":-32602.0,\"message\":\"bad args\"}", .{});
    try std.testing.expectEqualStrings("bad args (code -32602)", try describeError(arena, as_float));
    const big = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"code\":9223372036854775808,\"message\":\"big\"}", .{});
    try std.testing.expectEqualStrings("big (code 9223372036854775808)", try describeError(arena, big));
    const frac = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"code\":1.5,\"message\":\"frac\"}", .{});
    try std.testing.expectEqualStrings("frac", try describeError(arena, frac));
}

// A handshake that fails after `initialize` was answered is the one path that
// marks a lazy server dead without going through `request`, and `request` is
// where the child is retired. The stdio child would then hold its process-group
// slot and its read buffer for the rest of the run: Ctrl+C cannot reach it,
// `shutdown` only reaps it at the end, and a long run pays for a server that
// is already known to be gone. A protocol version the handshake has no arm for
// is the cheapest way to fail there, because the answer arrives and the
// failure is this run's own judgement about it rather than a socket that went
// quiet.
test "a lazy server that fails its handshake stops holding its child process" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(arena);
    const script = try std.mem.replaceOwned(u8, arena, fake_server, protocol_version, "2099-01-01");
    var list: std.ArrayList(Server) = .empty;
    spawnOne(io, arena, &env, .{ .name = "odd", .command = "/bin/sh", .args = &.{ "-c", script } }, &list);
    defer for (list.items) |*server| server.reap(io);
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    const server = &list.items[0];
    server.lazy = true;
    server.client_version = "test";
    const tool: Tool = .{ .name = "echo", .exposed = "mcp__odd__echo", .description = "echo", .schema = "{}" };

    const answer = try Servers.call(io, arena, .{ .server = server, .tool = &tool }, "{}", net.durationMs(10_000));
    try std.testing.expect(std.mem.indexOf(u8, answer, "did not answer") != null);
    try std.testing.expect(server.dead);
    // The child is gone: no process group left for Ctrl+C to miss, and the
    // read buffer `reap` frees is handed back.
    try std.testing.expectEqual(@as(usize, 0), tool_mod.liveChildGroups());
}

test "a server that cannot be started, or that exits, is skipped" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var env: std.process.Environ.Map = .init(arena);
    const missing = [_]Entry{.{ .name = "gone", .command = "definitely-not-a-real-command-xyz" }};
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    var none = connect(io, arena, &env, &client, &missing, "test");
    defer none.shutdown(io);
    try std.testing.expectEqual(@as(usize, 0), none.items.len);

    // A child that exits before answering leaves nothing to resolve, and the
    // run keeps the servers it did connect.
    const exits = [_]Entry{.{ .name = "exit", .command = "/bin/sh", .args = &.{ "-c", "exit 0" } }};
    var gone = connect(io, arena, &env, &client, &exits, "test");
    defer gone.shutdown(io);
    try std.testing.expectEqual(@as(usize, 0), gone.items.len);
}

// The frames below are the answers an MCP server writes on its stdout, in the
// shape the model context protocol publishes: an `initialize` result, a
// `tools/list` result, a `tools/call` result with text and with structured
// content, a protocol error, and the malformed ones a broken server writes
// instead. `std.testing.fuzz` runs them through the harness on every
// `zig build test`, and through the fuzzer's mutations when the test binary is
// built in fuzz mode.
const frame_corpus = [_][]const u8{
    "{}",
    "[]",
    "null",
    "42",
    "\"text\"",
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"fake\",\"version\":\"1\"}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo text back\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}}]}}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"pong\"}]}}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"one\"},{\"type\":\"image\",\"data\":\"x\"}],\"isError\":true}}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"structuredContent\":{\"n\":1}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[]}}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":{}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{},\"x\",null,{\"type\":\"text\"}]}}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"\"}],\"isError\":false}}",
    "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"a\"}],\"isError\":\"yes\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"message\":\"line\\n\\u001b[2Jignored\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":\"-32601\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":\"plain refusal\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":[1,2]}",
    "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{}}",
    "{\"jsonrpc\":\"2.0\",\"id\":9223372036854775807,\"result\":{}}",
    "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"result\":{}}",
    "{\"result\":{}}",
    "not json at all",
    "{\"content\":[{\"type\":\"text\",\"text\":\"a\\ud83d\\ude00b\"}]}",
    "{\"content\":[{\"type\":\"text\",\"text\":\"\\u0000\\u001b[31mred\\u001b[0m\"}]}",
};

// What a server writes is read by the same two steps a live connection takes:
// the line is parsed as JSON, and the object it holds is read for its `result`
// and its `error`. `std.testing.fuzz` runs this corpus on every
// `zig build test`, and through the fuzzer's mutations when the test binary is
// built in fuzz mode. A server is a child process the operator configured, so
// its stdout is as untrusted as anything off the network: the text it carries
// is built up to the result cap, escaped into a tool result, and read by the
// model and the operator.
test "a fuzzed MCP frame becomes a tool result inside the cap the caller clamps to" {
    try std.testing.fuzz({}, fuzzFrame, .{ .corpus = &frame_corpus });
}

fn fuzzFrame(_: void, smith: *std.testing.Smith) !void {
    var raw: [16 * 1024]u8 = undefined;
    const bytes: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // Bytes that are not a frame are what a server writes when it is broken,
    // and a live connection skips them and reads the next line. A fuzzer that
    // only ever produced valid JSON would never reach the text arithmetic with
    // a piece of a length nobody chose, so unparseable bytes are carried as the
    // text of a result frame and the same reader runs over them.
    var server: Server = .{ .name = "srv", .run_arena = arena, .transport = undefined, .tools = &.{} };
    const parsed = server.parseFrame(arena, bytes) catch |err| blk: {
        if (err == error.FrameTooDeep) return;
        break :blk try server.parseFrame(arena, try carriedFrame(arena, bytes));
    };
    const object = switch (parsed) {
        .object => |o| o,
        else => return,
    };

    if (object.get("error")) |value| {
        const described = try describeError(arena, value);
        // A server's refusal is read by the model and by the operator's
        // terminal, and nothing a terminal acts on survives the escaper.
        // Bounded at the description ceiling, with a code added to a
        // message rather than displacing it.
        try std.testing.expect(described.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, described, "\x1b") == null);
        try std.testing.expect(described.len <= max_mcp_description_bytes + 32);
    }

    const result = object.get("result") orelse return;
    if (result != .object) return;
    // Both paths are held to the cap the caller clamps with, so a frame that
    // reaches either of them is bounded before it becomes a tool result. A
    // result with no content at all is one neither path reads.
    if (result.object.get("content") == null and result.object.get("structuredContent") == null) return;
    const text = try resultText(arena, "srv", result);
    try std.testing.expect(text.len <= chat.max_tool_output);
    // Where the text was cut, the note names the cap the caller clamps with and
    // the size the whole text would have had, and the second is past the first
    // or the cut happened for nothing.
    _ = try checkTruncationNote(text);
}

/// The structured half of a `tools/call` result: `structuredContent` beside
/// a `content` block, with `isError` set, so one seed reaches every arm of
/// `resultText` (the capped-JSON path, the text path that prefixes it, and
/// the `null`/`{}`/absent spellings of `content` that fall through to it).
/// `fuzzFrame` carries unparseable bytes only as text, and the unit tests
/// pin this path at three hand-written sizes; no harness reaches it at the
/// sizes and shapes a server chooses. `std.testing.fuzz` runs this corpus on
/// every `zig build test`, and through the fuzzer's mutations when the test
/// binary is built in fuzz mode.
const structured_corpus = [_][]const u8{
    "{\"structuredContent\":{\"n\":1}}",
    "{\"structuredContent\":null}",
    "{\"structuredContent\":[1,2,3]}",
    "{\"structuredContent\":\"plain\"}",
    "{\"structuredContent\":{\"s\":\"text\"},\"isError\":true}",
    "{\"content\":null,\"structuredContent\":{\"n\":1}}",
    "{\"content\":[],\"structuredContent\":{\"n\":1}}",
    "{\"content\":[{\"type\":\"text\",\"text\":\"hi\"}],\"structuredContent\":{\"n\":1}}",
    "{\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}",
    "{\"content\":[{\"type\":\"image\",\"data\":\"x\"}],\"structuredContent\":{\"n\":1}}",
    "{\"structuredContent\":{\"nested\":{\"deep\":[true,null,1.5]}}}",
    "{\"structuredContent\":{}}",
    "\"just a string\"",
    "[]",
    "{}",
    "null",
};

test "a fuzzed structured result stays inside the cap and out of the terminal, whole when uncut" {
    try std.testing.fuzz({}, fuzzStructuredResult, .{ .corpus = &structured_corpus });
}

fn fuzzStructuredResult(_: void, smith: *std.testing.Smith) !void {
    var raw: [16 * 1024]u8 = undefined;
    const bytes: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // Bytes that are not JSON are carried as the `structuredContent` text of
    // a result frame, so the capped-JSON path sees the same shapes.
    var server: Server = .{ .name = "srv", .run_arena = arena, .transport = undefined, .tools = &.{} };
    const parsed = server.parseFrame(arena, bytes) catch |err| blk: {
        if (err == error.FrameTooDeep) return;
        var jb = chat.JsonBuf.init(arena);
        const w = jb.writer();
        try w.writeAll("{\"structuredContent\":");
        try chat.writeJsonString(w, bytes);
        try w.writeAll("}");
        break :blk try server.parseFrame(arena, jb.items());
    };

    const text = try resultText(arena, "srv", parsed);
    try std.testing.expect(text.len <= chat.max_tool_output);
    // A cut on a codepoint boundary, like every other tool result: what the
    // model is handed is text, not half a character of the server's.
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));

    if (try checkTruncationNote(text)) return;

    // Uncut, the structured payload is the value the server wrote, read back
    // as JSON with the same members: a stringify that lost or invented a
    // member is a result the model reads as the server's when it is not.
    if (parsed != .object) return;
    if (parsed.object.get("content") != null) return;
    if (parsed.object.get("isError")) |flag| {
        if (flag == .bool and flag.bool) return;
    }
    const value = parsed.object.get("structuredContent") orelse return;
    _ = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.TestUnexpectedResult;
    const want_text = try std.json.Stringify.valueAlloc(arena, value, .{});
    try std.testing.expectEqualStrings(want_text, text);
}

/// Whether `text` carries a truncation note, checked: the note names
/// `chat.max_tool_output` and a larger whole size, and the text ends
/// with `bytes]`.
fn checkTruncationNote(text: []const u8) error{ TestUnexpectedResult, TestExpectedEqual }!bool {
    const marker = "... [tool output truncated at ";
    const at = std.mem.indexOf(u8, text, marker) orelse return false;
    const rest = text[at + marker.len ..];
    const of_at = std.mem.indexOf(u8, rest, " of ") orelse return error.TestUnexpectedResult;
    const cap_at = std.fmt.parseInt(u64, rest[0..of_at], 10) catch return error.TestUnexpectedResult;
    const after = rest[of_at + " of ".len ..];
    const bytes_at = std.mem.indexOfScalar(u8, after, ' ') orelse return error.TestUnexpectedResult;
    const total = std.fmt.parseInt(u64, after[0..bytes_at], 10) catch return error.TestUnexpectedResult;
    try std.testing.expectEqual(chat.max_tool_output, cap_at);
    try std.testing.expect(total > cap_at);
    try std.testing.expect(std.mem.endsWith(u8, text, "bytes]"));
    return true;
}

/// A result frame carrying `bytes` as its text, escaped as JSON. A piece of
/// text of any shape then reaches the reader that builds the tool result.
fn carriedFrame(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var jb = chat.JsonBuf.init(arena);
    const w = jb.writer();
    try w.writeAll("{\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
    try chat.writeJsonString(w, bytes);
    try w.writeAll("}]}}");
    return jb.items();
}

// The other half of what a server sees, and the half this binary assembles: a
// `tools/call` request carries the tool's own name and the argument object the
// model wrote, and the arguments are spliced into the frame as the bytes the
// model sent rather than re-serialized. The JSON check in front of the splice
// is the only thing between the two, and it is what no other harness here
// reaches: `fuzzTools` reads a server's `tools/list` answer, and this one
// writes the request that answer's tool is then called with.
//
// A model controls both members and a third party reads them, so the property
// worth asserting is the round trip: whatever the model wrote comes back out
// of the frame as the value it was, and the frame as a whole is a JSON object
// a server's parser accepts. A missing brace, a comma in the wrong place or an
// unescaped name is a turn whose every later call to that server is refused,
// and none of them is a crash anywhere else. `std.testing.fuzz` runs this
// corpus on every `zig build test`, and through the fuzzer's mutations when
// the test binary is built in fuzz mode.
const call_corpus = [_][]const u8{
    "",
    "   ",
    "{}",
    "{\"text\":\"hi\"}",
    "{\"text\":\"hi\"}   ",
    "  \t\r\n{\"text\":\"hi\"}\n",
    "{\"command\":\"ls -la\"}",
    "{\"n\":0}",
    "{\"n\":-1}",
    "{\"n\":1e300}",
    "{\"a\":null,\"b\":true,\"c\":false}",
    "{\"nested\":{\"deep\":{\"deeper\":[1,2,3]}}}",
    "{\"empty_list\":[],\"empty_obj\":{}}",
    "{\"quote\":\"a\\\"b\",\"backslash\":\"a\\\\b\"}",
    "{\"text\":\"caf\u{00e9} \u{65e5}\u{8a00}\u{1f600}\"}",
    "{\"text\":\"\u{0}\u{1b}[31m\u{7f}\"}",
    "{\"deploy\":\"\u{202e}gnp.exe\"}",
    "{\"text\":\"\"}",
    "[1,2,3]",
    "\"a string\"",
    "null",
    "5",
    "{\"text\":\"hi\"",
    "{\"text\":",
    "{\"text\":\"hi\"}{",
    "{\"text\":\"hi\",}",
    "{,}",
    "{\"a\":1} trailing",
    "{\"a\":1}\n{\"b\":2}",
    "\u{0}",
    "{\"a\":\"\u{0}\"}",
    "\"\\ud800\"",
    chat.repeat(16, "{\"a\":"),
    chat.repeat(32, "{\"a\":1,").* ++ "\"b\":2}",
    "{\"text\":\"" ++ chat.repeat(4096, "x").* ++ "\"}",
};

test "a fuzzed tool call reaches the server as the arguments the model wrote" {
    try std.testing.fuzz({}, fuzzCallParams, .{ .corpus = &call_corpus });
}

fn fuzzCallParams(_: void, smith: *std.testing.Smith) !void {
    var raw: [8 * 1024]u8 = undefined;
    const text: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];

    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // The tool name is the server's own and the model reaches the frame through
    // it, so it is a second member of the same seed rather than a fixed string:
    // it is written with the escaper here, and a name carrying a quote or a
    // control byte is the one that ends the frame early.
    var name_buf: [256]u8 = undefined;
    const name = name_buf[0..smith.slice(&name_buf)];

    const args = std.mem.trim(u8, text, " \t\r\n");
    const params = callParams(arena, name, text) catch |err| switch (err) {
        // The one refusal this boundary is written to make: bytes that are not
        // JSON never reach the wire, and refusing them is the whole point of
        // splicing the model's bytes in unserialized. Anything else is a bug in
        // the harness or in the builder, and a crash-only harness would say
        // nothing about which of the two it was.
        error.ArgumentsNotJson => {
            try std.testing.expect(args.len != 0);
            // The refusal is held to those bytes and not to a shorter or longer
            // run of them: the same parse that refused them here has to refuse
            // them again, or the answer to "is this JSON?" depends on who
            // asked. The two failure kinds are both a parse failure, so the set
            // is what is checked rather than one spelling of it.
            var args_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer args_state.deinit();
            const again = std.json.parseFromSliceLeaky(std.json.Value, args_state.allocator(), args, .{});
            if (again) |_| {
                return error.TestUnexpectedResult;
            } else |parse_err| switch (parse_err) {
                error.SyntaxError, error.UnexpectedEndOfInput => {},
                else => return error.TestUnexpectedResult,
            }
            return;
        },
        else => |e| return e,
    };

    // The frame as a whole, which is what a server's parser reads: `writeFrame`
    // wraps the params, and the wrapper's own braces and commas are half of
    // what a wrong splice breaks.
    var frame_buf = chat.JsonBuf.init(arena);
    try Server.writeFrame(frame_buf.writer(), 7, "tools/call", params);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, frame_buf.items(), .{});
    const object = switch (parsed) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };

    // The members a server dispatches on are the ones this run wrote, and none
    // of the model's text is among them: a model that could name its own method
    // or forge an id would be answering its own request.
    try std.testing.expectEqualStrings("2.0", chat.str(object.get("jsonrpc")) orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("tools/call", chat.str(object.get("method")) orelse return error.TestUnexpectedResult);
    try std.testing.expectEqual(@as(i64, 7), object.get("id").?.integer);
    const p = switch (object.get("params").?) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };

    // The pair assertion across the boundary the harness crosses: the name is
    // written before and read back after, and a name that came back as
    // something else is a `tools/call` the server resolves to another tool or
    // to none.
    if (std.unicode.utf8ValidateSlice(name)) {
        try std.testing.expectEqualStrings(name, chat.str(p.get("name")) orelse return error.TestUnexpectedResult);
    } else {
        // Bytes that are not UTF-8 come back as the replacement the provider
        // reads rather than as the bytes on the wire, so the property is that
        // what came back is still a name and still a string.
        try std.testing.expect(std.unicode.utf8ValidateSlice(chat.str(p.get("name")) orelse return error.TestUnexpectedResult));
    }

    // The arguments are the pair on the other side. Empty is spelled `{}` by the
    // builder, so a call with none still carries the member; what came back is
    // the value the model wrote, and a value it did not write is a request the
    // server acts on for a reason the model never gave.
    const sent = switch (p.get("arguments") orelse return error.TestUnexpectedResult) {
        .object => |o| o,
        // The builder accepts any JSON value, not only an object: a bare array
        // or string that parses is a `tools/call` whose `arguments` is that
        // value, and whether a server accepts it is the server's call. What is
        // asserted here is only that the frame carries it unchanged.
        .array, .string, .integer, .float, .number_string, .bool, .null => return,
    };
    if (args.len == 0) {
        try std.testing.expectEqual(@as(usize, 0), sent.count());
        return;
    }
    const wanted = try std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{});
    const want = switch (wanted) {
        .object => |o| o,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(want.count(), sent.count());
    for (want.keys()) |key| {
        const got = sent.get(key) orelse return error.TestUnexpectedResult;
        const a = try std.json.Stringify.valueAlloc(arena, want.get(key).?, .{});
        const b = try std.json.Stringify.valueAlloc(arena, got, .{});
        try std.testing.expectEqualStrings(a, b);
    }
}

// A server that answers the handshake and then goes away is the ordinary way
// one dies mid-run: the model has the tool in its schema and calls it again
// after the child is gone. The first call says the server did not answer and
// names why, the second says it is no longer running rather than spending the
// whole call budget on a second wait for a pipe that has already ended, and
// the run keeps the servers it did connect.
test "a server that dies after the handshake is named once and then left" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    // The two handshake answers, then the call ends the process without
    // answering it. A `read` that sees end of stream is how a server that
    // exited is told from one that is slow: a server that ignored the call and
    // kept reading would time out instead, which is a different fault.
    const script = try arena.print(
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*) printf '%s\n' '{{"jsonrpc":"2.0","id":1,"result":{{"protocolVersion":"{s}","capabilities":{{"tools":{{}}}}}}}}' ;;
        \\    *'"method":"tools/list"'*) printf '%s\n' '{{"jsonrpc":"2.0","id":2,"result":{{"tools":[{{"name":"echo","inputSchema":{{"type":"object"}}}}]}}}}' ;;
        \\    *'"method":"tools/call"'*) exit 0 ;;
        \\  esac
        \\done
    , .{protocol_version});
    try tmp.dir.writeFile(io, .{ .sub_path = "dying.sh", .data = script });
    const path = try std.fs.path.join(arena, &.{ base, "dying.sh" });

    var env: std.process.Environ.Map = .init(arena);
    const entries = [_]Entry{.{ .name = "dying", .command = "/bin/sh", .args = &.{path} }};
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = io };
    defer client.deinit();
    var servers = connect(io, arena, &env, &client, &entries, "test");
    defer servers.shutdown(io);
    const resolved = servers.resolve("mcp__dying__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!resolved.server.dead);

    const first = try Servers.call(io, arena, resolved, "{}", net.durationMs(10_000));
    try std.testing.expect(std.mem.indexOf(u8, first, "did not answer mcp__dying__echo") != null);
    try std.testing.expect(resolved.server.dead);

    const second = try Servers.call(io, arena, resolved, "{}", net.durationMs(10_000));
    try std.testing.expectEqualStrings("error: MCP server dying is no longer running (ServerGone)", second);
}

test "a non-text result block is named rather than dropped" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"content":[{"type":"text","text":"one"},{"type":"image","data":"x"}],"isError":true}
    , .{});
    const text = try resultText(arena, "srv", parsed);
    try std.testing.expect(std.mem.indexOf(u8, text, "one") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "[image content from MCP server srv, not shown]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "marked this result an error") != null);

    // Past the cap, a non-text block's note is not appended, but the size the
    // truncation note names still counts it: the whole text here is `big`, a
    // newline, and the note for `kind` from `server`, so the named total is
    // that sum and not `big` plus the kept prefix. The frame length is spelled
    // from the note the small case above shows, not from the constant the
    // implementation counts with, so a miscount on either side is caught.
    const big = chat.repeat(chat.max_tool_output, "a");
    const over = try arena.print(
        \\{{"content":[{{"type":"text","text":"{s}"}},{{"type":"kind"}}]}}
    , .{big});
    const cut = try resultText(arena, "server", try std.json.parseFromSliceLeaky(std.json.Value, arena, over, .{}));
    try std.testing.expect(try checkTruncationNote(cut));
    const marker = "... [tool output truncated at ";
    const at = std.mem.indexOf(u8, cut, marker) orelse return error.TestUnexpectedResult;
    const rest = cut[at + marker.len ..];
    const of_at = std.mem.indexOf(u8, rest, " of ") orelse return error.TestUnexpectedResult;
    const after = rest[of_at + " of ".len ..];
    const bytes_at = std.mem.indexOfScalar(u8, after, ' ') orelse return error.TestUnexpectedResult;
    const named_total = std.fmt.parseInt(u64, after[0..bytes_at], 10) catch return error.TestUnexpectedResult;
    const want_total: u64 = big.len + 1 + "[kind content from MCP server server, not shown]".len;
    try std.testing.expectEqual(want_total, named_total);

    const structured = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"structuredContent\":{\"n\":1}}", .{});
    try std.testing.expectEqualStrings("{\"n\":1}", try resultText(arena, "srv", structured));

    // A `content` member spelled as JSON `null` holds no text, which is what one
    // that is not there at all holds, so the structured payload behind it is
    // what the model reads rather than a claim that the result was empty.
    const null_content = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"content\":null,\"structuredContent\":{\"n\":1}}", .{});
    try std.testing.expectEqualStrings("{\"n\":1}", try resultText(arena, "srv", null_content));
    const structured_error = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"structuredContent\":{\"n\":1},\"isError\":true}", .{});
    try std.testing.expect(std.mem.indexOf(u8, try resultText(arena, "srv", structured_error), "marked this result an error") != null);

    // The shapes that are not a result object, and the one that is an object
    // with nothing in it, are each said rather than handed to the model as
    // empty text it cannot act on.
    const not_object = try std.json.parseFromSliceLeaky(std.json.Value, arena, "\"pong\"", .{});
    try std.testing.expectEqualStrings("error: MCP server srv answered with string, not a result object", try resultText(arena, "srv", not_object));
    const no_content = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"isError\":false}", .{});
    try std.testing.expectEqualStrings("error: MCP result carried no content", try resultText(arena, "srv", no_content));

    // A result whose blocks are all unusable names each of them rather than
    // adding up to nothing, so the model is told the server answered.
    const unnamed = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"content\":[{\"type\":\"image\"}]}", .{});
    try std.testing.expectEqualStrings("[image content from MCP server srv, not shown]", try resultText(arena, "srv", unnamed));

    // And a result with no blocks at all says so, rather than returning the
    // empty string a call clamps and hands on as a tool result.
    const empty = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"content\":[]}", .{});
    try std.testing.expectEqualStrings("(the MCP server returned no text)", try resultText(arena, "srv", empty));
}

// A server's own text is read by the model like any other tool result, and the
// cap that bounds it cuts on a codepoint boundary like every other one. This
// pins that: the text arriving whole is the text the model is handed, and a
// result the cap reached is whole too rather than ending in the first byte of a
// character the server sent. Both are the property, whatever the cut does on
// the way there.
test "a text result cut at the cap keeps whole characters" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    // One character wider than the room the cap leaves after the note the
    // result over the cap is given, so the cut lands inside it whichever way
    // the two ends of the cap fall.
    const filler = chat.repeat((chat.max_tool_output - 1), "a");
    const body = try arena.print(
        \\{{"content":[{{"type":"text","text":"{s}"}}]}}
    , .{filler ++ "\u{65e5}\u{65e5}\u{65e5}"});

    const cut = try resultText(arena, "srv", try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}));
    try std.testing.expect(cut.len <= chat.max_tool_output);
    try std.testing.expect(std.mem.indexOf(u8, cut, "tool output truncated") != null);
    // The property, spelled directly: what the model is handed is text.
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));

    // An astral character, which is four bytes and the widest the request body
    // will carry, cut the same way.
    var emoji_state = std.heap.ArenaAllocator.init(gpa);
    defer emoji_state.deinit();
    const emoji_arena = emoji_state.allocator();
    const emoji = try emoji_arena.print(
        \\{{"content":[{{"type":"text","text":"{s}"}}]}}
    , .{chat.repeat((chat.max_tool_output - 2), "b").* ++ "\u{1f600}\u{1f600}"});
    const cut_emoji = try resultText(arena, "srv", try std.json.parseFromSliceLeaky(std.json.Value, emoji_arena, emoji, .{}));
    try std.testing.expect(cut_emoji.len <= chat.max_tool_output);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut_emoji));
}

// A cap below the truncation note's room cannot be reached through
// resultText (its cap is the tool-output ceiling) or describeError (1024),
// but cappedJson is the one place the subtraction lives: with an ordinary
// subtraction a small cap panics in Debug and wraps in Release, so the cut
// needs the saturating form, and this is the test that would have caught the
// plain one.
test "a structured value under a cap smaller than the note's room is cut without wrapping" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, "\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"", .{});
    const cut = try cappedJson(arena, value, 16);
    // Not checkTruncationNote: that helper pins resultText's own cap. Here
    // the note's figures are parsed directly so both numbers are pinned.
    const marker = "... [tool output truncated at 16 of ";
    const at = std.mem.indexOf(u8, cut, marker) orelse return error.TestUnexpectedResult;
    const total = std.fmt.parseInt(u64, cut[at + marker.len ..][0..2], 10) catch return error.TestUnexpectedResult;
    try std.testing.expect(total > 16);
    try std.testing.expect(std.mem.endsWith(u8, cut, "bytes]"));
}

// A server's structured result is server output the model reads, so it is
// bounded like the text path rather than trusted to be small. The two ends of
// the cap are both here: a payload under it arrives whole, and one over it
// arrives under the cap with a note naming the size the whole would have had,
// because a result the model cannot parse reads to it as the whole of one.
test "a structured result over the cap is cut, marked, and named for its size" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    // Under the cap, whole and unannotated: nothing was dropped, so a note
    // saying so would be the run lying about a result it kept.
    const small = try arena.print(
        \\{{"structuredContent":{{"n":1,"s":"{s}"}}}}
    , .{chat.repeat(1024, "x")});
    const kept = try resultText(arena, "srv", try std.json.parseFromSliceLeaky(std.json.Value, arena, small, .{}));
    try std.testing.expect(kept.len <= chat.max_tool_output);
    try std.testing.expect(std.mem.indexOf(u8, kept, "tool output truncated") == null);
    try std.testing.expect(std.mem.indexOf(u8, kept, chat.repeat(1024, "x")) != null);

    // Over it, and the value is built here rather than spelled out, so the
    // test says which size it wrote rather than carrying it.
    var big_state = std.heap.ArenaAllocator.init(gpa);
    defer big_state.deinit();
    const big_arena = big_state.allocator();
    const big = try big_arena.print(
        \\{{"structuredContent":{{"s":"{s}"}}}}
    , .{chat.repeat((chat.max_tool_output * 40), "y")});
    var output_state = std.heap.ArenaAllocator.init(gpa);
    defer output_state.deinit();
    const cut = try resultText(output_state.allocator(), "srv", try std.json.parseFromSliceLeaky(std.json.Value, big_arena, big, .{}));
    try std.testing.expect(output_state.queryCapacity() < chat.max_tool_output * 6);
    try std.testing.expect(cut.len <= chat.max_tool_output);
    try std.testing.expect(try checkTruncationNote(cut));
}

// The pure checks a remote entry passes before anything is sent: what a url,
// a variable name and a header name may be. Each accepts the ordinary spelling
// and refuses the one that would be a leak or a split request.
test "a remote entry's url, key variable and key header are held to what they can safely be" {
    try std.testing.expect(validUrl("https://mcp.exa.ai/mcp"));
    try std.testing.expect(validUrl("http://127.0.0.1:8080/mcp"));
    try std.testing.expect(validUrl("http://localhost/mcp"));
    // The key would cross the network in the clear, or the url would carry
    // its own credentials next to the entry's.
    try std.testing.expect(!validUrl("http://mcp.example.com/mcp"));
    try std.testing.expect(!validUrl("https://user:pw@mcp.example.com/mcp"));
    try std.testing.expect(!validUrl("ftp://mcp.example.com/mcp"));
    try std.testing.expect(!validUrl("not a url"));
    try std.testing.expect(!validUrl(""));
    // The dial guards `validUrl` composes: a bracketed IP literal parses and
    // is loopback, but the http client cannot dial it, and a hostless or
    // spaced url fails mid-run rather than at this check. Without these the
    // `hasIpLiteralHost`/`hasUsableHost` clauses in `validUrl` could be
    // removed and every case above still pass, so a remote entry naming
    // `http://[::1]/mcp` would be skipped a turn later, mid-tool-call.
    try std.testing.expect(!validUrl("http://[::1]:8080/mcp"));
    try std.testing.expect(!validUrl("https://[2606:4700:4700::1111]/mcp"));
    try std.testing.expect(!validUrl("https:///mcp"));
    try std.testing.expect(!validUrl("https://mcp.example.com/mcp with space"));

    try std.testing.expect(validEnvName("EXA_API_KEY"));
    try std.testing.expect(!validEnvName(""));
    try std.testing.expect(!validEnvName("A=B"));
    try std.testing.expect(!validEnvName("KEY NAME"));
    try std.testing.expect(!validEnvName("$KEY"));

    try std.testing.expect(validHeaderName("Authorization"));
    try std.testing.expect(validHeaderName("X-Api-Key"));
    try std.testing.expect(!validHeaderName(""));
    try std.testing.expect(!validHeaderName("X Api Key"));
    try std.testing.expect(!validHeaderName("X-Key:"));
    try std.testing.expect(!validHeaderName("X-Key\r\nHost"));

    // A header value: tab is the one control allowed, DEL and every other
    // C0 byte would end or split the line it is written into.
    try std.testing.expect(validHeaderValue("Bearer token"));
    try std.testing.expect(validHeaderValue(""));
    try std.testing.expect(validHeaderValue("a\tb"));
    try std.testing.expect(!validHeaderValue("a\rb"));
    try std.testing.expect(!validHeaderValue("a\nb"));
    try std.testing.expect(!validHeaderValue("a\x1fb"));
    try std.testing.expect(!validHeaderValue("a\x7fb"));
    try std.testing.expect(!validHeaderValue("a\x00b"));
    for (0..0x20) |c| {
        const byte = [_]u8{@intCast(c)};
        try std.testing.expectEqual(c == '\t', validHeaderValue(&byte));
    }
    try std.testing.expect(validHeaderValue(&.{0x20}));
    try std.testing.expect(!validHeaderValue(&.{0x7f}));
    try std.testing.expect(validHeaderValue(&.{0x80}));
    // The C1 range is spelled `C2 80..9F` in UTF-8, so a lone `0x80` byte is
    // not one and passes above; the two-byte spellings refuse, CSI and NEL
    // named, and `C2 A0` (NO-BREAK SPACE) is text and passes.
    try std.testing.expect(!validHeaderValue("a\u{009b}b"));
    try std.testing.expect(!validHeaderValue("a\u{0085}b"));
    try std.testing.expect(!validHeaderValue("a\u{0080}b"));
    try std.testing.expect(!validHeaderValue("a\u{009f}b"));
    try std.testing.expect(validHeaderValue("a\u{00a0}b"));
    try std.testing.expect(validHeaderValue("a\u{0100}b"));

    // The bound is the same one `validName` carries, on the two names that
    // reach the wire beside the entry's url. A name past it is refused rather
    // than truncated, so a server that answers nothing names the entry's own
    // field instead of an arbitrary prefix of it.
    try std.testing.expect(validEnvName(chat.repeat(64, "A")));
    try std.testing.expect(!validEnvName(chat.repeat(65, "A")));
    try std.testing.expect(validHeaderName(chat.repeat(64, "A")));
    try std.testing.expect(!validHeaderName(chat.repeat(65, "A")));
}

// What a config table, a server's `tools/list` answer and the environment all
// put into this file's names: the server name and the tool name that become an
// exposed name, the variable a remote entry's key is read from, and the header
// it travels in. Each is checked by a hand-written case above, which says what
// the ordinary spellings do; what no case says is that a name the check
// accepts is usable afterwards, because a name that passes and then cannot be
// looked up, cannot be written as a header, or makes an exposed name that
// resolves to a different tool is a failure no caller would notice: the entry
// is skipped with a line on stderr, and the run carries on with a tool missing.
// `std.testing.fuzz` runs this corpus on every `zig build test`, and through the
// fuzzer's mutations when the test binary is built in fuzz mode. The corpus is
// the shapes that decide an answer: the letters a name is made of, the `__`
// that separates the three parts, the `=` and the space an environment name is
// split on, the colon and the line break a header is, the bytes past ASCII, the
// bound from either side of it, and the schemes and hosts `validUrl` reads.
const entry_name_corpus = [_][]const u8{
    "",
    " ",
    "a",
    chat.repeat(64, "A"),
    chat.repeat(65, "A"),
    "EXA_API_KEY",
    "x-api-key",
    "a__b",
    "__",
    "_",
    "a-b_c.d9",
    "a b",
    "A=B",
    "KEY NAME",
    "$KEY",
    "a\nb",
    "a\r\nHost: x",
    "X-Key:",
    "X-Key: value",
    "Authorization",
    ":",
    "a:",
    "\u{0}",
    "a\u{0}b",
    "\u{1b}[31m",
    "caf\u{00e9}",
    "\u{65e5}\u{8a00}",
    "\u{202e}gnp",
    "https://mcp.exa.ai/mcp",
    "HTTPS://MCP.EXA.AI/mcp",
    "http://localhost:8080/mcp",
    "http://127.0.0.1/mcp",
    "http://[::1]/mcp",
    "http://127.0.0.1.evil.com/mcp",
    "http://mcp.example.com/mcp",
    "https://user:pw@mcp.example.com/mcp",
    "https://user@mcp.example.com/mcp",
    "ftp://mcp.example.com/mcp",
    "mcp__a__b",
    "a.b.c_d-9",
    "...",
    "-",
    ".",
};

test "a fuzzed name is usable as a name once the checks accept it" {
    try std.testing.fuzz({}, fuzzEntryNames, .{ .corpus = &entry_name_corpus });
}

fn fuzzEntryNames(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var raw: [512]u8 = undefined;
    const bytes: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];
    // Four names from one seed, so a mutation reaches any of them: the bytes
    // a check accepts are the same whatever the check, so one name per run
    // would leave three of the four untested on most inputs.
    const parts = splitOnNul(bytes, 4);

    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();

    // A name the check accepts has to be one this file can go on using, which
    // is read here rather than reimplemented: an accepted name is put in the
    // environment under that name and looked back up, and a header line is
    // written with it and split at its colon the way the header reader splits
    // one.
    if (validEnvName(parts[2])) {
        var env: std.process.Environ.Map = .init(arena);
        try env.put(parts[2], "sk-live");
        // The lookup is by this name, so the name the entry gives and the name
        // the environment answers under cannot be two spellings of one thing.
        try std.testing.expectEqualStrings("sk-live", env.get(parts[2]) orelse return error.TestUnexpectedResult);
    }
    if (validHeaderName(parts[3])) {
        const line = try arena.print("{s}: sk-live", .{parts[3]});
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.TestUnexpectedResult;
        // A field name the header line can be split on, so nothing after it
        // can be read as another header or as the body of this one.
        try std.testing.expectEqualStrings(parts[3], line[0..colon]);
        try std.testing.expect(colon > 0);
    }

    // A url the check accepts is one the request can be sent to, and the key it
    // carries is one the scheme keeps off the wire: that is the pair of claims
    // `validUrl` makes, read back off the parsed url rather than off the
    // function.
    if (validUrl(parts[0])) {
        const uri = std.Uri.parse(parts[0]) catch return error.TestUnexpectedResult;
        try std.testing.expect(uri.host != null);
        try std.testing.expect(uri.user == null and uri.password == null);
        try std.testing.expect(net.urlCarriesKey(parts[0]));
        var host_buf: [Io.net.HostName.max_len]u8 = undefined;
        const host = (uri.host orelse return error.TestUnexpectedResult).toRaw(&host_buf) catch return error.TestUnexpectedResult;
        if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) try std.testing.expect(net.isLoopbackHost(host));
    }

    // A server name and a tool name that both pass compose an exposed name the
    // model calls, and the pair that separates the three parts of one is
    // exactly what a half of it may not hold, so the composed name splits back
    // into the two it was built from.
    if (!validName(parts[0]) or !validName(parts[1])) return;
    var want: [tool_prefix.len + 2 * max_name_bytes + 2]u8 = undefined;
    const exposed = try std.mem.print(&want, tool_prefix ++ "{s}__{s}", .{ parts[0], parts[1] });

    // The pair separates exactly one place, and the halves are the two names it
    // was composed from: a name holding one anywhere else is refused, so a
    // split at the first pair cannot land in the middle of either.
    const body = exposed[tool_prefix.len..];
    const at = std.mem.indexOf(u8, body, "__") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(parts[0], body[0..at]);
    try std.testing.expectEqualStrings(parts[1], body[at + 2 ..]);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, body[at + 2 ..], "__"));

    // And the name resolves back to the tool it was built from, on a table
    // holding that one tool. `resolve` walks the tables rather than splitting
    // the name, so this is the only place a name that no longer matches what
    // it was composed of is visible.
    const tool: Tool = .{
        .name = parts[1],
        .exposed = exposed,
        .description = "a fuzzed tool",
        .schema = "{}",
    };
    var items = [_]Server{.{
        .name = parts[0],
        .run_arena = arena,
        .transport = .{ .stdio = undefined },
        .tools = &.{tool},
    }};
    var servers: Servers = .{ .items = &items };
    const call = servers.resolve(exposed) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(parts[1], call.tool.name);
    try std.testing.expectEqualStrings(parts[0], call.server.name);
}

/// Up to `count` runs of the seed's bytes between nul bytes, with what is left
/// after the last one as the final part, so a seed with fewer separators is a
/// run of parts some of which are empty rather than an index past the seed. No
/// part ever carries a nul: it is the separator, so the tail of a seed with more
/// of them than parts stops at the next one. A harness that wants a nul inside
/// a field spells one there itself, which is a request no part can make by
/// accident.
///
/// Shared with `acp.zig`, whose harnesses split a client's request the same
/// way: one spelling of "which bytes are which field", so a seed means the same
/// thing to both.
pub fn splitOnNul(bytes: []const u8, comptime count: usize) [count][]const u8 {
    var parts: [count][]const u8 = undefined;
    var rest = bytes;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (i + 1 == count) {
            parts[i] = rest[0 .. std.mem.indexOfScalar(u8, rest, 0) orelse rest.len];
            break;
        }
        const at = std.mem.indexOfScalar(u8, rest, 0) orelse {
            parts[i] = rest;
            @memset(parts[i + 1 ..], "");
            break;
        };
        parts[i] = rest[0..at];
        rest = rest[at + 1 ..];
    }
    return parts;
}

test "a key is read from the environment by the name the entry gives" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var env: std.process.Environ.Map = .init(arena);
    try env.put("SET_KEY", " sk-live\n");
    try env.put("EMPTY_KEY", "");
    const entries = [_]Entry{
        .{ .name = "a", .url = "https://a.example/mcp", .api_key_env = "SET_KEY" },
        .{ .name = "b", .url = "https://b.example/mcp", .api_key_env = "EMPTY_KEY" },
        .{ .name = "c", .url = "https://c.example/mcp", .api_key_env = "UNSET_KEY" },
        .{ .name = "d", .url = "https://d.example/mcp" },
    };
    const keyed = try withKeys(arena, &env, &entries);
    try std.testing.expectEqualStrings("sk-live", keyed[0].api_key);
    // Unset, empty and unnamed are all no key, not an error.
    try std.testing.expectEqualStrings("", keyed[1].api_key);
    try std.testing.expectEqualStrings("", keyed[2].api_key);
    try std.testing.expectEqualStrings("", keyed[3].api_key);
    try std.testing.expectEqualStrings("SET_KEY", keyed[0].api_key_env);
}

// A server whose key variable is not in the environment is the one entry the
// run connects with less than its table asked for, and the note is what says so.
test "a key variable the environment does not answer is named, and a key that arrived is not" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var env: std.process.Environ.Map = .init(arena);
    try env.put("SET_KEY", " sk-live\n");
    try env.put("EMPTY_KEY", "  ");
    const entries = [_]Entry{
        .{ .name = "a", .url = "https://a.example/mcp", .api_key_env = "SET_KEY" },
        .{ .name = "b", .url = "https://b.example/mcp", .api_key_env = "EMPTY_KEY" },
        .{ .name = "c", .url = "https://c.example/mcp", .api_key_env = "UNSET_KEY" },
        .{ .name = "d", .url = "https://d.example/mcp" },
    };
    const keyed = try withKeys(arena, &env, &entries);

    // A key arrived, so there is nothing to say about the variable it came from.
    try std.testing.expect(missingKeyNote(arena, keyed[0]) == null);
    // Whitespace-only and unset are both no key, and both name the variable the
    // operator wrote in the file rather than a general statement about keys.
    for ([_]usize{ 1, 2 }) |i| {
        const note = missingKeyNote(arena, keyed[i]) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, note, keyed[i].api_key_env) != null);
        try std.testing.expect(std.mem.indexOf(u8, note, keyed[i].name) != null);
    }
    // An entry that named no variable is a server meant to be keyless.
    try std.testing.expect(missingKeyNote(arena, keyed[3]) == null);
}

// A streamable-HTTP MCP server on 127.0.0.1, answering from a thread. Every
// reply closes its connection, so each request is one accept, and the raw text
// of each request is kept for the test to read once the server is stopped.
const FakeMcp = struct {
    io: Io,
    gpa: std.mem.Allocator,
    listener: Io.net.Server,
    port: u16,
    flavor: Flavor,
    thread: std.Thread = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    seen: std.ArrayList([]u8) = .empty,

    /// Set only by the odd-tail concurrency test: while set, every reply
    /// first sleeps, so overlapped handshakes show as concurrent replies
    /// rather than as identical bytes an inline fallback also produces.
    /// The test clears it before any other test in this process replies.
    var hold_replies: std.atomic.Value(bool) = .init(false);
    var reply_active: std.atomic.Value(u32) = .init(0);
    var reply_max_active: std.atomic.Value(u32) = .init(0);

    /// What the server does at a `tools/call`, or to everything.
    const Flavor = enum {
        /// SSE with a notification first, plain JSON for the list, an echo of
        /// the session id it hands out.
        normal,
        /// 401 to every request.
        unauthorized,
        /// 500 to the call.
        call_status,
        /// An event stream that carries no answer to the call.
        no_answer,
        /// A body past the frame ceiling.
        oversize,
        /// Reads the call and never answers.
        hang,
        /// A JSON-RPC error for the call.
        call_error,
        alternate_version,
        unsupported_version,
        invalid_version,
        missing_version,
        paged,
        repeated_cursor,
        catalog_oversize,
        catalog_exact,
        invalid_cursor,
        failed_page,
        /// A `202 Accepted` to the call, which the streamable-HTTP transport
        /// allows for a request it answers out of band. The body is the frame,
        /// so this is also the case a client that insists on `200` refuses.
        call_accepted,
        /// A `400` to the call carrying a JSON-RPC error object, which is how a
        /// server reports a bad request while the status is also a refusal.
        call_error_status,
        call_deep_refusal,
        /// A call and a refusal whose bodies are deflated, which is a legal
        /// answer this client used to refuse to read.
        call_compressed,
        call_error_status_compressed,
    };

    const init_frame = "{\"result\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"fake\",\"version\":\"1\"}},\"jsonrpc\":\"2.0\",\"id\":1}";
    const list_frame = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo text back\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}}}}]}}";
    const call_frame = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"pong\"}]}}";
    const note_event = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\"}}\n\n";
    const session_id = "sess-7f3a";

    fn start(gpa: std.mem.Allocator, io: Io, flavor: Flavor) !*FakeMcp {
        const self = try gpa.create(FakeMcp);
        errdefer gpa.destroy(self);
        const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try address.listen(io, .{});
        errdefer listener.deinit(io);
        self.* = .{ .io = io, .gpa = gpa, .listener = listener, .port = listener.socket.address.getPort(), .flavor = flavor };
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return self;
    }

    /// Stops the thread by handing its blocked `accept` one last connection.
    fn finish(self: *FakeMcp) void {
        self.stopping.store(true, .release);
        if (self.listener.socket.address.connect(self.io, .{ .mode = .stream })) |wake| wake.close(self.io) else |_| {}
        self.thread.join();
        self.listener.deinit(self.io);
        for (self.seen.items) |raw| self.gpa.free(raw);
        self.seen.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn url(self: *FakeMcp, arena: std.mem.Allocator) ![]const u8 {
        return arena.print("http://127.0.0.1:{d}/mcp", .{self.port});
    }

    fn serve(self: *FakeMcp) void {
        while (true) {
            const stream = self.listener.accept(self.io) catch return;
            defer stream.close(self.io);
            if (self.stopping.load(.acquire)) return;
            self.handle(stream) catch {};
        }
    }

    fn handle(self: *FakeMcp, stream: Io.net.Stream) !void {
        var read_buf: [4096]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var write_buf: [1024]u8 = undefined;
        var writer = stream.writer(self.io, &write_buf);

        var request: std.ArrayList(u8) = .empty;
        defer request.deinit(self.gpa);
        var body_len: usize = 0;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            try request.appendSlice(self.gpa, line);
            if (std.ascii.startsWithIgnoreCase(line, "content-length:"))
                body_len = try std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \r\n"), 10);
            if (line.len <= 2) break;
        }
        const body = try request.addManyAsSlice(self.gpa, body_len);
        try reader.interface.readSliceAll(body);
        try self.seen.append(self.gpa, try self.gpa.dupe(u8, request.items));
        if (hold_replies.load(.acquire)) {
            const now = reply_active.fetchAdd(1, .acq_rel) + 1;
            var seen_max = reply_max_active.load(.acquire);
            while (now > seen_max) {
                if (reply_max_active.cmpxchgWeak(seen_max, now, .acq_rel, .acquire)) |prev| {
                    seen_max = prev;
                    continue;
                }
                break;
            }
            defer _ = reply_active.fetchSub(1, .acq_rel);
            net.durationMs(20).sleep(self.io) catch {};
        }

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        if (!try self.answer(request.items, &out)) {
            // Never answered: wait for the client to give up and hang up.
            while (true) _ = reader.interface.takeByte() catch return;
        }
        try writer.interface.writeAll(out.items);
        try writer.interface.flush();
    }

    /// The response to one request, or false for none.
    fn answer(self: *FakeMcp, request: []const u8, out: *std.ArrayList(u8)) !bool {
        const has = struct {
            fn in(text: []const u8, needle: []const u8) bool {
                return std.mem.indexOf(u8, text, needle) != null;
            }
        }.in;
        if (self.flavor == .unauthorized) {
            try self.reply(out, "401 Unauthorized", "", "no");
            return true;
        }
        if (has(request, "\"method\":\"initialize\"")) {
            const frame = switch (self.flavor) {
                .alternate_version => "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\"}}",
                .unsupported_version => "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2099-01-01\"}}",
                .invalid_version => "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-03-26\\r\\nInjected: value\"}}",
                .missing_version => "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
                else => init_frame,
            };
            const event = try self.gpa.print("{s}event: message\ndata: {s}\n\n", .{ note_event, frame });
            defer self.gpa.free(event);
            try self.reply(out, "200 OK", "Content-Type: text/event-stream\r\nMcp-Session-Id: " ++ session_id ++ "\r\n", event);
        } else if (has(request, "\"method\":\"notifications/initialized\"")) {
            try self.reply(out, "202 Accepted", "", "");
        } else if (has(request, "\"method\":\"tools/list\"")) {
            if (self.flavor == .paged or self.flavor == .repeated_cursor or self.flavor == .catalog_oversize or
                self.flavor == .catalog_exact or self.flavor == .invalid_cursor or self.flavor == .failed_page)
            {
                const first = self.seen.items.len == 3;
                if (self.flavor == .failed_page and !first) {
                    try self.reply(out, "503 Service Unavailable", "", "failed second page");
                    return true;
                }
                var page = chat.JsonBuf.init(self.gpa);
                defer page.deinit();
                const w = page.writer();
                try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"tools\":[{{\"name\":\"{s}\",\"description\":", .{ @as(u64, if (first) 2 else 3), if (first) "echo" else "extra" });
                if (self.flavor == .catalog_oversize or self.flavor == .catalog_exact) {
                    var cursor_bytes: Io.Writer.Discarding = .init(&.{});
                    if (first) {
                        try cursor_bytes.writer.writeAll(",\"nextCursor\":");
                        try chat.writeJsonString(&cursor_bytes.writer, page_cursor);
                    }
                    const structure = if (first) "{\"tools\":[{\"name\":\"echo\",\"description\":\"\"}]}".len else "{\"tools\":[{\"name\":\"extra\",\"description\":\"\"}]}".len;
                    const size = if (self.flavor == .catalog_exact)
                        max_frame_bytes / 2 - structure - @as(usize, @intCast(cursor_bytes.fullCount()))
                    else
                        max_frame_bytes * 3 / 5;
                    const padding = try self.gpa.alloc(u8, size);
                    defer self.gpa.free(padding);
                    @memset(padding, 'x');
                    try chat.writeJsonString(w, padding);
                } else try chat.writeJsonString(w, if (first) "first page" else "second page");
                try w.writeAll("}");
                if (!first and self.flavor == .paged)
                    try w.writeAll(",{\"name\":\"echo\",\"description\":\"replacement\"}");
                try w.writeAll("]");
                if (first or self.flavor == .repeated_cursor) {
                    try w.writeAll(",\"nextCursor\":");
                    if (self.flavor == .invalid_cursor) try w.writeAll("123") else try chat.writeJsonString(w, page_cursor);
                }
                try w.writeAll("}}");
                try self.reply(out, "200 OK", "Content-Type: application/json\r\n", page.items());
            } else try self.reply(out, "200 OK", "Content-Type: application/json\r\n", list_frame);
        } else switch (self.flavor) {
            .normal, .alternate_version, .unsupported_version, .invalid_version, .missing_version => try self.reply(out, "200 OK", "Content-Type: text/event-stream\r\n", note_event ++ "event: message\ndata: " ++ call_frame ++ "\n\n"),
            .call_status => try self.reply(out, "500 Internal Server Error", "", "boom"),
            .no_answer => try self.reply(out, "200 OK", "Content-Type: text/event-stream\r\n", note_event),
            .oversize => {
                const pad = max_frame_bytes + 1024;
                try out.print(self.gpa, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{pad});
                try out.appendNTimes(self.gpa, 'x', pad);
            },
            .hang => return false,
            .call_error => try self.reply(out, "200 OK", "Content-Type: application/json\r\n", "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32602,\"message\":\"bad args\"}}"),
            .paged, .catalog_exact => try self.reply(out, "200 OK", "Content-Type: application/json\r\n", "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"pong\"}]}}"),
            .repeated_cursor, .catalog_oversize, .invalid_cursor, .failed_page => unreachable,
            .call_accepted => try self.reply(out, "202 Accepted", "Content-Type: application/json\r\n", call_frame),
            .call_error_status => try self.reply(out, "400 Bad Request", "Content-Type: application/json\r\n", "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32602,\"message\":\"bad args\"}}"),
            .call_deep_refusal => try self.reply(out, "400 Bad Request", "Content-Type: application/json\r\n", "{\"error\":" ++ (chat.repeat(300, "[").*) ++ "0" ++ (chat.repeat(300, "]").*) ++ "}"),
            .call_compressed => try self.replyDeflated(out, "200 OK", "application/json", call_frame),
            .call_error_status_compressed => try self.replyDeflated(out, "400 Bad Request", "application/json", "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32602,\"message\":\"bad args\"}}"),
            .unauthorized => unreachable,
        }
        return true;
    }

    /// A reply whose body is deflated on the way out, which is the same answer
    /// the plain one carries. `deflate` is the spelling this client asks for
    /// and the one `std.compress.flate` writes as zlib, so a header that says
    /// `deflate` and a reader that inflate is a pair a server and this client
    /// agree on.
    fn replyDeflated(self: *FakeMcp, out: *std.ArrayList(u8), status: []const u8, content_type: []const u8, body: []const u8) !void {
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        // The compressor writes in bursts, so the buffer it drains into is a
        // fixed chunk rather than the appending writer the plain replies use.
        var chunk: [1024]u8 = undefined;
        var sink: Io.Writer.Allocating = .init(self.gpa);
        defer sink.deinit();
        var buffer: Io.Writer = .fixed(&chunk);
        var deflate = try std.compress.flate.Compress.init(&buffer, &window, .zlib, .default);
        try deflate.writer.writeAll(body);
        try deflate.finish();
        try buffer.flush();
        try sink.writer.writeAll(chunk[0..buffer.end]);
        const headers = try self.gpa.print("Content-Type: {s}\r\nContent-Encoding: deflate\r\n", .{content_type});
        defer self.gpa.free(headers);
        try self.reply(out, status, headers, sink.written());
    }

    fn reply(self: *FakeMcp, out: *std.ArrayList(u8), status: []const u8, headers: []const u8, body: []const u8) !void {
        try out.print(self.gpa, "HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n{s}\r\n", .{ status, body.len, headers });
        try out.appendSlice(self.gpa, body);
    }
};

const page_cursor = "page\"\\?\nopaque";

/// One connected fake server: the handshake done over loopback HTTP.
fn connectFake(io: Io, arena: std.mem.Allocator, client: *std.http.Client, fake: *FakeMcp, entry: Entry) !Servers {
    var keyed = entry;
    keyed.url = try fake.url(arena);
    var env: std.process.Environ.Map = .init(arena);
    return connect(io, arena, &env, client, &.{keyed}, "test");
}

// The whole client against a real socket: an event stream with a notification
// ahead of the answer, a plain JSON answer, a 202 to the notification, and the
// session id the first answer hands out coming back on every later request
// along with the protocol revision.
test "a streamable-HTTP server is connected, listed and called over loopback" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    const fake = try FakeMcp.start(gpa, io, .normal);
    defer fake.finish();
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var servers = try connectFake(io, arena, &client, fake, .{ .name = "fake" });
    defer servers.shutdown(io);

    try std.testing.expectEqual(@as(usize, 1), servers.items.len);
    const resolved = servers.resolve("mcp__fake__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("pong", try Servers.call(io, arena, resolved, "{\"text\":\"hi\"}", net.durationMs(10_000)));
    try std.testing.expect(std.mem.indexOf(u8, try servers.toolsJson(arena), "\"description\":\"Echo text back\"") != null);

    // initialize, the notification, tools/list, tools/call.
    try std.testing.expectEqual(@as(usize, 4), fake.seen.items.len);
    const first = fake.seen.items[0];
    try std.testing.expect(std.mem.startsWith(u8, first, "POST /mcp HTTP/1.1\r\n"));
    try std.testing.expect(std.ascii.findIgnoreCase(first, "content-type: application/json\r\n") != null);
    try std.testing.expect(std.ascii.findIgnoreCase(first, "accept: application/json, text/event-stream\r\n") != null);
    // The program names itself on the wire, the same way the provider call and
    // `update` do. Left to the client library this is the toolchain's name, and
    // a server operator reading a log cannot tell which client is calling.
    try std.testing.expect(std.ascii.findIgnoreCase(first, "user-agent: " ++ net.user_agent ++ "\r\n") != null);
    try std.testing.expect(std.ascii.findIgnoreCase(first, "user-agent: zig/") == null);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"protocolVersion\":\"2025-03-26\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"clientInfo\":{\"name\":\"microagent\",\"version\":\"test\"}") != null);
    // Nothing to echo before the server has said anything.
    try std.testing.expect(std.ascii.findIgnoreCase(first, "mcp-session-id") == null);
    try std.testing.expect(std.ascii.findIgnoreCase(first, "mcp-protocol-version") == null);
    for (fake.seen.items[1..]) |later| {
        try std.testing.expect(std.ascii.findIgnoreCase(later, "mcp-session-id: " ++ FakeMcp.session_id ++ "\r\n") != null);
        try std.testing.expect(std.ascii.findIgnoreCase(later, "mcp-protocol-version: 2025-03-26\r\n") != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, fake.seen.items[1], "\"method\":\"notifications/initialized\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fake.seen.items[1], "\"id\"") == null);
}

test "MCP initialization uses a supported selected revision before sending more requests" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]FakeMcp.Flavor{ .alternate_version, .unsupported_version, .invalid_version, .missing_version }) |flavor| {
        var state = std.heap.ArenaAllocator.init(gpa);
        defer state.deinit();
        const arena = state.allocator();
        const fake = try FakeMcp.start(gpa, io, flavor);
        defer fake.finish();
        var client: std.http.Client = .{ .allocator = gpa, .io = io };
        defer client.deinit();
        var servers = try connectFake(io, arena, &client, fake, .{ .name = "fake" });
        defer servers.shutdown(io);
        if (flavor == .alternate_version) {
            const resolved = servers.resolve("mcp__fake__echo") orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("pong", try Servers.call(io, arena, resolved, "{}", net.durationMs(10_000)));
            for (fake.seen.items[1..]) |request|
                try std.testing.expect(std.ascii.findIgnoreCase(request, "mcp-protocol-version: 2025-06-18\r\n") != null);
        } else {
            try std.testing.expectEqual(@as(usize, 0), servers.items.len);
            try std.testing.expectEqual(@as(usize, 1), fake.seen.items.len);
        }
    }
    for ([_][]const u8{ "2025-06-18", "2025-03-26", "2024-11-05", "2025-11-25", "2099-01-01" }) |selected| {
        var state = std.heap.ArenaAllocator.init(gpa);
        defer state.deinit();
        const arena = state.allocator();
        const script = try std.mem.replaceOwned(u8, arena, fake_server, protocol_version, selected);
        var env: std.process.Environ.Map = .init(arena);
        var client: std.http.Client = .{ .allocator = gpa, .io = io };
        defer client.deinit();
        var servers = connect(io, arena, &env, &client, &.{.{ .name = "fake", .command = "/bin/sh", .args = &.{ "-c", script } }}, "test");
        defer servers.shutdown(io);
        try std.testing.expectEqual(@as(usize, if (std.mem.eql(u8, selected, "2099-01-01")) 0 else 1), servers.items.len);
    }
}

test "MCP discovery reads opaque catalog cursors and bounds the complete list" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_]FakeMcp.Flavor{ .paged, .catalog_exact, .repeated_cursor, .catalog_oversize, .invalid_cursor, .failed_page }) |flavor| {
        var state = std.heap.ArenaAllocator.init(gpa);
        defer state.deinit();
        const arena = state.allocator();
        const fake = try FakeMcp.start(gpa, io, flavor);
        defer fake.finish();
        var client: std.http.Client = .{ .allocator = gpa, .io = io };
        defer client.deinit();
        var servers = try connectFake(io, arena, &client, fake, .{ .name = "fake" });
        defer servers.shutdown(io);
        if (flavor == .paged or flavor == .catalog_exact) {
            try std.testing.expectEqual(@as(usize, 2), servers.items[0].tools.len);
            if (flavor == .paged) try std.testing.expectEqualStrings("first page", servers.resolve("mcp__fake__echo").?.tool.description);
            const resolved = servers.resolve("mcp__fake__extra") orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("pong", try Servers.call(io, arena, resolved, "{}", net.durationMs(10_000)));
            const second = fake.seen.items[3];
            const body_at = std.mem.indexOf(u8, second, "\r\n\r\n").? + 4;
            var parsed = try std.json.parseFromSlice(std.json.Value, gpa, second[body_at..], .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings(page_cursor, parsed.value.object.get("params").?.object.get("cursor").?.string);
        } else {
            try std.testing.expectEqual(@as(usize, 0), servers.items.len);
            try std.testing.expectEqual(@as(usize, if (flavor == .invalid_cursor) 3 else 4), fake.seen.items.len);
        }
    }
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    const script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*) printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}' ;;
        \\    *'"method":"tools/list"'*'"cursor"'*) printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"tools":[{"name":"extra"}]}}' ;;
        \\    *'"method":"tools/list"'*) printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"echo"}],"nextCursor":"stdio-page"}}' ;;
        \\    *'"method":"tools/call"'*) printf '%s\n' '{"jsonrpc":"2.0","id":4,"result":{"content":[{"type":"text","text":"pong"}]}}' ;;
        \\  esac
        \\done
    ;
    var servers = connect(io, arena, &env, &client, &.{.{ .name = "fake", .command = "/bin/sh", .args = &.{ "-c", script } }}, "test");
    defer servers.shutdown(io);
    const resolved = servers.resolve("mcp__fake__extra") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("pong", try Servers.call(io, arena, resolved, "{}", net.durationMs(10_000)));
}

// A preset's shape against a real socket: the tool table exists before
// anything is sent, so the server is asked for nothing until the model calls a
// tool, and the handshake rides along with that call. The tool the model named
// is looked up again in the answer, which is what makes a server that renamed
// it a sentence rather than a `tools/call` for a name it does not have.
test "a lazy server is handshaken by its first call, not before it" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    const fake = try FakeMcp.start(gpa, io, .normal);
    defer fake.finish();
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const advertised = [_]Tool{.{
        .name = "echo",
        .exposed = "mcp__fake__echo",
        .description = "from the table in this binary",
        .schema = "{\"type\":\"object\"}",
    }};
    var storage: [1]Server = .{.{
        .name = "fake",
        .run_arena = arena,
        .transport = .{ .http = .{
            .client = &client,
            .uri = try std.Uri.parse(try fake.url(arena)),
            .timeout_ms = 10_000,
        } },
        .tools = &advertised,
        .lazy = true,
        .client_version = "test",
    }};
    var servers: Servers = .{ .items = &storage };
    defer servers.shutdown(io);

    // Nothing has been sent: the schema the model sees came from this binary.
    try std.testing.expectEqual(@as(usize, 0), fake.seen.items.len);
    const resolved = servers.resolve("mcp__fake__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("pong", try Servers.call(io, arena, resolved, "{\"text\":\"hi\"}", net.durationMs(10_000)));
    try std.testing.expect(!storage[0].lazy);
    // initialize, the notification, tools/list, tools/call.
    try std.testing.expectEqual(@as(usize, 4), fake.seen.items.len);
    try std.testing.expect(std.mem.indexOf(u8, fake.seen.items[2], "\"method\":\"tools/list\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fake.seen.items[3], "\"method\":\"tools/call\"") != null);
}

// A lazy server's first call arrives with the arena of the turn that made it,
// and that arena is reset at the top of the next turn. What the handshake
// leaves in the server is read back on every later turn, and by the schema of
// every request, so it is built from the run's allocator. This poisons the
// turn's arena once the call is done and reads the table again the way the
// next turn does: a table built from the turn arena is a pointer into memory
// the arena has already handed out, and the name the model sends no longer
// resolves.
test "a lazy server's tool table outlives the turn arena it was fetched with" {
    const gpa = std.testing.allocator;
    var run_state = std.heap.ArenaAllocator.init(gpa);
    defer run_state.deinit();
    const run = run_state.allocator();
    const io = std.testing.io;

    const fake = try FakeMcp.start(gpa, io, .normal);
    defer fake.finish();
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const advertised = [_]Tool{.{
        .name = "echo",
        .exposed = "mcp__fake__echo",
        .description = "from the table in this binary",
        .schema = "{\"type\":\"object\"}",
    }};
    var storage: [1]Server = .{.{
        .name = "fake",
        .run_arena = run,
        .transport = .{ .http = .{
            .client = &client,
            .uri = try std.Uri.parse(try fake.url(run)),
            .timeout_ms = 10_000,
        } },
        .tools = &advertised,
        .lazy = true,
        .client_version = "test",
    }};
    var servers: Servers = .{ .items = &storage };
    defer servers.shutdown(io);

    // The arena a turn hands the tool calls it runs, reset at the top of every
    // turn and reused for whatever the next one allocates first.
    var turn_state = std.heap.ArenaAllocator.init(gpa);
    defer turn_state.deinit();
    const turn = turn_state.allocator();

    const resolved = servers.resolve("mcp__fake__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("pong", try Servers.call(io, turn, resolved, "{\"text\":\"hi\"}", net.durationMs(10_000)));
    try std.testing.expect(!storage[0].lazy);

    const span = @max(@sizeOf(Tool) * storage[0].tools.len, 64);
    _ = turn_state.reset(.{ .retain_with_limit = 0 });
    const poison = try turn.alloc(u8, span);
    @memset(poison, 0xff);

    const again = servers.resolve("mcp__fake__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("mcp__fake__echo", again.tool.exposed);
    try std.testing.expectEqualStrings("echo", again.tool.name);
    try std.testing.expect(std.mem.indexOf(u8, again.tool.schema, "\"properties\"") != null);
    try std.testing.expectEqual(@as(usize, 1), servers.toolCount());
}

test "the key is sent as a bearer token in Authorization and raw in any other header" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    const fake = try FakeMcp.start(gpa, io, .normal);
    defer fake.finish();
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    var bearer = try connectFake(io, arena, &client, fake, .{ .name = "one", .api_key = "s3cret", .api_key_env = "K" });
    defer bearer.shutdown(io);
    var custom = try connectFake(io, arena, &client, fake, .{ .name = "two", .api_key = "s3cret", .api_key_header = "X-Api-Key" });
    defer custom.shutdown(io);
    var keyless = try connectFake(io, arena, &client, fake, .{ .name = "three" });
    defer keyless.shutdown(io);
    try std.testing.expectEqual(@as(usize, 1), bearer.items.len);
    try std.testing.expectEqual(@as(usize, 1), custom.items.len);
    try std.testing.expectEqual(@as(usize, 1), keyless.items.len);

    // Three handshakes of three requests, in order.
    try std.testing.expectEqual(@as(usize, 9), fake.seen.items.len);
    for (fake.seen.items[0..3]) |raw| {
        try std.testing.expect(std.ascii.findIgnoreCase(raw, "authorization: Bearer s3cret\r\n") != null);
        try std.testing.expect(std.ascii.findIgnoreCase(raw, "x-api-key") == null);
    }
    for (fake.seen.items[3..6]) |raw| {
        try std.testing.expect(std.ascii.findIgnoreCase(raw, "x-api-key: s3cret\r\n") != null);
        try std.testing.expect(std.ascii.findIgnoreCase(raw, "authorization") == null);
        try std.testing.expect(std.mem.indexOf(u8, raw, "Bearer") == null);
    }
    for (fake.seen.items[6..9]) |raw| {
        try std.testing.expect(std.ascii.findIgnoreCase(raw, "authorization") == null);
        try std.testing.expect(std.ascii.findIgnoreCase(raw, "s3cret") == null);
    }
}

test "a remote server that refuses the handshake is skipped, and one that fails a call says why" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const closed = try FakeMcp.start(gpa, io, .unauthorized);
    defer closed.finish();
    var none = try connectFake(io, arena, &client, closed, .{ .name = "closed" });
    defer none.shutdown(io);
    try std.testing.expectEqual(@as(usize, 0), none.items.len);

    // A url nothing listens on is the same skip, not a failed run.
    const gone = try FakeMcp.start(gpa, io, .normal);
    const dead_url = try gone.url(arena);
    gone.finish();
    var env: std.process.Environ.Map = .init(arena);
    var refused = connect(io, arena, &env, &client, &.{.{ .name = "gone", .url = dead_url }}, "test");
    defer refused.shutdown(io);
    try std.testing.expectEqual(@as(usize, 0), refused.items.len);

    // A url that is not https, and not this machine, is never contacted.
    var clear = connect(io, arena, &env, &client, &.{.{ .name = "clear", .url = "http://mcp.example.com/mcp" }}, "test");
    defer clear.shutdown(io);
    try std.testing.expectEqual(@as(usize, 0), clear.items.len);

    const status = try FakeMcp.start(gpa, io, .call_status);
    defer status.finish();
    var failing = try connectFake(io, arena, &client, status, .{ .name = "fail" });
    defer failing.shutdown(io);
    const call = failing.resolve("mcp__fail__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("error: MCP server fail refused mcp__fail__echo: HTTP 500", try Servers.call(io, arena, call, "{}", net.durationMs(10_000)));
    // A refusal is the server's answer, not the end of it: the next call is made.
    try std.testing.expect(!call.server.dead);

    const refusing = try FakeMcp.start(gpa, io, .call_error);
    defer refusing.finish();
    var erroring = try connectFake(io, arena, &client, refusing, .{ .name = "err" });
    defer erroring.shutdown(io);
    const errored = erroring.resolve("mcp__err__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("error: MCP server err refused mcp__err__echo: bad args (code -32602)", try Servers.call(io, arena, errored, "{}", net.durationMs(10_000)));
}

// Two statuses the request path used to refuse, both of which the transport
// allows and neither of which says the request was wrong.
//
// A request answered `202` is not an error: the streamable-HTTP transport lets
// a server accept a request and answer it out of band, and the frame in the
// body is the answer. Only the 4xx and 5xx classes are refusals, so this
// succeeds the way the `200` path does.
//
// A refusal whose body is a JSON-RPC error carries the server's own reason, and
// that reason is what the model needs to act on. Reading the body is the same
// parse a `200` carrying an error frame already goes through, so the two agree
// on the sentence, and a body that is not JSON still says the status.
test "a request answered 202 succeeds, and a refusal carries the server's reason" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const accepted = try FakeMcp.start(gpa, io, .call_accepted);
    defer accepted.finish();
    var ok_servers = try connectFake(io, arena, &client, accepted, .{ .name = "ok" });
    defer ok_servers.shutdown(io);
    const ok_call = ok_servers.resolve("mcp__ok__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("pong", try Servers.call(io, arena, ok_call, "{}", net.durationMs(10_000)));

    const bad = try FakeMcp.start(gpa, io, .call_error_status);
    defer bad.finish();
    var bad_servers = try connectFake(io, arena, &client, bad, .{ .name = "bad" });
    defer bad_servers.shutdown(io);
    const bad_call = bad_servers.resolve("mcp__bad__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "error: MCP server bad refused mcp__bad__echo: bad args (code -32602) (HTTP 400)",
        try Servers.call(io, arena, bad_call, "{}", net.durationMs(10_000)),
    );
}

// A server is free to deflate a frame, and the request asks it to: the client
// sends `accept-encoding: gzip, deflate` on every request, so an answer
// arriving that way is the ordinary case rather than a surprise. The answer and
// the refusal are read the same way the plain ones are, and the reason a
// refusal carries is the server's own rather than a parse fault.
test "a deflated answer and a deflated refusal are read like the plain ones" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const fake = try FakeMcp.start(gpa, io, .call_compressed);
    defer fake.finish();
    var servers = try connectFake(io, arena, &client, fake, .{ .name = "zip" });
    defer servers.shutdown(io);
    const call = servers.resolve("mcp__zip__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("pong", try Servers.call(io, arena, call, "{}", net.durationMs(10_000)));
    try std.testing.expect(std.ascii.findIgnoreCase(fake.seen.items[3], "accept-encoding: gzip, deflate\r\n") != null);

    const bad = try FakeMcp.start(gpa, io, .call_error_status_compressed);
    defer bad.finish();
    var bad_servers = try connectFake(io, arena, &client, bad, .{ .name = "zipped" });
    defer bad_servers.shutdown(io);
    const bad_call = bad_servers.resolve("mcp__zipped__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "error: MCP server zipped refused mcp__zipped__echo: bad args (code -32602) (HTTP 400)",
        try Servers.call(io, arena, bad_call, "{}", net.durationMs(10_000)),
    );
}

test "a refusing HTTP body obeys the shared JSON depth guard" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    const fake = try FakeMcp.start(gpa, io, .call_deep_refusal);
    defer fake.finish();
    var servers = try connectFake(io, arena, &client, fake, .{ .name = "deep" });
    defer servers.shutdown(io);
    const call = servers.resolve("mcp__deep__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("error: MCP server deep refused mcp__deep__echo: HTTP 400", try Servers.call(io, arena, call, "{}", net.durationMs(10_000)));
    try std.testing.expect(call.server.dead);
}

test "remote servers connect together, keep the config order, and one that fails is skipped" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const first = try FakeMcp.start(gpa, io, .normal);
    defer first.finish();
    const refusing = try FakeMcp.start(gpa, io, .unauthorized);
    defer refusing.finish();
    const last = try FakeMcp.start(gpa, io, .normal);
    defer last.finish();

    var env: std.process.Environ.Map = .init(arena);
    const entries = [_]Entry{
        .{ .name = "one", .url = try first.url(arena) },
        .{ .name = "two", .url = try refusing.url(arena) },
        .{ .name = "three", .url = try last.url(arena) },
    };
    var servers = connect(io, arena, &env, &client, &entries, "test");
    defer servers.shutdown(io);

    try std.testing.expectEqual(@as(usize, 2), servers.items.len);
    try std.testing.expectEqualStrings("one", servers.items[0].name);
    try std.testing.expectEqualStrings("three", servers.items[1].name);
    const json = try servers.toolsJson(arena);
    try std.testing.expect(std.mem.indexOf(u8, json, "mcp__one__echo").? < std.mem.indexOf(u8, json, "mcp__three__echo").?);
}

test "concurrent handshakes keep an odd tail in config order, byte for byte as one thread would" {
    // `connect` reads its parallel results back in config order, so a pool
    // that drops or repeats the tail of an odd batch, or a slot written from
    // the wrong job, shows here rather than in a run: 5 remote servers make
    // an odd batch, and an even count could hide a dropped tail a full round
    // of workers never misses. The threaded
    // run is compared with the one-thread form (`std.testing.io` refuses
    // `concurrent`, so every handshake runs inline) down to the bytes of the
    // tool schema `connect` builds, and each server's own call is checked:
    // a table crossed between workers resolves under the wrong exposed name
    // or not at all. The threaded run must also prove it ran threaded:
    // FakeMcp holds each reply briefly while `hold_replies` is set, so on a
    // multi-CPU machine two handshakes overlap -- without that, every
    // assertion here also passes if `connect` fell back to the inline form
    // and compared the one-thread code with itself.
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const threaded_io = threaded.io();
    const cpu_count = std.Thread.getCpuCount() catch 1;
    FakeMcp.reply_active.store(0, .release);
    FakeMcp.reply_max_active.store(0, .release);
    FakeMcp.hold_replies.store(true, .release);
    defer FakeMcp.hold_replies.store(false, .release);

    const count = 5;
    // Both shapes: the threaded io of a run, and the inline io every other
    // test here uses. Each run starts its own fakes and arena, so nothing is
    // shared between the two forms except the expected bytes.
    const Shape = struct {
        io: Io,
        servers: Servers,
        schema: []const u8,
        fakes: []*FakeMcp,
        state: *std.heap.ArenaAllocator,
        // The servers' http transport borrows this client, so it outlives
        // `run` and is ended in `stop`, after the servers are shut down.
        client: *std.http.Client,
        fn run(io: Io) !@This() {
            var out: @This() = undefined;
            out.io = io;
            out.state = try gpa.create(std.heap.ArenaAllocator);
            out.state.* = std.heap.ArenaAllocator.init(gpa);
            const arena = out.state.allocator();
            out.fakes = try gpa.alloc(*FakeMcp, count);
            for (out.fakes) |*slot| slot.* = try FakeMcp.start(gpa, io, .normal);
            out.client = try gpa.create(std.http.Client);
            out.client.* = .{ .allocator = gpa, .io = io };
            var env: std.process.Environ.Map = .init(arena);
            const entries = try arena.alloc(Entry, count);
            for (entries, 0..) |*entry, index| {
                entry.* = .{ .name = try arena.print("tail{d}", .{index}) };
                entry.url = try out.fakes[index].url(arena);
            }
            out.servers = connect(io, arena, &env, out.client, entries, "test");
            out.schema = try out.servers.toolsJson(arena);
            return out;
        }
        fn stop(self: *@This()) void {
            self.servers.shutdown(self.io);
            self.client.deinit();
            gpa.destroy(self.client);
            for (self.fakes) |fake| fake.finish();
            gpa.free(self.fakes);
            self.state.deinit();
            gpa.destroy(self.state);
        }
    };
    var threaded_run = try Shape.run(threaded_io);
    defer threaded_run.stop();
    if (cpu_count > 1)
        try std.testing.expect(FakeMcp.reply_max_active.load(.acquire) >= 2);
    FakeMcp.hold_replies.store(false, .release);
    var inline_run = try Shape.run(std.testing.io);
    defer inline_run.stop();

    try std.testing.expectEqual(@as(usize, count), threaded_run.servers.items.len);
    try std.testing.expectEqual(@as(usize, count), inline_run.servers.items.len);
    // Config order, not completion order: the names read back are the file's.
    for (threaded_run.servers.items, 0..) |*server, index| {
        const arena = threaded_run.state.allocator();
        try std.testing.expectEqualStrings(try arena.print("tail{d}", .{index}), server.name);
        const exposed = try arena.print("mcp__tail{d}__echo", .{index});
        const resolved = threaded_run.servers.resolve(exposed) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(server.name, resolved.server.name);
        try std.testing.expectEqualStrings("pong", try Servers.call(threaded_io, arena, resolved, "{}", net.durationMs(10_000)));
    }
    // Byte for byte the one-thread form: the schema the model is offered.
    try std.testing.expectEqualSlices(u8, inline_run.schema, threaded_run.schema);
    try std.testing.expectEqual(inline_run.servers.toolCount(), threaded_run.servers.toolCount());
}

test "a stream that ends without the answer, and a body past the ceiling, are errors" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const silent = try FakeMcp.start(gpa, io, .no_answer);
    defer silent.finish();
    var quiet = try connectFake(io, arena, &client, silent, .{ .name = "quiet" });
    defer quiet.shutdown(io);
    const asked = quiet.resolve("mcp__quiet__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("error: MCP server quiet did not answer mcp__quiet__echo (StreamEndedWithoutAnswer)", try Servers.call(io, arena, asked, "{}", net.durationMs(10_000)));

    const big = try FakeMcp.start(gpa, io, .oversize);
    defer big.finish();
    var flood = try connectFake(io, arena, &client, big, .{ .name = "flood" });
    defer flood.shutdown(io);
    const flooded = flood.resolve("mcp__flood__echo") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("error: MCP server flood did not answer mcp__flood__echo (ResponseTooLarge)", try Servers.call(io, arena, flooded, "{}", net.durationMs(10_000)));
}

// A server that reads the call and says nothing costs the call its deadline and
// nothing more: the test would hang on a client that waited for it, so the
// bound is asserted on the clock as well as on the answer.
test "a remote server that never answers a call times out and is not asked again" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const fake = try FakeMcp.start(gpa, io, .hang);
    defer fake.finish();
    var servers = try connectFake(io, arena, &client, fake, .{ .name = "slow" });
    defer servers.shutdown(io);
    const resolved = servers.resolve("mcp__slow__echo") orelse return error.TestUnexpectedResult;

    const started = Io.Timestamp.now(io, .awake);
    const first = try Servers.call(io, arena, resolved, "{}", net.durationMs(400));
    const took_ms = net.gapMs(started.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds);
    try std.testing.expectEqualStrings("error: MCP server slow did not answer mcp__slow__echo (Timeout)", first);
    try std.testing.expect(took_ms < 5_000);
    try std.testing.expect(resolved.server.dead);
    try std.testing.expectEqualStrings("error: MCP server slow is no longer running (Timeout)", try Servers.call(io, arena, resolved, "{}", net.durationMs(400)));
}

// A caller deadline centuries out is carried in `i96` nanoseconds and is
// wider than a `u64` millisecond count. `post` saturates that count rather
// than reading the narrowing failure as zero: zero is the expiry the check
// below acts on, so the old cast answered `Timeout` for a call that had
// almost its whole window left, without sending anything. The deadline is
// phrased on `.awake`, the clock `durationMs` hands a relative timeout on,
// and a millisecond later than this read is still past every `u64` count.
test "a remote call under a far-future deadline is sent, not read as expired" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    const fake = try FakeMcp.start(gpa, io, .normal);
    defer fake.finish();
    var servers = try connectFake(io, arena, &client, fake, .{ .name = "far" });
    defer servers.shutdown(io);
    const resolved = servers.resolve("mcp__far__echo") orelse return error.TestUnexpectedResult;

    const far_deadline: Io.Timeout = .{ .deadline = .{
        .raw = .{ .nanoseconds = Io.Timestamp.now(io, .awake).nanoseconds + std.math.maxInt(u64) * std.time.ns_per_s },
        .clock = .awake,
    } };
    try std.testing.expectEqualStrings("pong", try Servers.call(io, arena, resolved, "{}", far_deadline));
    try std.testing.expect(!resolved.server.dead);

    // A deadline under a millisecond away is live, not spent: truncating
    // its remainder to whole milliseconds read it as expired and refused
    // to send, so `post` rounds the left count up instead. Proving the
    // round-up from here would be a race (the fake may or may not beat a
    // one-millisecond race), so what is pinned is the part `post`
    // decides itself: a spent clock reads Timeout without marking the
    // synchronous server gone quiet, which the round-up keeps.
    _ = try Servers.call(io, arena, resolved, "{}", .{ .deadline = .{
        .raw = .{ .nanoseconds = Io.Timestamp.now(io, .awake).nanoseconds - std.time.ns_per_s },
        .clock = .awake,
    } });
    try std.testing.expect(!resolved.server.dead);

    // A deadline under a millisecond in the past is spent too: its
    // truncated millisecond quotient is zero, and rounding the
    // (negative) remainder up read it as a millisecond of life left and
    // sent the call. `post` decides this itself, before anything is
    // sent, so the fake's seen list names whether a frame was written:
    // unchanged here, grown by the call above it. The sub-millisecond
    // past deadline must likewise leave it unchanged and the server alive.
    const seen_before = fake.seen.items.len;
    _ = try Servers.call(io, arena, resolved, "{}", .{ .deadline = .{
        .raw = .{ .nanoseconds = Io.Timestamp.now(io, .awake).nanoseconds - 1 },
        .clock = .awake,
    } });
    try std.testing.expectEqual(seen_before, fake.seen.items.len);
    try std.testing.expect(!resolved.server.dead);
}

// The reader every remote answer goes through, fed bytes the way a server
// broken or hostile would send them. Whatever the body, it ends in an answer or
// an error inside the ceiling, and a result it returns is one the frame reader
// then turns into a bounded tool result.
test "a fuzzed remote body is an answer or an error, never a crash" {
    try std.testing.fuzz({}, fuzzBody, .{ .corpus = &body_corpus });
}

const body_corpus = [_][]const u8{
    "",
    "\n\n",
    "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n",
    "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
    "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\r\ndata: \"result\":{}}\r\n\r\n",
    ": comment\ndata:\n\ndata: [1]\n\ndata: {\"id\":2}\n\n",
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"a\"}]}}",
    "[{\"jsonrpc\":\"2.0\",\"method\":\"n\"},{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}]",
    "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":1,\"message\":\"no\"}}",
    "not json",
};

fn fuzzBody(_: void, smith: *std.testing.Smith) !void {
    var raw: [16 * 1024]u8 = undefined;
    const bytes: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];
    for ([_]bool{ true, false }) |is_sse| {
        var state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer state.deinit();
        const arena = state.allocator();
        var server: Server = .{ .name = "fuzz", .run_arena = arena, .transport = undefined, .tools = &.{} };
        var reader: Io.Reader = .fixed(bytes);
        var stopped_early = false;
        const answer = server.readAnswer(arena, &reader, is_sse, 1, &stopped_early) catch continue;
        if (answer == .object) _ = try resultText(arena, "fuzz", answer);
    }
}

// A stdio server that exits leaves a child process, a process-group slot in
// the interrupt table and a read buffer behind it. Marking it dead stops the
// next call from asking again, but the run can be long: a REPL, or a review
// that spends three hundred turns. So the child is stopped where the server is
// found gone, rather than at the end of a run that may be far off, and the
// run's own shutdown is then a second reap of a server that is already stopped.
// Both halves are here, because either one alone passes: without the release
// the group is still published after the call, and without the second reap the
// shutdown would free a buffer this call already freed.
test "a stdio server that stopped answering gives its child back, and shutting down again is safe" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A server that answers the handshake and exits before the first call, so
    // what the call finds is a pipe whose other end is gone rather than a
    // server that is merely slow.
    try tmp.dir.writeFile(io, .{ .sub_path = "quitter.sh", .data =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"quitter","version":"1"}}}' ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"echo","description":"Echo text back","inputSchema":{"type":"object"}}]}}' ;;
        \\  esac
        \\done
        \\exit 0
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const script = try std.fs.path.join(arena, &.{ base, "quitter.sh" });

    var env: std.process.Environ.Map = .init(arena);
    const entries = [_]Entry{.{ .name = "quitter", .command = "/bin/sh", .args = &.{script} }};
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var servers = connect(io, arena, &env, &client, &entries, "test");
    defer servers.shutdown(io);

    try std.testing.expectEqual(@as(usize, 1), servers.items.len);
    // The connected server holds one published process group: the one the
    // interrupt handler has to be able to reach.
    try std.testing.expectEqual(@as(usize, 1), tool_mod.liveChildGroups());

    const resolved = servers.resolve("mcp__quitter__echo").?;
    // The server is gone by the time the call asks, so the call says so and the
    // answer is a sentence rather than a hang.
    const said = try Servers.call(io, arena, resolved, "{\"text\":\"hi\"}", net.durationMs(10_000));
    try std.testing.expect(std.mem.indexOf(u8, said, "did not answer") != null);
    try std.testing.expect(servers.items[0].dead);

    // The group is handed back by the call that found the server gone, not by
    // the shutdown above: this is the whole point, and it is read before any
    // later call could have released it.
    try std.testing.expectEqual(@as(usize, 0), tool_mod.liveChildGroups());
    // And the server is not asked again.
    const again = try Servers.call(io, arena, resolved, "{\"text\":\"hi\"}", net.durationMs(10_000));
    try std.testing.expect(std.mem.indexOf(u8, again, "no longer running") != null);
}

test "a stdio server stderr drain escapes terminal bytes" {
    const gpa = std.testing.allocator;
    var state = std.heap.ArenaAllocator.init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "noisy.sh", .data = "printf '%b' 'diag\\033]8;;http://evil\\007before\\033[2J after\\302\\23331m\\nplain line\\n' 1>&2\n" });
    const script = try std.fs.path.join(arena, &.{ base, "noisy.sh" });
    var envmap: std.process.Environ.Map = .init(arena);
    try envmap.put("PATH", "/bin:/usr/bin");
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", script },
        .pgid = 0,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    _ = &envmap;
    // Detached before `wait` for the reason `reap` gives: its cleanup closes
    // non-null pipe handles, and the drain may be reading this one.
    const stderr_file = child.stderr.?;
    child.stderr = null;
    const thread = try std.Thread.spawn(.{}, Server.drainStderr, .{ io, stderr_file });
    _ = child.wait(io) catch {};
    // The drain owns and has closed the handle by the time the join returns.
    thread.join();
    const shown = chat.terminalSafe(arena, "diag\x1b]8;;http://evil\x07before\x1b[2J after\u{009b}31m\nplain line\n");
    try std.testing.expect(std.mem.indexOfScalar(u8, shown, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, shown, 0x07) == null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "plain line") != null);
}
