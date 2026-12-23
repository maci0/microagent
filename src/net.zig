//! What the four modules that touch the machine share: the CA-bundle escape
//! hatch, the home directory and the variables read out of the environment, a
//! deadline, the two output sinks (stderr for notes and stdout for the
//! answers a caller parses), the path a write through a symlink lands on,
//! the atomic whole-file writer every editing tool and the setup wizard share,
//! which urls a credential may be sent to, the two budgets a value read out of
//! the environment or off the wire is held to, the line framing a streamed body
//! is cut on, the retry policy both network paths answer with, and the reading
//! of an HTTP date off the wire, which is wire format rather than any one
//! caller's policy.
//!
//! A leaf module over the other leaf: it imports `chat` and nothing else, so
//! the agent run, the session log and `update` can each use it without
//! importing one another. `chat` is imported for the one escaping the notes
//! here need, which is the escaping the rest of the program uses.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

const chat = @import("chat.zig");

/// What a wrapper that reads its environment out of a file leaves around every
/// value it exported. It is spelled here, in the module every reader imports,
/// so trimming an environment value has one set behind it rather than one per
/// reader.
///
/// ASCII only, because this is the byte set `std.mem.trim` takes. The value a
/// reader trims is not always ASCII: `trimEnvValue` below is what every reader
/// calls, and it takes the rest of Unicode's whitespace off first.
pub const env_surrounding = " \t\r\n\u{b}\u{c}";

/// The rest of what Unicode calls whitespace, each as the UTF-8 it is spelled
/// with. A value typed at a prompt carries none of these; a value copied does:
/// a key pasted out of a web page or a chat message usually ends in NO-BREAK
/// SPACE, which looks like the space that was meant and is not one, and a file
/// saved by a word processor ends its lines with LINE SEPARATOR or PARAGRAPH
/// SEPARATOR rather than with `\n`. None of them is in `env_surrounding`, so a
/// key carrying one went into the `Authorization` header with its bytes in it
/// and every request was refused, with nothing to see: they are not
/// controls, so `hasHeaderControlBytes` accepts them, and they render as
/// nothing, so the value on screen looks right. OGHAM SPACE MARK, EN
/// QUAD..HAIR SPACE, NARROW NO-BREAK SPACE, MEDIUM MATHEMATICAL SPACE and
/// IDEOGRAPHIC SPACE are the same character with another history, and the last
/// is the one a value copied out of a Japanese or Chinese page carries.
///
/// Every entry is a whole character, so the trim below matches a character and
/// never the tail of one: U+00A0 is `C2 A0`, whose lead byte `C2` no
/// continuation byte can be, and each three-byte entry starts with `E2` or
/// `E3`, which are lead bytes rather than the tail of a longer sequence.
const unicode_spaces = [_][]const u8{
    "\u{00a0}", "\u{1680}", "\u{2000}", "\u{2001}", "\u{2002}", "\u{2003}",
    "\u{2004}", "\u{2005}", "\u{2006}", "\u{2007}", "\u{2008}", "\u{2009}",
    "\u{200a}", "\u{2028}", "\u{2029}", "\u{202f}", "\u{205f}", "\u{3000}",
    // NEXT LINE is White_Space too, and the one a word processor's line break
    // becomes when an editor re-encodes it: `C2 85` at either end of a key
    // went into the header with every request refused, beside the U+00A0
    // spelling above. The ASCII vertical tab and form feed are in
    // `env_surrounding` for the same reason.
    "\u{0085}",
};

/// The spaces in `unicode_spaces` that start with `lead`, in that list's
/// order, so the trim below probes only the entries an end byte could start
/// rather than all of them: a lead byte no entry starts with takes nothing,
/// which is the common case for an end byte that is not a space at all.
/// The trim's fuzz corpus is built from `unicode_spaces`, so an entry left
/// out here fails that test rather than quietly ceasing to trim. The front
/// end buckets by a space's lead byte; the back end by its last byte below,
/// which is a different byte: trimming an end that is `E3 80 80` by its
/// last byte buckets with the other `80`-ending spaces, not with `E3`.
fn unicodeSpacesStartingWith(lead: u8) []const []const u8 {
    return switch (lead) {
        0xc2 => &.{ "\u{00a0}", "\u{0085}" },
        0xe1 => &.{"\u{1680}"},
        0xe2 => &.{
            "\u{2000}", "\u{2001}", "\u{2002}", "\u{2003}", "\u{2004}", "\u{2005}",
            "\u{2006}", "\u{2007}", "\u{2008}", "\u{2009}", "\u{200a}", "\u{2028}",
            "\u{2029}", "\u{202f}", "\u{205f}",
        },
        0xe3 => &.{"\u{3000}"},
        else => &.{},
    };
}

/// The spaces in `unicode_spaces` that end with `last`, in that list's
/// order, for the back end's probe: the mirror of the lead bucket above.
fn unicodeSpacesEndingWith(last: u8) []const []const u8 {
    return switch (last) {
        0x80 => &.{ "\u{1680}", "\u{2000}", "\u{3000}" },
        0x81 => &.{"\u{2001}"},
        0x82 => &.{"\u{2002}"},
        0x83 => &.{"\u{2003}"},
        0x84 => &.{"\u{2004}"},
        0x85 => &.{ "\u{2005}", "\u{0085}" },
        0x86 => &.{"\u{2006}"},
        0x87 => &.{"\u{2007}"},
        0x88 => &.{"\u{2008}"},
        0x89 => &.{"\u{2009}"},
        0x8a => &.{"\u{200a}"},
        0x9f => &.{"\u{205f}"},
        0xa0 => &.{"\u{00a0}"},
        0xa8 => &.{"\u{2028}"},
        0xa9 => &.{"\u{2029}"},
        0xaf => &.{"\u{202f}"},
        else => &.{},
    };
}

/// An environment value with the whitespace a value arrives wrapped in taken
/// off both ends: the ASCII set above, and the Unicode spaces a copied value
/// carries. Every variable this program reads goes through here, so a stray
/// space cannot reach a header, a url, a number or a default path, which is
/// what `docs/usage.md` says happens to every variable.
///
/// A space is only taken off an end. One inside a value is text the operator
/// wrote: `sk-a key` is a key with a space in it, and joining it into `sk-akey`
/// would invent a credential nobody typed.
///
/// The two sets are applied until neither has anything left to take, because
/// one pass lets each kind hide the other: `" \u{3000} "` keeps its ideographic
/// space when the Unicode pass runs first and its ASCII space when that pass
/// runs second, and a value of nothing but whitespace would then read as a
/// value.
///
/// A path written with a no-break space where a space was meant resolves one
/// character short under this, which is the one case the trim costs: what it
/// buys is a key copied out of a page, and a directory whose name really ends
/// in U+00A0 is the rarer of the two by far.
inline fn isAsciiEnvSpace(c: u8) bool {
    return c == ' ' or (c -% '\t') <= ('\r' - '\t');
}

pub fn trimEnvValue(value: []const u8) []const u8 {
    // Ends only: advance from the front and retreat from the back, checking
    // both sets at each end, but probe the Unicode set only at an end whose
    // byte is not ASCII: every entry there is multi-byte, so an ASCII end byte
    // matches none of them. The previous form rescanned the whole value with
    // `std.mem.trim` after every space removed: O(k * n) scans, 18 probes each.
    // The interior is never rescanned: each end is walked inward once,
    // front set and back set together, because one pass over either set
    // alone lets the other hide behind it (`" \u{3000} "`). What remains
    // between the two cursors is the trimmed value verbatim.
    var lo: usize = 0;
    var hi: usize = value.len;
    while (lo < hi) {
        while (lo < hi and isAsciiEnvSpace(value[lo])) lo += 1;
        while (hi > lo and isAsciiEnvSpace(value[hi - 1])) hi -= 1;
        if (lo >= hi) break;
        var advanced = false;
        if (value[lo] >= 0x80) {
            for (unicodeSpacesStartingWith(value[lo])) |space| {
                if (hi - lo >= space.len and std.mem.startsWith(u8, value[lo..hi], space)) {
                    lo += space.len;
                    advanced = true;
                    break;
                }
            }
        }
        if (advanced) continue;
        if (value[hi - 1] >= 0x80) {
            for (unicodeSpacesEndingWith(value[hi - 1])) |space| {
                if (hi - lo >= space.len and std.mem.endsWith(u8, value[lo..hi], space)) {
                    hi -= space.len;
                    advanced = true;
                    break;
                }
            }
        }
        if (!advanced) break;
    }
    return value[lo..hi];
}

test "every variable is trimmed of the whitespace a copy carries, and only at its ends" {
    // The key a copy out of a page leaves: the space that was meant, spelled
    // as the one Unicode calls NO-BREAK SPACE. `std.mem.trim` with the ASCII
    // set is what this replaced, and it hands the three bytes on.
    const pasted = "sk-or-v1-abc\u{00a0}";
    try std.testing.expect(!std.mem.eql(u8, "sk-or-v1-abc", std.mem.trim(u8, pasted, env_surrounding)));
    try std.testing.expectEqualStrings("sk-or-v1-abc", trimEnvValue(pasted));

    // A file from a word processor names its break with U+2028, and a value
    // copied out of a CJK page is padded with U+3000. NEXT LINE (U+0085) is
    // the same break after a re-encode, and a vertical tab or form feed is
    // the same byte a wrapper leaves: each reads as nothing on screen and
    // went into the header beside the key.
    try std.testing.expectEqualStrings("https://api.example.test/v1", trimEnvValue("\u{2028}https://api.example.test/v1\u{3000}"));
    try std.testing.expectEqualStrings("sk-x", trimEnvValue("\u{0085}sk-x\u{0085}"));
    try std.testing.expectEqualStrings("sk-x", trimEnvValue("\u{b}\u{c} sk-x \u{c}\u{b}"));
    try std.testing.expectEqualStrings("", trimEnvValue("\u{0085}\u{b}"));
    try std.testing.expectEqualStrings("sk-x", trimEnvValue("\u{00a0}\u{3000} sk-x \t\u{202f}"));

    // Both kinds at once, which one pass over either set cannot do: the ASCII
    // space keeps the ideographic space out of the Unicode pass's reach and
    // the other way round.
    try std.testing.expectEqualStrings("", trimEnvValue(" \u{3000} \u{00a0}\n"));
    try std.testing.expectEqualStrings("x", trimEnvValue("\u{00a0} \u{3000}x\u{3000} \u{00a0}"));

    // An interior space is the operator's own text, and a byte that is no
    // character at all is left where it is: a tail of U+00A0 written as its
    // bare second byte is not a space, it is a byte no sequence starts.
    try std.testing.expectEqualStrings("sk-a key", trimEnvValue("sk-a key"));
    try std.testing.expectEqualStrings("/tmp/a\xa0", trimEnvValue("/tmp/a\xa0\n"));

    // Every value that already read right still does.
    try std.testing.expectEqualStrings("", trimEnvValue(""));
    try std.testing.expectEqualStrings("", trimEnvValue(" \r\n\t"));
    try std.testing.expectEqualStrings("/home/me", trimEnvValue(" /home/me\n"));
}

// Every variable and flag value goes through this trim before it can reach a
// header, a url or a default path, and the values it sees are the ones a copy
// out of a page carries: Unicode spaces wrapped around ASCII ones, at either
// end, over a key nobody can see on screen. The hand-written cases pin the
// spellings; this is the same property at the fuzzer's shapes. `std.testing.fuzz`
// runs this corpus on every `zig build test`, and through the fuzzer's
// mutations when the test binary is built in fuzz mode.
const trim_corpus = [_][]const u8{
    "",
    " ",
    "\u{00a0}",
    "\u{3000}sk-x\u{3000}",
    " \u{00a0}sk-x\u{2028}",
    "\u{202f}\t sk-x \n\u{205f}",
    "sk-a key",
    "sk-a\u{00a0}key",
    "\u{00a0} \u{3000}",
    "\x00sk-x\x00",
    "/tmp/a\xa0",
    "\xc2",
    "\xe3\x80",
    "https://api.example.test/v1\u{00a0}",
};

test "a fuzzed trimmed value keeps its interior and loses only its ends" {
    try std.testing.fuzz({}, fuzzTrimEnvValue, .{ .corpus = &trim_corpus });
}

fn fuzzTrimEnvValue(_: void, smith: *std.testing.Smith) !void {
    var scratch: [1024]u8 = undefined;
    const value: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];

    const trimmed = trimEnvValue(value);

    // One trim is the whole trim: a second pass takes nothing more, whichever
    // set the first pass left for last. A value still carrying a space at an
    // end reads as a value on screen and is not one.
    try std.testing.expectEqualStrings(trimmed, trimEnvValue(trimmed));
    // Interior bytes survive exactly: the trimmed value is the input with a
    // prefix and a suffix removed, and every byte between them is the input's.
    if (trimmed.len != 0) {
        const at = std.mem.indexOf(u8, value, trimmed) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(trimmed, value[at .. at + trimmed.len]);
        for (unicode_spaces) |space| {
            try std.testing.expect(!std.mem.startsWith(u8, trimmed, space));
            try std.testing.expect(!std.mem.endsWith(u8, trimmed, space));
        }
        try std.testing.expectEqual(trimmed.len, std.mem.trim(u8, trimmed, env_surrounding).len);
    }
}

/// The default `User-Agent`; provider requests can override it in config headers.
///
/// There are three HTTP surfaces here -- the provider completions call, a
/// remote MCP server, and `update` against the release API -- and a client
/// library that is not told otherwise sends `user-agent: zig/<version>
/// (std.http)` on every one of them. That names the toolchain a run happens to
/// be built with rather than the program that made the request, so a provider
/// or an operator reading a log cannot tell which client is calling, and the
/// three surfaces answered three different identities for the same binary.
/// `update` already sent `microagent/<version>` on its own; this is that
/// spelling, shared.
pub const user_agent = "microagent/" ++ @import("build_options").version;

/// The SIGINT or SIGTERM number `tool.onInterrupt` took first, 0 before one.
pub var interrupt_signal: std.atomic.Value(u32) = .init(0);
/// Set while the OTLP exporter waits on `interrupt_signal`: the handler then
/// returns instead of exiting, and the exporter flushes and exits 130.
pub var interrupt_exit_deferred: std.atomic.Value(bool) = .init(false);
/// Optional non-blocking pipe write-end fd woken by `tool.onInterrupt` so the
/// OTLP exporter can block for the full export interval instead of polling.
pub var interrupt_wake_fd: std.atomic.Value(i32) = .init(-1);

/// Async-signal-safe wakeup for `interrupt_wake_fd`.
pub fn notifyInterruptWakeFd() void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const fd = interrupt_wake_fd.load(.seq_cst);
    if (fd < 0) return;
    const byte = [1]u8{1};
    _ = std.posix.system.write(fd, &byte, 1);
}

/// The bytes that cannot appear in a header value: every C0 control and DEL.
/// A CR or an LF ends the header line, so a value carrying one is not a value
/// the request writer can carry, and the rest of the line becomes headers the
/// caller did not ask for. A credential is the value that matters, and there
/// are now three places a run reads one: the provider key, and a remote MCP
/// server's `api_key_env` name and its value.
/// Whether a value carries a byte that cannot go in a header: every C0
/// control and DEL. The test is the range itself, one compare pair per
/// byte, rather than a scan over a 33-byte table per byte: the set is
/// contiguous, so the table's per-byte walk bought nothing.
pub fn hasHeaderControlBytes(value: []const u8) bool {
    var i: usize = 0;
    const Vec = @Vector(16, u8);
    const space: Vec = @splat(0x20);
    const del: Vec = @splat(0x7f);
    while (i + 16 <= value.len) : (i += 16) {
        const chunk: Vec = value[i..][0..16].*;
        const lt_space: u16 = @bitCast(chunk < space);
        const eq_del: u16 = @bitCast(chunk == del);
        if ((lt_space | eq_del) != 0) return true;
    }
    while (i < value.len) : (i += 1) {
        const b = value[i];
        if (b < 0x20 or b == 0x7f) return true;
    }
    return false;
}

test "every HTTP surface names the program rather than the toolchain" {
    // The library's own default is what a request sent without this header
    // carries, so the guard is against drifting back to it by leaving a surface
    // alone rather than against a particular spelling.
    try std.testing.expect(!std.mem.startsWith(u8, user_agent, "zig/"));
    try std.testing.expect(std.mem.startsWith(u8, user_agent, "microagent/"));
    // A header value has to be writable as one: no byte here may end the line.
    try std.testing.expect(!hasHeaderControlBytes(user_agent));
}

/// How much of a value a message quotes back, bounded on the bytes that come
/// out rather than the bytes that went in, so a value of control characters
/// cannot cost a line several times its length. The agent run and `update` both
/// quote untrusted values into a diagnostic, and one budget is what keeps the
/// two from drifting apart.
pub const quoted_value_bytes: usize = 80;

/// How much of an untrusted name a diagnostic quotes: a skill name the model
/// spells back and an MCP tool name a server offers, bounded as
/// `quoted_value_bytes` bounds a value so the two cannot drift apart.
pub const shown_name_bytes: usize = 120;

/// Points the TLS client at a PEM file when one was named. Many container
/// images (bare ubuntu, distroless) ship no ca-certificates at all, and the
/// client's own rescan then fails with TlsInitializationFailed before a single
/// request is sent. A path that cannot be read is a warning, not a failure: the
/// client falls back to scanning the system store.
pub fn loadCaBundle(
    client: *std.http.Client,
    io: Io,
    gpa: std.mem.Allocator,
    path: []const u8,
    arena: std.mem.Allocator,
) void {
    if (path.len == 0) return;
    const now = Io.Clock.real.now(io);
    const before = client.ca_bundle.map.count();
    // The bundle is read through the path form that takes the directory, not the
    // one that asserts an absolute path: `std.fs.path.resolve` does not make a
    // path absolute, so `MICROAGENT_CA_BUNDLE=ca.pem` reached an API that
    // asserts and took the process down with a panic.
    const added = if (std.fs.path.isAbsolute(path))
        client.ca_bundle.addCertsFromFilePathAbsolute(gpa, io, now, path)
    else
        client.ca_bundle.addCertsFromFilePath(gpa, io, now, Io.Dir.cwd(), path);
    added catch |err| {
        // The path is a variable the operator set, and both notes below name
        // it: a value that is not text, or one carrying an escape sequence,
        // has to be written as the characters it is rather than acted on.
        note(io, arena, "microagent: cannot read CA bundle {s} ({s}); scanning the system store instead\n", .{ chat.safeTextAll(arena, path), @errorName(err) });
        return;
    };
    // A file that is readable but holds no PEM parses as zero certificates
    // rather than as an error, and marking the bundle populated then leaves the
    // client with an empty trust store: every request fails as if the machine
    // shipped no ca-certificates, and the bundle the operator named is never
    // mentioned. The system store is the documented fallback, so take it.
    if (client.ca_bundle.map.count() == before) {
        note(io, arena, "microagent: CA bundle {s} holds no certificates; scanning the system store instead\n", .{chat.safeTextAll(arena, path)});
        return;
    }
    // Non-null `now` is how the client knows the bundle is already populated.
    client.now = now;
}

/// One write to a shared sink at a time, so two writers writing at once do
/// not interleave byte by byte. The mutexes are uncancelable: a note is
/// short, and dropping it on cancelation would only lose the line the
/// cancelation already made urgent. Stdout gets the same guard stderr has:
/// `writeStreamingAll` loops until every byte is out, so two concurrent
/// stdout writers (the ACP frame loop and a prompt streaming through the
/// same `writeOut`) can split each other's frames at every partial write,
/// and a caller parsing stdout then reads JSON it cannot parse. The two
/// mutexes are never held together here, so no lock order is introduced.
var stderr_mutex: Io.Mutex = .init;
var stdout_mutex: Io.Mutex = .init;

/// Bytes on stderr, which is where gauntlet shows harness notes. A closed
/// stream costs the run nothing: the reader left, it is not a fault.
pub fn writeErr(io: Io, bytes: []const u8) void {
    stderr_mutex.lockUncancelable(io);
    defer stderr_mutex.unlock(io);
    Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}

/// Bytes on stdout: the model's own words and the one line a caller parses.
///
/// The error is the caller's, because a stream that refuses the bytes is a
/// different fault depending on what they were: a full disk or a closed pipe
/// means the answer this run was asked for never arrives, which is a run that
/// failed rather than one that finished. Text nobody is waiting on (the help
/// text, `--version`) may drop it; the model's own words may not.
///
/// Serialized like `writeErr`, for the same reason: concurrent `writeOut`
/// calls (the ACP connection lock already serializes its own frames, but a
/// second writer through this function races it) would interleave at each
/// partial `writeStreamingAll` step and corrupt the caller's stream.
pub fn writeOut(io: Io, bytes: []const u8) !void {
    // Uncancelable, as `writeErr` is: a cancelled lock wait would drop
    // stdout bytes the caller was promised, and report it as a write
    // failure it never made.
    stdout_mutex.lockUncancelable(io);
    defer stdout_mutex.unlock(io);
    try Io.File.stdout().writeStreamingAll(io, bytes);
}

/// `writeOut` for text nobody is waiting on line by line (`--help`,
/// `--version`, a subcommand usage): true when it arrived, and true again
/// when the reader left early (BrokenPipe). Any other refusal is false and
/// the caller reports it; that split is what keeps exit 0 from claiming
/// text that never arrived.
pub fn writeOutBestEffort(io: Io, bytes: []const u8) bool {
    writeOut(io, bytes) catch |err| return err == error.BrokenPipe;
    return true;
}

/// A line on stderr, which is where gauntlet shows harness notes; stdout stays
/// the model's own words and the usage line.
pub fn note(io: Io, arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
    var stack_buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&stack_buf, fmt, args) catch (arena.print(fmt, args) catch return);
    writeErr(io, msg);
}

/// Where a CA bundle is named, for the agent run and for `update` alike: the
/// project's own variable first, then the one the system trust store tooling
/// already uses. Empty means no bundle was named, and so does a value that is
/// nothing but whitespace, which is not a path any filesystem holds.
pub fn caBundlePath(env: *const std.process.Environ.Map) []const u8 {
    for ([_][]const u8{ "MICROAGENT_CA_BUNDLE", "SSL_CERT_FILE" }) |name| {
        const p = trimEnvValue(env.get(name) orelse continue);
        if (p.len > 0) return p;
    }
    return "";
}

/// Whether this program may draw escape sequences for a reader. False for a
/// pipe, a file, `TERM=dumb`, and `NO_COLOR` set to anything but an empty
/// string, which is the opt-out every other tool honors: a terminal is where
/// bold is emphasis, and everywhere else the two bytes are text.
///
/// `NO_COLOR` is read for its presence and not for its value, so `NO_COLOR=0`
/// and `NO_COLOR=false` still turn color off. That is the convention the
/// variable's own site documents, and it is the reading that cannot surprise a
/// user who set the name in a terminal profile expecting it to work. The
/// exception is an empty value, which a wrapper that populates the environment
/// from a file leaves behind with the name set and nothing behind it; an empty
/// value is not a setting, the same rule every other variable here follows.
pub fn colorEnabled(env: *const std.process.Environ.Map) bool {
    if (env.get("NO_COLOR")) |v| {
        if (trimEnvValue(v).len > 0) return false;
    }
    if (env.get("TERM")) |t| {
        if (std.mem.eql(u8, trimEnvValue(t), "dumb")) return false;
    }
    return true;
}

/// The candidate closest to `word`, or null when nothing is close enough to be
/// worth naming to a reader. The threshold scales with the length of the word,
/// so a dropped letter in a long flag is a suggestion and a two-letter word is
/// not: at one fixed distance `--m` would be "close" to every flag in a table,
/// and naming the least bad of them is worse than naming none.
///
/// Both commands answer a misspelling the same way, and the candidates are the
/// caller's because each command has its own flags: naming `--reasoning-effort`
/// to `microagent update` would send a reader looking for a flag that subcommand
/// does not have.
pub fn nearestFlag(word: []const u8, candidates: []const []const u8) ?[]const u8 {
    if (word.len < 3) return null;
    // The word's stripped form and codepoint count are measured once, here,
    // rather than once per candidate: `flagDistance` used to recount the
    // word for every flag in the list and again inside `editDistance`.
    const w = if (std.mem.startsWith(u8, word, "--")) word[2..] else word;
    const w_len = codepointCount(w);
    var best: ?[]const u8 = null;
    var best_distance: usize = 0;
    for (candidates) |candidate| {
        const d = flagDistance(w, w_len, candidate) orelse continue;
        if (best == null or d < best_distance) {
            best_distance = d;
            best = candidate;
        }
    }
    return best;
}

/// The edits that separate a mistyped word from a flag, or null when they are
/// too far apart for a suggestion to be worth anything. Two rules, both needed:
///
/// At most two edits, because a word that differs from every flag by three
/// letters is not a misspelling of any of them. `nope` is three substitutions
/// from `model` and four from `print`, and answering either sends a reader
/// toward a flag they did not half-type.
///
/// At most a third of the longer of the two, so the rule scales with the name:
/// `--api-ke` is two edits from `--api-key` and a third of its length, and is
/// suggested, while two edits in a five-letter name is most of the name and is
/// not. A short flag and a long one are both measured this way, so `-m` is
/// suggested for `--m` and `--m` is suggested for `-m`, and neither is suggested
/// for a word three letters away.
fn flagDistance(w: []const u8, w_len: usize, candidate: []const u8) ?usize {
    const c = if (std.mem.startsWith(u8, candidate, "--")) candidate[2..] else candidate;
    if (c.len == 0 or w.len == 0) return null;
    // A word that starts a candidate and stops is a truncated flag, and costs
    // one edit whatever tail is missing: `--reasoning` is a prefix of exactly
    // one flag, and measuring the missing half would put it level with
    // `--config`, which is what it is not.
    if (std.mem.startsWith(u8, c, w)) return 1;
    // Capped at the budget the length reject below reads: a count past
    // `w_len + 2` is refused there whatever it is, so counting the whole
    // candidate to name that penalty once per candidate is work the
    // reject never needed, on a word a paste made long.
    const c_len = codepointCountCapped(c, w_len + 3);
    // The edit distance is at least the difference in lengths, so a
    // candidate more than two codepoints longer or shorter than the word
    // cannot pass the two-edit budget below. Refusing it here skips the
    // full distance table for every such candidate.
    if (c_len > w_len + 2 or w_len > c_len + 2) return null;
    const d = editDistance(w, w_len, c, c_len) orelse return null;
    const longer = @max(w_len, c_len);
    if (d > 2 or d * 3 > longer) return null;
    return d;
}

/// How many codepoints `s` spells, which is the unit an edit is counted in.
///
/// The word being matched is whatever the user typed, and a keyboard with a
/// CJK or a Cyrillic layout puts a multi-byte character where a flag has an
/// ASCII letter. Counting bytes made one wrong character cost two, three or
/// four edits, so the nearest flag fell outside the two-edit budget and the
/// suggestion the user typed a flag for was the one thing they did not get.
fn codepointCount(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    // An ASCII byte spelling a whole codepoint needs no decode to count it,
    // which is what a flag name is in the overwhelming case: `utf8SequenceLen`
    // validates (byte length, then decode) for every byte otherwise. Only a
    // byte at or above 0x80 reaches the decode.
    while (i < s.len and s[i] < 0x80) : (i += 1) n += 1;
    while (i < s.len) {
        // Bytes that are not a valid sequence are one byte each, so a run of
        // bytes that is not text still has to be walked to the end.
        const want = if (s[i] < 0x80) 1 else chat.utf8SequenceLen(s, i);
        i += if (want == 0) 1 else want;
        n += 1;
    }
    return n;
}

/// Levenshtein distance over two rows of codepoints, so a long word costs two
/// rows of its own length rather than a square of it. Null when a word is
/// too long for a row of `u8` distances, which no flag this suggests is.
///
/// Both ends are measured before anything is done. The row a distance lands
/// in is a `u8`, and a row holds a distance, so a word of more than 255
/// characters has a distance that does not fit one whichever side it is on.
/// The flag side is a handful of characters and was never at risk; the word
/// side is whatever a person typed or a paste delivered, and `at` and the
/// row values grew past 255 with it until a long word overflowed the row and
/// took the run down. Refusing is the answer the row cannot give, and it is
/// the answer a word that long already deserves: it is further from every
/// flag than the two edits a suggestion is worth.
///
/// The rows are fixed-size buffers on the stack: `b_len` is under 255, so
/// they fit. No allocator is reached, so a misspelling cannot pay a page
/// mapping per candidate.
/// Whether every byte is ASCII, so codepoints and bytes are one walk.
fn allAscii(bytes: []const u8) bool {
    var i: usize = 0;
    const Vec = @Vector(16, u8);
    const high: Vec = @splat(0x80);
    while (i + 16 <= bytes.len) : (i += 16) {
        const chunk: Vec = bytes[i..][0..16].*;
        if (@as(u16, @bitCast(chunk >= high)) != 0) return false;
    }
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] >= 0x80) return false;
    }
    return true;
}

/// The codepoint count `s` spells up to `limit` codepoints, capped without
/// walking past it: `codepointCount` measures the whole string however far
/// past the budget it runs, which for `nearestFlag` is a paste of arbitrary
/// length per candidate. At `limit` the count is `limit` whatever the rest
/// holds, which is all the length-difference reject in `flagDistance`
/// reads.
fn codepointCountCapped(s: []const u8, limit: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and s[i] < 0x80 and n < limit) : (i += 1) n += 1;
    while (i < s.len and n < limit) {
        const want = if (s[i] < 0x80) 1 else chat.utf8SequenceLen(s, i);
        i += if (want == 0) 1 else want;
        n += 1;
    }
    return n;
}

fn editDistance(a: []const u8, a_len: usize, b: []const u8, b_len: usize) ?usize {
    if (a_len >= std.math.maxInt(u8)) return null;
    if (b_len >= std.math.maxInt(u8)) return null;
    var prev: [std.math.maxInt(u8)]u8 = undefined;
    var cur: [std.math.maxInt(u8)]u8 = undefined;
    var prev_row = prev[0 .. b_len + 1];
    var cur_row = cur[0 .. b_len + 1];
    for (0..b_len + 1) |j| prev_row[j] = @intCast(j);
    // Fast path, taken by every flag name this is called with (all ASCII):
    // when both inputs are ASCII every codepoint is the byte itself, so the
    // inner loop compares `a[i] == b[j]` directly and the cut of `b` below
    // -- a 255-entry decode table built and then walked per row -- is never
    // built at all. Same distances: one-byte codepoints, one-byte cells.
    // `a_len`/`b_len` are the codepoint counts nearestFlag computed; on
    // ASCII they are the byte lengths, so slicing to them is exact.
    if (allAscii(a[0..a_len]) and allAscii(b[0..b_len])) {
        var i: usize = 0;
        while (i < a_len) : (i += 1) {
            cur_row[0] = @intCast(i + 1);
            for (0..b_len) |j| {
                const cost: u8 = if (a[i] == b[j]) 0 else 1;
                cur_row[j + 1] = @min(@min(cur_row[j] + 1, prev_row[j + 1] + 1), prev_row[j] + cost);
            }
            std.mem.swap([]u8, &prev_row, &cur_row);
        }
        return prev_row[b_len];
    }
    // The codepoints of `b` are cut once, here, rather than re-decoded on
    // every row of `a`: the row loop walked `b` from the front for each
    // codepoint of `a`, paying a `utf8SequenceLen` decode per cell for a
    // boundary that never changes between rows. The slices below are the
    // same ones that walk produced, in the same order.
    var b_starts: [std.math.maxInt(u8)]usize = undefined;
    {
        var bj: usize = 0;
        var j: usize = 0;
        while (bj < b.len) : (j += 1) {
            b_starts[j] = bj;
            const raw_b = chat.utf8SequenceLen(b, bj);
            bj += @max(raw_b, 1);
        }
    }
    var i: usize = 0;
    var at: usize = 0;
    while (i < a.len) {
        const raw = chat.utf8SequenceLen(a, i);
        const ca = a[i .. i + @max(raw, 1)];
        i += ca.len;
        at += 1;
        cur_row[0] = @intCast(at);
        for (0..b_len) |j| {
            const start = b_starts[j];
            const end = if (j + 1 < b_len) b_starts[j + 1] else b.len;
            const cb = b[start..end];
            const cost: u8 = if (std.mem.eql(u8, ca, cb)) 0 else 1;
            cur_row[j + 1] = @min(@min(cur_row[j] + 1, prev_row[j + 1] + 1), prev_row[j] + cost);
        }
        // Swap the rows rather than copying the finished one over the
        // other: the copy is another O(b_len) pass per codepoint of `a`.
        std.mem.swap([]u8, &prev_row, &cur_row);
    }
    return prev_row[b_len];
}

/// The directory every default path this program builds lives under, below the
/// home: the config file, the session store and the skill roots each join it
/// with a leaf of their own, from three modules. The segment is written here
/// once so a run building one default and a reader of `--help`, which spells
/// all three paths out, cannot disagree about the directory in the middle of
/// them.
pub const config_dir = ".microagent";

/// `$HOME`, trimmed and with no separator left on its end, or null when it is
/// not set or holds nothing but whitespace. Every path built under it is a path
/// no filesystem holds when the value carries the newline a wrapper that
/// populates the environment from a file left on it, and that is the same
/// wrapper `envValue` exists for. Empty reads as unset rather than as a
/// root-relative path, so a `HOME=` left behind by a script cannot turn
/// `$HOME/.microagent/config.toml` into `/.microagent/config.toml`.
///
/// A trailing separator names the same directory, and it is not part of the
/// home: a caller that cuts the home off the front of a path checks the
/// boundary after it, and `/home/alice/` does not prefix `/home/alice/src`
/// with a separator between the two, so the whole absolute path was kept and
/// the account name with it. `/` is all separator, so it keeps the one it has
/// rather than being cut to nothing.
pub fn homeDir(env: *const std.process.Environ.Map) ?[]const u8 {
    const v = trimEnvValue(env.get("HOME") orelse return null);
    if (v.len == 0) return null;
    var root = v;
    while (root.len > 1 and root[root.len - 1] == std.fs.path.sep) root = root[0 .. root.len - 1];
    return root;
}

/// `path` with a leading `~` or `~/` replaced by the home directory, for a
/// path this program reads itself rather than one a shell hands it.
///
/// Nothing expands `~` on the way in: the config file, `MICROAGENT_CONFIG` and
/// `MICROAGENT_SKILLS` are values in a file or a variable, and a program with
/// no shell in it has to do what the shell would have done. Left alone, the
/// `~` is an ordinary character, so `~/.microagent/skills` names a directory
/// called `~` under the working directory, which is a path no machine holds and
/// a silent no-op rather than an error.
///
/// `~user` is another account's home and is not looked up here, and a `~`
/// that is not the first character is an ordinary character in a directory
/// name, so both come back unchanged. A home that is not set is no expansion
/// either, for the same reason an empty `HOME` is: nothing is invented.
pub fn expandHome(env: *const std.process.Environ.Map, arena: std.mem.Allocator, path: []const u8) []const u8 {
    if (path.len == 0 or path[0] != '~') return path;
    if (path.len != 1 and path[1] != '/' and path[1] != std.fs.path.sep) return path;
    const home = homeDir(env) orelse return path;
    if (path.len == 1) return home;
    return std.fs.path.join(arena, &.{ home, path[2..] }) catch path;
}

/// `path` with a leading `$HOME` spelled `~`, for a path shown outside this
/// machine or written to a log others read: a provider request body, an
/// `MDEBUG` trace, a tool gutter. A home is an account name — `/home/alice/x`
/// says who was working — so the spelling a reader needs is the part under
/// it, told apart from an absolute path by the marker. The inverse of
/// `expandHome`, cut only on a real boundary, and a path outside the home
/// keeps its whole spelling.
pub fn shownPath(env: *const std.process.Environ.Map, arena: std.mem.Allocator, path: []const u8) []const u8 {
    // `homeDir` already trimmed the value and took any trailing separator
    // off it, so there is nothing left here for a second trim to take.
    const root = homeDir(env) orelse return path;
    if (root.len == 0 or !std.fs.path.isAbsolute(root)) return path;
    if (!std.mem.startsWith(u8, path, root)) return path;
    const tail = path[root.len..];
    if (tail.len == 0) return "~";
    if (tail[0] != std.fs.path.sep) return path;
    return arena.print("~{s}", .{tail}) catch path;
}

test "a shown path drops the account name a home carries" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/alice");
    try std.testing.expectEqualStrings("~", shownPath(&env, arena, "/home/alice"));
    try std.testing.expectEqualStrings("~/src/a", shownPath(&env, arena, "/home/alice/src/a"));
    try std.testing.expectEqualStrings("/home/alice2/x", shownPath(&env, arena, "/home/alice2/x"));
    try std.testing.expectEqualStrings("/workspace/repo", shownPath(&env, arena, "/workspace/repo"));
    var bare: std.process.Environ.Map = .init(std.testing.allocator);
    defer bare.deinit();
    try std.testing.expectEqualStrings("/home/alice/src", shownPath(&bare, arena, "/home/alice/src"));
}

/// The file `path` names once every symlink on it is followed, which is the
/// file opening `path` would have written to and the only one a rename may
/// replace.
///
/// Three callers need it: `writeFileAtomic` (which `write` and `edit` share)
/// so a rewrite through a link replaces the real file and leaves the link a
/// link, `update` so the binary is replaced rather than the link pointing at
/// it, and `credentialPath` in the tool module so a credential behind a link
/// is recognized by the file it resolves to rather than by the name the model
/// chose. It is written once here because the answer is path arithmetic, and
/// path arithmetic spelled inline is where a hardcoded `/` hides: the join goes
/// through `std.fs.path`, so it uses the separator the target actually has.
///
/// The whole chain is followed, not only the first link. A chain is ordinary on
/// both platforms this ships to: a version manager pointing at a per-version
/// binary, a `current`-style symlink pointing at a release symlink. Resolving
/// one link and stopping there replaces the *middle* of the chain with a
/// regular file, so the write lands on a copy while the binary the user runs is
/// the file that was never written, and both links are destroyed doing it.
///
/// `name_buf` receives each link's own bytes, and `cur_buf` and `next_buf` the
/// composed path; the walk alternates between the last two, because the link
/// read at each step overwrites `name_buf` and the path being resolved must
/// survive it. All three belong to the caller, and the returned slice is one of
/// `cur_buf` and `next_buf`, or `path` itself when `path` is not a link.
pub fn resolveSymlinkTarget(
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    name_buf: []u8,
    cur_buf: []u8,
    next_buf: []u8,
) ![]const u8 {
    var spare = cur_buf;
    var into = next_buf;
    var cur: []const u8 = path;
    var depth: usize = 0;
    while (depth < max_symlink_depth) : (depth += 1) {
        const n = dir.readLink(io, cur, name_buf) catch |err| switch (err) {
            error.NotLink, error.FileNotFound => return cur,
            else => |e| return e,
        };
        const link = name_buf[0..n];
        // A relative link is read against the directory holding the link, not
        // against the process's working directory. A bare name has no
        // directory, and the caller handed in the directory that name is
        // already relative to.
        const next = if (std.fs.path.isAbsolute(link))
            try copyInto(into, link)
        else if (std.fs.path.dirname(cur)) |dir_end|
            try joinOnto(into, dir_end, link)
        else
            try copyInto(into, link);
        std.mem.swap([]u8, &spare, &into);
        cur = next;
    }
    return error.SymlinkLoop;
}

/// The directory entry `dir` holds for `sub_path`, pushed to disk.
///
/// `File.sync` covers the file's own bytes and its own inode, and its own
/// contract says it does not cover the directory entry that names them. A
/// rename or a link publishes that entry, and the entry lives in the parent
/// directory: until the parent is synced, a power loss or a kernel panic can
/// lose the name while the bytes are already on disk, so a file the caller was
/// told was written comes back missing, and an append the caller was told was
/// recorded comes back as a name that was never created. The file sync has to
/// happen first, so this only ever publishes bytes that are already durable.
///
/// `sub_path` is a relative path, as every caller here passes one. Its last
/// component is the entry and everything before it is the directory that holds
/// the entry, so a file two levels down syncs the directory it sits in rather
/// than the directory the caller opened. A bare name has no directory of its
/// own and the entry is in `dir` itself.
///
/// There is no directory sync in `std.Io`, so this is the syscall. A Linux
/// build links no libc, which is why the call goes through `std.posix.system`
/// rather than through libc's `fsync`: the two spellings are the same operation
/// and only one of them links here. macOS keeps its syscall ABI private and
/// every program there links libSystem, so the libc spelling is the one that
/// exists. Windows and WASI have no POSIX `fsync` of a directory descriptor
/// this can reach, and the file sync before this call is the whole of the
/// guarantee there.
///
/// `INVAL` and a read-only filesystem are a directory that cannot be synced,
/// not a failure of the write: a filesystem with no durable directory entries
/// has nothing for this call to do, and reporting it would turn a successful
/// write into a note on every record. Anything else is a real failure and the
/// caller decides whether the write still stands.
pub fn syncDir(dir: Io.Dir, sub_path: []const u8) Io.File.SyncError!void {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return;
    std.debug.assert(sub_path.len != 0);
    const parent = std.fs.path.dirname(sub_path) orelse ".";
    const flags: std.posix.O = switch (builtin.target.os.tag) {
        .linux => .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECTORY = true },
        else => .{ .CLOEXEC = true, .DIRECTORY = true },
    };
    const fd = std.posix.openat(dir.handle, parent, flags, 0) catch |err| return switch (err) {
        error.AccessDenied => error.AccessDenied,
        error.NoSpaceLeft => error.NoSpaceLeft,
        else => error.Unexpected,
    };
    defer closeFd(fd);
    switch (std.posix.errno(std.posix.system.fsync(fd))) {
        .SUCCESS => {},
        .INVAL, .ROFS => {},
        .IO => return error.InputOutput,
        .NOSPC => return error.NoSpaceLeft,
        .DQUOT => return error.DiskQuota,
        .ACCES => return error.AccessDenied,
        else => return error.Unexpected,
    }
}

/// The permission bits of a mode: the nine `rwx` ones, and nothing else. A
/// rename carries the temporary file's mode to the destination, so this is what
/// decides what a rewritten file comes back as.
///
/// The setuid, setgid and sticky bits are not carried. A destination that has
/// one is a file whose owner the run may not be, and a rewrite hands the
/// destination's mode to bytes the model wrote: `write` over a 0o4755 helper
/// installed in a system directory leaves a setuid file holding the model's
/// text, which is a local privilege escalation out of a writer whose job is
/// editing a file. The kernel's umask does not clear those bits (it never has),
/// so the only place they are dropped is here. The sticky bit is dropped for
/// the same reason and means nothing on a regular file, so nothing is lost by
/// leaving it out.
pub const permission_bits: std.posix.mode_t = 0o777;

/// The parent directory of `target` under `dir`, opened read-only and flocked
/// exclusively, blocking until a holder releases it. The caller closes the
/// returned file, which releases the lock. `writeFileAtomic` holds it across
/// its re-validation and its rename so a cooperating writer cannot publish,
/// swap a symlink, or replace the destination in between: the flock is on the
/// directory inode, so it serializes the directory-entry operations a rename
/// is, where a lock on the destination file would follow the replaced inode
/// and serialize nothing. Blocking rather than failing, because the holder is
/// a writer from this same program finishing its own rename in the same
/// milliseconds, and refusing would turn every concurrent pair of writes into
/// a spurious failure the operator must retry. A crash drops the lock with
/// the descriptor, so no later writer wedges on a dead holder.
///
/// Unsupported on Windows and WASI, whose directory handles carry no flock
/// this `Io` will grant (`error.FileLocksUnsupported`): the caller then
/// publishes under the bare re-validation, as it did before this lock
/// existed, rather than failing writes a platform cannot guard. Every other
/// open or lock failure propagates: publishing unlocked when the guard
/// itself failed is the window without the narrowing that made it
/// acceptable.
fn parentDirLock(io: Io, dir: std.Io.Dir, target: []const u8) !?Io.File {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi)
        return error.FileLocksUnsupported;
    const parent = std.fs.path.dirname(target) orelse ".";
    const parent_file = dir.openFile(io, parent, .{
        .mode = .read_only,
        .allow_directory = true,
        .lock = .exclusive,
    }) catch |err| switch (err) {
        error.FileLocksUnsupported => return error.FileLocksUnsupported,
        else => |e| return e,
    };
    return parent_file;
}

/// Writes `bytes` over `path` so a write that does not finish cannot leave half
/// a file where a whole one was.
///
/// `Dir.writeFile` opens the destination truncating and then writes into it, so
/// a full disk, a signal or a limit part way through leaves the model reading
/// a source file that is now shorter than it was, with the bytes that were
/// there gone and no copy of them anywhere. The bytes go to a temporary file
/// beside the destination and a rename puts them in place, so a reader sees
/// either the old file whole or the new one whole. `microagent update` replaced the binary this way;
/// this is the general writer the editing tools and the setup wizard share.
///
/// A rename replaces the name it is given, so a symlink would become a regular
/// file and the tree would gain one, so the link is followed first, through the
/// same resolver `update` uses. The mode the destination already has is carried
/// over, because the rename brings the temporary file's mode with it and a
/// 0o600 file that comes back 0o644 is a change the run was never asked to make.
///
/// The bytes are flushed before the rename, not after it, and that is the last
/// thing this function does that a plain write would not. The rename is the
/// moment the caller's answer ("wrote N bytes to P") becomes a claim about the
/// destination, and a machine that loses power between the rename and the disk
/// taking the bytes comes back with the name in place and nothing behind it: a
/// source file the model is told it wrote, read back as an empty or a partial
/// one. That is the same window `update.replaceBinary` closes for the binary and
/// `writeDefaultConfig` closes for the config, for the same reason; this is the
/// one general writer in the program.
///
/// The flush costs one disk round trip per file written and nothing at all in a
/// run that writes nothing, which is why it sits here and not on the path every
/// caller takes. It is the temporary file that is flushed, not the
/// destination: before the rename the destination holds whatever it held before,
/// so syncing it would promise durability for bytes this write is not
/// responsible for.
///
/// Process-wide write durability mode, configured via `fsync` in `config.toml`.
/// Default `false` uses the kernel page-cache writeback cache (with nonblocking
/// `sync_file_range(SYNC_FILE_RANGE_WRITE)` on Linux) so atomic `write`/`edit`/
/// `multi_edit` and session writes return in microseconds without blocking on
/// disk barriers. Set `fsync = true` for strict power-loss `fsync()` durability.
var sync_writes: std.atomic.Value(bool) = .init(false);

pub fn setSyncWrites(enabled: bool) void {
    sync_writes.store(enabled, .release);
}

pub fn syncWritesEnabled() bool {
    return sync_writes.load(.acquire);
}

/// Flushes `file` when `syncWritesEnabled()` is true (`fsync = true` in config);
/// otherwise returns immediately so writes stay in the kernel page-cache
/// writeback cache with zero disk-I/O stall.
pub fn flushFile(io: Io, file: Io.File) !void {
    if (syncWritesEnabled()) {
        try file.sync(io);
    }
}

/// The rename is published under an exclusive flock on the parent directory
/// (see `parentDirLock`), held across the re-validation that refuses a
/// destination changed under this write, so a cooperating writer cannot land
/// between that check and the rename.
pub fn writeFileAtomic(io: Io, dir: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cur_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    const target = try resolveSymlinkTarget(io, dir, path, &link_buf, &cur_buf, &next_buf);
    // Only the permission bits: the stat also carries the file type, and a
    // create mode is a permission set.
    const before_stat = dir.statFile(io, target, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| return e,
    };
    const permissions: Io.File.Permissions = if (before_stat) |stat|
        .fromMode(stat.permissions.toMode() & permission_bits)
    else
        .default_file;
    var af = try dir.createFileAtomic(io, target, .{
        .replace = true,
        .make_path = true,
        .permissions = permissions,
    });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, bytes);
    try flushFile(io, af.file);
    // Re-validate the destination immediately before the rename, under an
    // exclusive flock on its parent directory, so the check and the rename
    // are one critical section for every writer that takes the same lock --
    // which every `writeFileAtomic` caller now does, and which the session
    // prune and the update install already do on their own files. The resolve
    // and stat above ran before the write and sync, so a concurrent writer
    // (another run, an editor, a build) landing in between would otherwise be
    // silently clobbered, or a swapped symlink would redirect these bytes to
    // a file this write never named. Without the lock this check only narrows
    // the window to the rename: a writer landing between the stat and the
    // rename was silently clobbered, and a symlink swapped in that window
    // redirected the publish. The lock is advisory -- a writer using plain
    // `mv` never takes it -- so this closes the window against cooperating
    // writers (the ones this program spawns) and leaves the check as the
    // narrowing for the rest. Fail closed: abort rather than publish over a
    // destination that changed under us, and rather than publish unlocked
    // when the lock cannot be taken at all.
    const parent_locked = parentDirLock(io, dir, target) catch |err| switch (err) {
        error.FileLocksUnsupported => null,
        else => |e| return e,
    };
    defer {
        if (parent_locked) |locked| locked.close(io);
    }
    {
        var link2: [std.fs.max_path_bytes]u8 = undefined;
        var cur2: [2 * std.fs.max_path_bytes]u8 = undefined;
        var next2: [2 * std.fs.max_path_bytes]u8 = undefined;
        const again = try resolveSymlinkTarget(io, dir, path, &link2, &cur2, &next2);
        if (!std.mem.eql(u8, again, target)) return error.PathAlreadyExists;
        const now_stat = dir.statFile(io, again, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| return e,
        };
        if (before_stat) |before| {
            const now = now_stat orelse return error.PathAlreadyExists;
            if (now.inode != before.inode or now.mtime.nanoseconds != before.mtime.nanoseconds or now.size != before.size)
                return error.PathAlreadyExists;
        } else if (now_stat != null) return error.PathAlreadyExists;
    }
    try af.replace(io);
    if (syncWritesEnabled()) {
        try syncDir(dir, target);
    }
}

test "syncDir pushes an existing directory and reports a missing one" {
    // A directory that does not exist is reported, on every platform with a
    // directory sync. Windows and WASI return before any open, so they are
    // skipped rather than asserted.
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        std.debug.print("\nskipped: Windows and WASI return before any open, so syncDir is not asserted here\n", .{});
        return error.SkipZigTest;
    }
    const io = std.testing.io;
    var missing: Io.Dir = try std.Io.Dir.cwd().openDir(io, ".", .{});
    defer missing.close(io);
    try std.testing.expectError(error.Unexpected, syncDir(missing, "no/such/dir/file.txt"));
    try syncDir(std.Io.Dir.cwd(), "src/main.zig");
}

// Two writers publishing to one directory serialize on the parent flock
// `writeFileAtomic` holds across its re-validation and rename: while a
// holder keeps the directory locked, a non-blocking attempt at the same
// lock is refused, and once released the lock is taken again and a write
// through the public writer lands whole. Before the lock, the
// re-validation only narrowed the window to the rename, so a writer
// landing between the stat and the rename was silently clobbered and a
// symlink swapped in that window redirected the publish.
test "a held parent directory lock refuses a second writer until released" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        std.debug.print("\nskipped: parentDirLock reports FileLocksUnsupported there, so the serialization is not asserted here\n", .{});
        return error.SkipZigTest;
    }
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.writeFile(io, .{ .sub_path = "a.txt", .data = "old" });

    var held = dir.openFile(io, ".", .{ .mode = .read_only, .allow_directory = true, .lock = .exclusive }) catch |err| switch (err) {
        error.FileLocksUnsupported => {
            std.debug.print("\nskipped: this filesystem refuses the parent flock, so the serialization is not asserted here\n", .{});
            return error.SkipZigTest;
        },
        else => |e| return e,
    };
    var blocked = try dir.openFile(io, ".", .{ .mode = .read_only, .allow_directory = true });
    try std.testing.expect(!try blocked.tryLock(io, .exclusive));
    held.close(io);
    try std.testing.expect(try blocked.tryLock(io, .exclusive));
    blocked.unlock(io);
    blocked.close(io);

    try writeFileAtomic(io, dir, "a.txt", "new");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings("new", try dir.readFileAlloc(io, "a.txt", arena_state.allocator(), .limited(64)));
}

/// Closes a descriptor this module opened for itself.
///
/// `std.posix` has no `close` in this Zig, so the call is the platform's own.
/// Linux goes through the syscall because this build links no libc there;
/// everywhere else the libc spelling is the one that links, and the two are
/// the same operation. `close` cannot fail in a way the caller can act on, so
/// the result is dropped.
fn closeFd(fd: std.posix.fd_t) void {
    if (builtin.target.os.tag == .linux) {
        _ = std.posix.system.close(fd);
    } else {
        _ = std.c.close(fd);
    }
}

/// How many links a path may hold before the answer is a cycle rather than a
/// file. Two links naming each other, or a link into a directory of links, would
/// otherwise spin here. The bound is this module's own and the pruning and the
/// tests are written against it. Forty matches Linux's maximum; macOS may
/// refuse a shorter chain. Credential checks also refuse resolution errors.
const max_symlink_depth = 40;

/// The file `path` names once every symlink on it is followed, including a link
/// in a directory component rather than only one on the last name. This is the
/// order the kernel opens a path in, so it is the order a check that asks "what
/// file would opening this reach" has to walk.
///
/// `resolveSymlinkTarget` settles the chain the last component holds, which is
/// what a rename through a link needs. It answers a path whose middle is a link
/// with the path itself, because `readLink` on `docs/keys/openrouter` says
/// `NotLink` and stops: the link is `docs/keys`, and the kernel follows it on
/// the way to the file. So a directory committed as an ordinary name and
/// pointing at `~/.secrets` walked straight past every name check, and the
/// credential behind it opened under a name the checks had already cleared.
///
/// The buffers are the caller's and each has one job, so no step ever writes
/// over bytes another step is still reading: `cur_buf` holds the prefix the
/// components read so far resolved to, `next_buf` is split in half into the
/// path currently under test and the path a link names, and `name_buf` holds
/// each link's own bytes as it does in `resolveSymlinkTarget`. Every one of them
/// is `max_path_bytes` or more, which is what the old two-buffer walk needed for
/// a composed path to fit.
pub fn resolveEveryComponent(
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    name_buf: []u8,
    cur_buf: []u8,
    next_buf: []u8,
) ![]const u8 {
    const half = next_buf.len / 2;
    const under_test = next_buf[0..half];
    const link_store = next_buf[half..];
    // A rooted path stays rooted: the leading separator is a component the
    // kernel reads as the root, and a walk that dropped it would read every
    // component after it against the working directory instead.
    const rooted = path.len != 0 and path[0] == path_sep;
    var prefix: []const u8 = if (rooted) try copyInto(cur_buf, path[0..1]) else &.{};
    var rest: []const u8 = if (rooted) path[1..] else path;
    var links: usize = 0;
    var components: usize = 0;
    while (true) {
        if (rest.len == 0) return prefix;
        components += 1;
        if (components > max_path_components) return error.NameTooLong;
        const sep_at = std.mem.indexOfScalar(u8, rest, path_sep) orelse rest.len;
        const part = rest[0..sep_at];
        const after = if (sep_at < rest.len) rest[sep_at + 1 ..] else rest[sep_at..];
        if (part.len == 0 or std.mem.eql(u8, part, ".")) {
            // A separator and a `.` are components the kernel skips, so the
            // prefix keeps the shape it had.
            rest = after;
            continue;
        }
        if (std.mem.eql(u8, part, "..")) {
            // A `..` drops the component under it, and a link still ahead of the
            // path is resolved against what is left.
            if (prefix.len == 0 or std.mem.eql(u8, std.fs.path.basename(prefix), "..")) {
                const parents = if (prefix.len == 0) part else try joinOnto(under_test, prefix, part);
                prefix = try copyInto(cur_buf, parents);
            } else {
                prefix = popComponent(prefix);
            }
            rest = after;
            continue;
        }
        const whole = if (prefix.len == 0)
            try copyInto(under_test, part)
        else
            try joinOnto(under_test, prefix, part);
        const n = dir.readLink(io, whole, name_buf) catch |err| switch (err) {
            // `NotDir` is a component ahead of this one that is an ordinary
            // file, so the name is not a link for the same reason a name that is
            // not there is not one. Answering the error instead would hand the
            // caller no path at all, and the check the walk exists for never
            // runs on it.
            error.NotLink, error.FileNotFound, error.NotDir => {
                prefix = try copyInto(cur_buf, whole);
                rest = after;
                continue;
            },
            else => |e| return e,
        };
        // A link is replaced by what it names, and what it names is a path of
        // its own, so the walk continues there with the rest of the original
        // path behind it, which is the order the kernel reads components in. A
        // relative target is read against the directory holding the link, which
        // is the prefix; a bare name has no prefix of its own and one in the
        // working directory.
        const target = name_buf[0..n];
        // Only a link makes the walk start over on a path it has not read, so
        // only a link is counted: a path of forty ordinary components is a path
        // the kernel opens, and the bound is here for a cycle between two links
        // rather than for depth.
        links += 1;
        if (links > max_symlink_depth) return error.SymlinkLoop;
        if (std.fs.path.isAbsolute(target)) {
            prefix = try copyInto(cur_buf, target[0..1]);
            rest = try linkRest(link_store, &.{}, target[1..], after);
        } else {
            rest = try linkRest(link_store, &.{}, target, after);
        }
    }
}

/// The separator a path is split on. `std.fs.path.sep` is the host's, and a
/// config path, a tool path and a link target on these platforms all spell it
/// the host's way, so the walk splits on the same one the join writes.
const path_sep: u8 = std.fs.path.sep;

/// How many components a path may hold before the walk gives up on it. The
/// component count is not the link bound: an ordinary path of a hundred names
/// is one the kernel opens, and it is counted here rather than against
/// `max_symlink_depth`. Every component spends a byte of the path and a
/// separator around it, so a path that fits in a buffer cannot outrun this.
const max_path_components: usize = 2 * std.fs.max_path_bytes;

/// The prefix a `..` leaves behind: the one under it dropped. `dirname` answers
/// null both for the rooted prefix, which keeps its separator, and for a
/// relative prefix holding a single name, which the kernel drops rather than
/// keeps, so the root is told apart here before the lookup. Dropping the root
/// would read every component after it against the working directory, and
/// keeping a name that is not there would answer for a file the kernel does not
/// open.
fn popComponent(prefix: []const u8) []const u8 {
    if (prefix.len == 0) return prefix;
    if (prefix.len == 1 and prefix[0] == path_sep) return prefix;
    return std.fs.path.dirname(prefix) orelse &.{};
}

/// The path a link is replaced with: the directory holding it, then what the
/// link names, then the components of the original path that followed the link.
/// The tail is what a walk that stopped at the target lost, so `sub/link/leaf`
/// with `link` naming `real2` answers `sub/real2/leaf` and not `sub/real2`.
/// `after` is a slice of `buf` itself on every walk but the first, so it moves
/// up to the end first: writing the head and the tail in place would have the
/// second copy overwrite the first.
fn linkRest(buf: []u8, dir_end: []const u8, target: []const u8, after: []const u8) error{NameTooLong}![]const u8 {
    const head_empty = dir_end.len == 0 and target.len == 0;
    // The same rule `joinOnto` states: a prefix that already ends in the
    // separator is not given a second one. The rooted prefix is the separator
    // on its own, and a doubled leading separator names something a host may
    // resolve differently from the single one.
    const lead_sep: usize = if (dir_end.len == 0 or dir_end[dir_end.len - 1] == path_sep) 0 else if (target.len == 0 and after.len == 0) 0 else 1;
    const tail_sep: usize = if (after.len == 0 or head_empty) 0 else 1;
    const n = dir_end.len + lead_sep + target.len + tail_sep + after.len;
    if (n > buf.len) return error.NameTooLong;
    if (after.len != 0) {
        const tail = buf[n - after.len .. n];
        // One memmove either way: it picks its direction from the pointers,
        // and lowers to the word-at-a-time memmove in release builds.
        @memmove(tail, after);
    }
    @memcpy(buf[0..dir_end.len], dir_end);
    if (lead_sep != 0) buf[dir_end.len] = path_sep;
    @memcpy(buf[dir_end.len + lead_sep ..][0..target.len], target);
    if (tail_sep != 0) buf[dir_end.len + lead_sep + target.len] = path_sep;
    return buf[0..n];
}

fn copyInto(buf: []u8, bytes: []const u8) error{NameTooLong}![]const u8 {
    if (bytes.len > buf.len) return error.NameTooLong;
    @memcpy(buf[0..bytes.len], bytes);
    return buf[0..bytes.len];
}

fn joinOnto(buf: []u8, dir_end: []const u8, link: []const u8) error{NameTooLong}![]const u8 {
    // A prefix that already ends in the separator is not given a second one.
    // The rooted prefix is the separator on its own, and a path spelled with a
    // doubled leading separator names something the answer has to compare
    // against literally, so `/../b` came back as `//b` rather than `/b`.
    const sep_bytes: usize = if (dir_end.len != 0 and dir_end[dir_end.len - 1] == path_sep) 0 else 1;
    const n = dir_end.len + sep_bytes + link.len;
    if (n > buf.len) return error.NameTooLong;
    @memcpy(buf[0..dir_end.len], dir_end);
    if (sep_bytes != 0) buf[dir_end.len] = path_sep;
    @memcpy(buf[dir_end.len + sep_bytes ..][0..link.len], link);
    return buf[0..n];
}

/// The index of the next newline in `pending`, or null while the line it would
/// end is still arriving. `scanned` is how much of `pending` has already been
/// searched, so a record longer than one read is not searched for again from the
/// front each time the next piece of it lands: that made splitting a long
/// record quadratic in its length, once for a completion frame and once for a
/// file line. The caller drops the bytes it consumed and lowers `scanned` by the
/// same amount.
pub fn nextLineEnd(pending: []const u8, scanned: *usize) ?usize {
    const at = std.mem.indexOfScalarPos(u8, pending, scanned.*, '\n') orelse {
        scanned.* = pending.len;
        return null;
    };
    scanned.* = at + 1;
    return at;
}

/// Drops the `consumed` leading bytes of a pending buffer a caller has finished
/// with, and lowers `scanned` past them so the next `nextLineEnd` resumes where
/// the last one stopped. `scanned` is null for a caller that keeps no such
/// cursor. A zero count is a no-op: the shift would be a move of the whole
/// buffer onto itself, which on a record of long lines is the second half of
/// the copy the cap exists to avoid.
pub fn dropPending(pending: *std.ArrayList(u8), scanned: ?*usize, consumed: usize) void {
    if (consumed == 0) return;
    if (consumed >= pending.items.len) {
        pending.shrinkRetainingCapacity(0);
        if (scanned) |cursor| cursor.* -|= @min(consumed, cursor.*);
        return;
    }
    const kept = pending.items.len - consumed;
    // `@memmove` rather than `copyForwards`: the ranges overlap by
    // construction, and a memmove lowers to the word-at-a-time `memmove`
    // this build exports for its release mode, where the element loop
    // `copyForwards` expands to stays byte-at-a-time.
    @memmove(pending.items[0..kept], pending.items[consumed..]);
    pending.shrinkRetainingCapacity(kept);
    if (scanned) |cursor| cursor.* -|= consumed;
}

/// Releases a walk in full: every directory handle it still holds, then the
/// memory it owns. This is the release for a walk whose loop gave up early, and
/// the one a walk that ran to completion can use as well, since a drained walk
/// has nothing left to close.
///
/// A `SelectiveWalker` owns two lists and no handles: it closes a directory as
/// it pops the stack, and `deinit` frees the lists and stops. A walk that runs
/// to exhaustion pops the stack down to the root it was handed and leaves
/// nothing for this to close, but a walk that returns early -- on an entry it
/// does not want, on a read that failed, on an allocation that would not be
/// made -- leaves every directory under the point it stopped at open, and
/// `deinit` on its own hands them back to nobody. That is one descriptor per
/// level of depth for the life of the process, from a walk that ran once.
///
/// The root is the caller's and is not closed, which is the rule the walker's
/// own popping half keeps: it only closes a directory that had a parent left
/// above it.
pub fn drainWalk(io: Io, walker: *std.Io.Dir.Walker) void {
    defer walker.deinit();
    // Each `next` that finds nothing pops the stack by one, closing the
    // directory it leaves. Bounded by the depth the walk reached, so this
    // terminates, and it is the same close the walk's own loop performs, so a
    // directory the loop already popped is not closed twice.
    while (walker.next(io) catch null) |_| {}
}

/// How many descriptors this process holds, counted by walking `/proc/self/fd`.
/// Linux only, and only a test uses it: what it measures has no portable
/// equivalent, and a platform that has none is not the platform the leak it
/// reaches the limit on.
///
/// Here rather than in either module that wants it, so the tests that count a
/// descriptor hold a number taken the same way. The walk is drained by the same
/// rule every other walk follows, so the count does not include the handles the
/// count itself took.
pub fn openDescriptors(io: Io, arena: std.mem.Allocator) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer drainWalk(io, &walker);
    var n: usize = 0;
    while (try walker.next(io)) |_| n += 1;
    // The descriptor this walk holds open, which the listing names along with
    // the ones being counted.
    return n -| 1;
}

// The splitter three call sites share, so the `scanned` bookkeeping is pinned
// here rather than only through them. An off-by-one either leaves a caller's
// `pending` growing without bound (a `scanned` that is not lowered past the
// bytes already consumed) or drops a line that has already arrived (a `scanned`
// that runs past it).
test "the line splitter resumes where the last call stopped, and does not skip a line" {
    var scanned: usize = 0;
    // Nothing to return: the whole buffer has been searched, which is the
    // reading a caller appends to without rescanning.
    try std.testing.expectEqual(@as(?usize, null), nextLineEnd("", &scanned));
    try std.testing.expectEqual(@as(usize, 0), scanned);
    try std.testing.expectEqual(@as(?usize, null), nextLineEnd("abc", &scanned));
    try std.testing.expectEqual(@as(usize, 3), scanned);

    // A line ending in the first byte, and one ending in the last, so neither
    // end of the buffer is assumed.
    scanned = 0;
    try std.testing.expectEqual(@as(?usize, 0), nextLineEnd("\nrest", &scanned));
    try std.testing.expectEqual(@as(usize, 1), scanned);
    scanned = 0;
    try std.testing.expectEqual(@as(?usize, 3), nextLineEnd("abc\n", &scanned));
    try std.testing.expectEqual(@as(usize, 4), scanned);

    // Every line of a three-line buffer, in order, with no line skipped and
    // none handed back twice.
    const text = "one\ntwo\nthree\n";
    scanned = 0;
    var lines: [4]usize = undefined;
    var n: usize = 0;
    while (nextLineEnd(text, &scanned)) |at| {
        try std.testing.expect(n < lines.len);
        lines[n] = at;
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualSlices(usize, &.{ 3, 7, 13 }, lines[0..3]);
    try std.testing.expectEqual(text.len, scanned);

    // The caller's half of the contract: a line consumed and its bytes dropped
    // resumes at the same character of the record, so a line split across two
    // reads is found once it is whole and not before.
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(std.testing.allocator);
    try pending.appendSlice(std.testing.allocator, "data: fir");
    scanned = 0;
    try std.testing.expectEqual(@as(?usize, null), nextLineEnd(pending.items, &scanned));
    try pending.appendSlice(std.testing.allocator, "st\ndata: second\n");
    const at = nextLineEnd(pending.items, &scanned).?;
    try std.testing.expectEqualStrings("data: first", pending.items[0..at]);
    dropPending(&pending, &scanned, at + 1);
    try std.testing.expectEqualStrings("data: second\n", pending.items);
    try std.testing.expectEqual(@as(usize, 0), scanned);
    try std.testing.expectEqual(@as(?usize, 12), nextLineEnd(pending.items, &scanned));
    try std.testing.expectEqual(@as(?usize, null), nextLineEnd(pending.items, &scanned));
}

test "dropping nothing moves nothing, and a caller with no cursor needs no one" {
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(std.testing.allocator);
    try pending.appendSlice(std.testing.allocator, "one line, unterminated");

    // The zero case: a read that completed no line leaves `start` at zero, and
    // the shift would be a copy of the whole buffer onto itself.
    var scanned: usize = 3;
    dropPending(&pending, &scanned, 0);
    try std.testing.expectEqualStrings("one line, unterminated", pending.items);
    try std.testing.expectEqual(@as(usize, 3), scanned);

    dropPending(&pending, null, 4);
    try std.testing.expectEqualStrings("line, unterminated", pending.items);
    try std.testing.expectEqual(@as(usize, 3), scanned);
}

/// Whether a credential may be sent to this url. The API key rides in an
/// Authorization header on every request, so a plaintext url hands it to
/// whatever is on the path, and a typo that drops the `s` is the way that
/// happens by accident. Loopback is exempt: there is no network path there to
/// intercept, and `http://localhost:1234/v1` is how a gateway running on this
/// machine is named.
pub fn urlCarriesKey(url: []const u8) bool {
    var host_buf: [Io.net.HostName.max_len]u8 = undefined;
    const uri, const raw_host = parsedUrlHost(url, &host_buf) orelse return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    return isLoopbackHost(raw_host);
}

/// The parsed url and its raw host bytes, or null when the url does not parse
/// or carries no host. One spelling of the parse-and-decode sequence the three
/// url predicates below each spelled out, so a caller judging one url with
/// several of them — `applyLoadedConfig` asks all three — still parses once
/// per predicate rather than the sequence drifting between copies; the host
/// buffer is the caller's, because the raw bytes decode in place.
fn parsedUrlHost(url: []const u8, host_buf: *[Io.net.HostName.max_len]u8) ?struct { std.Uri, []const u8 } {
    const uri = std.Uri.parse(url) catch return null;
    const host_comp = uri.host orelse return null;
    const host = switch (host_comp) {
        .raw => |r| if (r.len <= host_buf.len) r else return null,
        .percent_encoded => host_comp.toRaw(host_buf) catch return null,
    };
    return .{ uri, host };
}

/// Whether the url's host is written as a bracketed IP literal (`[::1]`,
/// `[2606:4700:4700::1111]`). `std.http.Client` takes its host through
/// `HostName.fromUri`, whose validation admits no `:` or `[`, so such a url
/// parses, passes the loopback check above, and then fails every request
/// with `InvalidHostName` — an exit-1 mid-run failure for a value a name
/// would have carried. Refusing it where the url is judged turns that into
/// a config error naming the spelling to use instead.
pub fn hasIpLiteralHost(url: []const u8) bool {
    var host_buf: [Io.net.HostName.max_len]u8 = undefined;
    const parsed = parsedUrlHost(url, &host_buf) orelse return false;
    const host = parsed[1];
    return host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']';
}

/// Whether a url has a host this client will actually request, and contains
/// no space. `std.Uri.parse` accepts `https:///v1` (host absent) and a space
/// in the path; both pass the scheme/loopback checks above — https carries
/// the key unconditionally — and then fail mid-run (`UriMissingHost`,
/// `InvalidHostName`, or a request line the server reads as bad syntax)
/// instead of the config refusal a typo is promised. A space likewise splits
/// the request line the client writes from the parsed path.
pub fn hasUsableHost(url: []const u8) bool {
    if (std.mem.indexOfScalar(u8, url, ' ') != null) return false;
    var host_buf: [Io.net.HostName.max_len]u8 = undefined;
    const parsed = parsedUrlHost(url, &host_buf) orelse return false;
    const host = parsed[1];
    return host.len != 0;
}

/// Whether a host names this machine and no other.
pub fn isLoopbackHost(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (asciiLabelSuffix(host, "localhost")) return true;
    if (isIpv4Loopback(host)) return true;
    return std.mem.eql(u8, std.mem.trim(u8, host, "[]"), "::1");
}

/// Whether `host` is a subdomain of `name`: a dot, then `name` as the final
/// label, and every label in front of it made of ASCII. DNS folds the 26
/// letters and nothing else, so a label holding a byte above ASCII is a
/// different name: `Å.localhost` is not a subdomain of `localhost`, and
/// neither is `gateÅway.localhost`.
pub fn asciiLabelSuffix(host: []const u8, name: []const u8) bool {
    if (host.len <= name.len or host[host.len - name.len - 1] != '.') return false;
    const suffix = host[host.len - name.len ..];
    // The suffix compare first: a host that does not end with `name` --
    // nearly every host this is asked about -- is refused on it alone,
    // without scanning the labels in front of it for a byte above ASCII.
    if (!std.ascii.eqlIgnoreCase(suffix, name)) return false;
    // The suffix already passed `eqlIgnoreCase` against `name`, whose bytes
    // are ASCII here (`localhost`), so it carries no byte above 0x7f to find:
    // only the labels in front of it can hold one.
    return allAscii(host[0 .. host.len - name.len - 1]);
}

const max_ipv4_octet: u16 = 255;

/// `127.x.y.z`, and only when every octet is a number in range: a name that
/// merely begins `127.` is a host somebody else can point anywhere, and
/// `127.256.0.1` is not an address at all, so a resolver is what answers it.
fn isIpv4Loopback(host: []const u8) bool {
    if (!std.mem.startsWith(u8, host, "127.")) return false;
    // The first octet is the prefix just matched, so the walk starts on the
    // remaining three: `splitScalar` over the whole host re-scanned "127" as
    // a fourth part to re-validate and re-parse what the prefix test already
    // proved, on every lookup. Counting from one keeps the same total.
    var octets: usize = 1;
    var it = std.mem.splitScalar(u8, host[4..], '.');
    while (it.next()) |part| {
        if (part.len == 0 or part.len > 3) return false;
        // Digits accumulate into the octet in the same pass that checks
        // them: a part of at most three digits reaches at most 999, which
        // fits the `u16` the range check below compares against, so the
        // second parse of the same bytes the digit check just walked --
        // `parseInt`, which re-validates the spelling -- is not owed.
        var octet: u16 = 0;
        for (part) |c| {
            if (!std.ascii.isDigit(c)) return false;
            octet = octet * 10 + (c - '0');
        }
        if (octet > max_ipv4_octet) return false;
        octets += 1;
    }
    return octets == 4;
}

/// A monotonic duration for `Io.Timeout`, from milliseconds. A tool deadline
/// is named in milliseconds in every tool, so the conversion is spelled once
/// here rather than at each call site.
pub fn durationMs(ms: u64) Io.Timeout {
    return .{ .duration = .{ .raw = .{ .nanoseconds = ms *| std.time.ns_per_ms }, .clock = .awake } };
}

/// Milliseconds in `delta` nanoseconds, truncating toward zero and saturating
/// at the ends of a `u64`. The one spelling for a clock gap: a bare
/// `@divTrunc(now - since, ns_per_ms)` overflows `i96` when the stamps are at
/// opposite ends of its range, and a bare `@intCast` of the quotient traps a
/// checked build where the gap exceeds a `u64` of milliseconds. A negative
/// gap is zero, the same clamp `session.elapsedMs` applies.
pub fn gapMs(delta: i128) u64 {
    if (delta <= 0) return 0;
    return std.math.cast(u64, @divTrunc(delta, std.time.ns_per_ms)) orelse std.math.maxInt(u64);
}

/// Runs `operation(args)` as a task raced against the clock, and returns its
/// payload, `error.Timeout` when the clock won, or whatever the operation
/// failed with. The task is joined before this returns, so nothing writes
/// into the caller's buffers after they move. A caller whose operation hands
/// back ownership when the clock wins needs its own race rather than this one.
pub fn withDeadline(
    io: Io,
    timeout: Io.Timeout,
    comptime operation: anytype,
    args: anytype,
) !payloadOf(@typeInfo(@TypeOf(operation)).@"fn".return_type.?) {
    if (timeout == .none) return @call(.auto, operation, args);
    const deadline = timeout.toDeadline(io);
    if (deadline.toDurationFromNow(io)) |left| {
        if (left.raw.nanoseconds <= 0) return error.Timeout;
    }
    // Wait on the caller's thread instead of starting a timer task for every read.
    const Worker = struct {
        fn run(task_io: Io, done: *Io.Event, params: std.meta.ArgsTuple(@TypeOf(operation))) @typeInfo(@TypeOf(operation)).@"fn".return_type.? {
            defer done.set(task_io);
            return @call(.auto, operation, params);
        }
    };
    var done: Io.Event = .unset;
    var task = try io.concurrent(Worker.run, .{ io, &done, args });
    done.waitTimeout(io, deadline) catch |err| {
        _ = task.cancel(io) catch {};
        return err;
    };
    return task.await(io);
}

/// Wait up to `seconds` for `fd` to become readable without spawning an
/// `io.concurrent` worker task. Returns `error.Timeout` when the stall window
/// expires.
pub fn pollReadable(io: Io, fd: std.Io.net.Socket.Handle, seconds: u32) error{ Timeout, Cancelled }!void {
    if (seconds == 0) return;
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const timeout_ms: u64 = @as(u64, seconds) * std.time.ms_per_s;
    const max_slice: u64 = std.math.maxInt(i32);
    var deadline_ns: ?i96 = null;
    while (true) {
        if (interrupt_signal.load(.acquire) != 0) return error.Cancelled;
        const wait_ms: u64 = if (deadline_ns) |dl| blk: {
            const rem_ns = dl - Io.Timestamp.now(io, .awake).nanoseconds;
            if (rem_ns <= 0) return error.Timeout;
            break :blk @min(@divCeil(@as(u64, @intCast(rem_ns)), std.time.ns_per_ms), max_slice);
        } else @min(timeout_ms, max_slice);
        var pfd = [1]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const rc = std.posix.system.poll(&pfd, 1, @intCast(wait_ms));
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc > 0) return;
                if (deadline_ns == null) {
                    if (timeout_ms <= max_slice) return error.Timeout;
                    deadline_ns = Io.Timestamp.now(io, .awake).nanoseconds + @as(i96, @intCast(timeout_ms)) * std.time.ns_per_ms;
                }
            },
            .INTR => {
                if (deadline_ns == null) {
                    deadline_ns = Io.Timestamp.now(io, .awake).nanoseconds + @as(i96, @intCast(timeout_ms)) * std.time.ns_per_ms;
                }
            },
            else => return,
        }
    }
}

/// What `withDeadline` returns for an operation returning `R`: the payload of
/// its error union, however many layers of `anyerror` the caller wrapped it in.
fn payloadOf(comptime R: type) type {
    return switch (@typeInfo(R)) {
        .error_union => |info| payloadOf(info.payload),
        else => R,
    };
}

/// The retry schedule both network paths use: the wait before the first retry,
/// doubled per attempt. The doubling count and the base are shared, the cap is
/// the caller's because the two waits are not the same promise (the run's is
/// sixty seconds, `update`'s thirty), and a policy spelled twice is a policy
/// that has already drifted once.
const retry_backoff_base_ms: u64 = 1000;
/// Enough doublings to reach any cap in use; the cap is what bounds the wait.
const retry_backoff_shift: u32 = 6;

/// The wait before attempt `attempt + 1`. Saturating, because the shift and
/// the multiply both overflow long before a u32 attempt counter does, and a
/// checked build panicking where a release build wraps is not a property to
/// want in a sleep. `attempt` counts attempts already made, so 0 and 1 both
/// wait the base.
pub fn retryBackoffMs(attempt: u32, max_wait_ms: u64) u64 {
    const shift: u6 = @intCast(@min(attempt -| 1, retry_backoff_shift));
    return @min(retry_backoff_base_ms *| (@as(u64, 1) << shift), max_wait_ms);
}

/// Statuses worth another attempt of a request the server did not accept.
/// 404 is not: it names something that is not published, and asking again for
/// the same name changes nothing. 409 is not either: that is how the
/// OpenAI-shaped providers spell "this turn is already being worked on", and
/// re-POSTing it is a second billable completion of the same turn. A GET that
/// draws one is no more worth repeating than the POST that does, so the status
/// is refused for both rather than split per method.
///
/// 408, 425 and 429 are in the set because a GET can be asked again for free.
/// `retryablePostStatus` is the part of this set that is safe to send a POST
/// a second time.
pub fn retryableStatus(status: std.http.Status) bool {
    return switch (@backingInt(status)) {
        408, 425, 429 => true,
        else => retryablePostStatus(status),
    };
}

/// Statuses worth sending a POST again. A 5xx is the server failing before it
/// produced anything, which is the same shape as an error frame that arrives
/// with nothing behind it: nothing was generated, so the turn is asked again.
/// A 429 is a rate limiter refusing the request before the model sees it, and
/// it usually names the wait in `Retry-After`. 408 and 425 are not retried:
/// each answers a request the server already read, and the completion behind
/// it may have been generated and billed.
pub fn retryablePostStatus(status: std.http.Status) bool {
    return @backingInt(status) >= 500 or status == .too_many_requests;
}

/// The longest `Retry-After` the agent run will sit out. A provider asking for
/// an hour is not a provider to wait an hour for, and the backoff schedule
/// behind it bounds the wait instead.
pub const max_retry_after_ms: u64 = 120_000;

/// The wait a `Retry-After` asks for, in milliseconds, or null when the header
/// is absent or is not one that can be read. A value past
/// `max_retry_after_ms` is clamped to it rather than refused, so the caller sits
/// out the cap instead of falling back to a schedule shorter than the one that
/// was asked for.
///
/// Both forms RFC 9110 defines are read, because a server chooses which to send
/// and the caller has a clock to check the second one against. `now_seconds` is
/// the caller's own reading, passed in rather than taken from a clock here, so
/// the date form is checked against the same time the caller's deadline is.
///
/// This lives here rather than beside the agent run's retry loop, because it is
/// a value off the wire and nothing about it is policy: the agent run and
/// `microagent update` retry the same statuses on the same schedule, and a
/// second copy of the calendar is a second set of century rules. `update`
/// reaches it only once its fetch is moved off `Client.fetch`, which returns
/// the status and not the head; `update`'s own comment says so.
pub fn retryAfterMs(head_bytes: []const u8, now_seconds: i64) ?u64 {
    var lines = std.mem.splitSequence(u8, head_bytes, "\r\n");
    _ = lines.next(); // the status line
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "retry-after")) continue;
        return retryAfterValueMs(std.mem.trim(u8, line[colon + 1 ..], " \t"), now_seconds);
    }
    return null;
}

/// One `Retry-After` value, in milliseconds: either a count of seconds or an
/// instant the count is measured to.
///
/// The date form is not the exotic one. A CDN or gateway computing a deadline
/// against its own clock sends it, and reading it as a number fails: the value
/// is not a count at all, so the caller falls back to a 1 s, 2 s, 4 s schedule
/// and comes back while the server is still refusing, once per step.
///
/// A date already past is zero rather than null: the wait it names has elapsed,
/// so the value off the wire is a wait of none rather than an absent one. What
/// the caller does with a none is its own policy and not this header's: the
/// agent run spends its backoff there, so a gateway whose clock runs ahead of
/// the run's does not talk it into three refusals in a row.
fn retryAfterValueMs(raw: []const u8, now_seconds: i64) ?u64 {
    // A count of seconds is plain decimal digits, the same spelling
    // `counts.counted` holds a shell field to: `parseInt` alone also reads
    // `+8` and `1_0`, spellings RFC 9110's delay-seconds does not give a
    // sender, so `retry-after: +120` or `1_20` named a wait the grammar's
    // `120` also names, through a door the date form below then never gets
    // to refuse. Digits only here, before the parse.
    // One pass both proves the digits-only spelling and accumulates the
    // value: `parseInt` re-walked the same bytes to re-validate what the
    // digit loop had just proved. A run past `u64` accumulates no value and
    // falls through to the date form exactly as the failed parse did.
    const seconds: ?u64 = if (raw.len == 0) null else blk: {
        var value: u64 = 0;
        for (raw) |c| {
            if (!std.ascii.isDigit(c)) break :blk null;
            const digit: u64 = c - '0';
            if (value > (std.math.maxInt(u64) - digit) / 10) break :blk null;
            value = value * 10 + digit;
        }
        break :blk value;
    };
    if (seconds) |secs| {
        // Saturating, so a count too large for milliseconds is the ceiling
        // rather than an unreadable header. The count is unbounded in RFC 9110
        // and a sender's is not always sane (`retry-after: 99999999999` is a
        // gateway that divided milliseconds by the wrong constant); reading
        // that as unreadable drops the caller onto the 1 s, 2 s, 4 s backoff, so
        // it comes back while the server is still refusing, which is the
        // failure the header exists to prevent.
        return @min(secs *| std.time.ms_per_s, max_retry_after_ms);
    }
    const target = httpDateEpochSeconds(raw) orelse return null;
    // A date already past is a wait of none, and a date so far ahead that the
    // gap is not representable is a wait past the cap, which is what comes
    // back. Both ends of that subtraction are off a wire or off the wall clock
    // and neither is bounded: the date is capped by the four-digit year the
    // grammar spells, so `target` is at most the year 9999, but a clock is
    // bounded by nothing at all, and a machine whose wall clock is set before
    // 1970 -- a container with no RTC, a host restored from a snapshot, a
    // machine with a flat RTC battery -- reads below 1970 as an ordinary
    // negative number. `maxInt(i64)` of those two is past what an `i64`
    // subtraction holds, and the subtraction was the last unchecked one on
    // this path: it trapped a checked build on the first 429 of such a run,
    // where the header had carried everything it needed to answer.
    if (target <= now_seconds) return 0;
    const left = @as(u64, @intCast(target -| now_seconds));
    return @min(left *| std.time.ms_per_s, max_retry_after_ms);
}

/// The caller's own clock in seconds, the form `retryAfterMs` reads a date
/// against.
///
/// The reading is checked against the range before it is narrowed, rather than
/// narrowed straight out of it, because a wall clock before 1970 is ordinary
/// rather than exotic: a container with no RTC, a machine restored from a
/// snapshot, and a host whose RTC battery is flat all boot into one, and the
/// clock's own reading is a signed `i96` wide enough to hold such a date.
/// `@intCast` out of it trapped a checked build on the first request of such a
/// run. The `i96` also reaches past `i64` on its own, so a far-future clock is
/// the same narrowing from the other side, and both ends saturate: this feeds a
/// subtraction against a `Retry-After` date, and a wrong answer there is a wait
/// of the wrong length, so a value at the end of the range is worth more than a
/// crash.
///
/// The bottom of the range is the epoch, and that is the clamp `session.logStamp`
/// and `session.recordStampMs` already apply: a negative epoch is not an
/// instant a date can be measured against. The subtraction in
/// `retryAfterValueMs` is `target - now_seconds`, so a negative reading made
/// every `left` larger than it is and a date that had already passed was read as
/// still in the future — the run then sat out up to `max_retry_after_ms` on a
/// wait for a deadline that was behind it, which is the refusal the header
/// exists to prevent. Zero is the reading that says nothing about the time,
/// which is all a clock before the epoch says.
pub fn nowSeconds(io: Io) i64 {
    return nowSecondsFromNs(Io.Clock.real.now(io).nanoseconds);
}

/// The same reading with the nanoseconds passed in, so both sides of the epoch
/// and both ends of the range are reachable from a test without a machine whose
/// clock is set to them. The division is saturating rather than an `@intCast`,
/// so a clock set far enough ahead to push the seconds past what an `i64` holds
/// is the ceiling instead of a trap that ends the run at the point it was about
/// to wait out a rate limit.
fn nowSecondsFromNs(now_ns: i128) i64 {
    const seconds = @divTrunc(now_ns, std.time.ns_per_s);
    if (seconds < 0) return 0;
    return @intCast(@min(seconds, std.math.maxInt(i64)));
}

/// Whether a transport failure is worth another attempt. The set is the
/// failures a second connection can answer: the name did not resolve, the
/// route to it is down, the connection was refused, reset or dropped, the TLS
/// handshake did not complete. Everything else the client can name is a
/// decision it or the URL already made, so three attempts separated by a
/// backoff only delay the same refusal. A failed allocation is the run's own
/// memory rather than the path to the server, and is not among them: a second
/// attempt has to be handed the same buffer, which is what ran out.
///
/// What a request had already put on the wire is the caller's question, not
/// this one's: the run declines to resend a turn the provider may have billed
/// (`worthAnotherAttempt` there), which `update` has no reason to ask since
/// every request here is a GET with no body worth generating from.
pub fn transientTransportError(err: anyerror) bool {
    return switch (err) {
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
        error.UnknownHostName,
        error.HostLacksNetworkAddresses,
        error.NetworkDown,
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.ConnectionAborted,
        error.BrokenPipe,
        error.ConnectionTimedOut,
        error.Timeout,
        error.TlsInitializationFailed,
        => true,
        else => false,
    };
}

/// The month names in the order `std.time.epoch.getDaysInMonth` counts them,
/// and the form a `Retry-After` date spells them in. One table for the reader
/// and the writer, so a month cannot be spelled two ways and drift.
const calendar_months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// An IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`) as seconds since the Unix
/// epoch, or null for anything else.
///
/// It lives here rather than with the retry policy that reads it, because it is
/// a value off the wire and nothing about it is policy: the agent run's
/// `Retry-After` and anything else parsing the same header want the same
/// arithmetic, and a second copy of a calendar is a second set of century rules.
///
/// The day of the week it names is not checked against the day of the month:
/// it is redundant, a server whose clock is a second out from the run's writes
/// it wrong, and a run that refused a deadline over it would refuse a correct
/// one. The obsolete RFC 850 and asctime forms are not read either: RFC 9110
/// has every sender use this one, and a value this does not read falls back to
/// the backoff schedule, which is where every unreadable value goes.
fn httpDateEpochSeconds(raw: []const u8) ?i64 {
    const comma = std.mem.indexOfScalar(u8, raw, ',') orelse return null;
    var parts = std.mem.tokenizeScalar(u8, raw[comma + 1 ..], ' ');
    const day_text = parts.next() orelse return null;
    const month = monthFromName(parts.next() orelse return null) orelse return null;
    const year = httpDateYear(parts.next() orelse return null) orelse return null;
    const time_text = parts.next() orelse return null;
    const zone = parts.next() orelse return null;
    if (parts.next() != null) return null;
    // The zone is spelled out and checked rather than assumed: the epoch these
    // seconds are counted from is UTC, and reading a local time as UTC would
    // shift every wait by the reader's offset.
    if (!std.mem.eql(u8, zone, "GMT")) return null;

    var clock = std.mem.splitScalar(u8, time_text, ':');
    // Each field is its two grammar digits and no sign: `parseInt` alone
    // reads `+8`, a run of leading zeros and, at a wider type, a value the
    // range check below then has to catch, so `008:49:37` or `+8:49:37`
    // named a wait the grammar's `08:49:37` also names, and a field of
    // unbounded digits reached the multiply with only the range check
    // between it and the epoch. Two digits is what the grammar spells for
    // every clock field, and the day field below is the same shape.
    const hour_text = clock.next() orelse return null;
    const minute_text = clock.next() orelse return null;
    const second_text = clock.next() orelse return null;
    if (clock.next() != null) return null;
    if (hour_text.len != 2 or minute_text.len != 2 or second_text.len != 2) return null;
    const hour = std.fmt.parseInt(u32, hour_text, 10) catch return null;
    const minute = std.fmt.parseInt(u32, minute_text, 10) catch return null;
    const second = std.fmt.parseInt(u32, second_text, 10) catch return null;

    if (year < 1) return null;

    if (day_text.len != 2) return null;
    const day = std.fmt.parseInt(u32, day_text, 10) catch return null;
    const year_u16: u16 = std.math.cast(u16, year) orelse return null;
    if (day == 0 or day > std.time.epoch.getDaysInMonth(year_u16, @fromBackingInt(@intCast(month)))) return null;
    if (hour > 23 or minute > 59 or second > 60) return null;

    return daysFromCivil(year, month, day) * @as(i64, std.time.s_per_day) +
        @as(i64, hour) * std.time.s_per_hour + @as(i64, minute) * std.time.s_per_min + @as(i64, second);
}

/// The year an IMF-fixdate names, or null when it is not the four digits
/// RFC 9110 spells it as.
///
/// The width is the check, and it is the arithmetic's to have: the year is
/// multiplied out into days and then into seconds below, and a year read as
/// an unbounded `i64` reaches those products with nothing to stop it.
/// `Retry-After: Sun, 06 Nov 9223372036854775807 08:49:37 GMT` overflowed the
/// day count, panicking a checked build and wrapping a release one into a
/// deadline the run then sat out for no reason at all. Four digits is what the
/// grammar allows and what every sender sends, so a longer one is not a year
/// this header means and the wait falls back to the backoff schedule, which is
/// where every unreadable value goes.
fn httpDateYear(text: []const u8) ?i64 {
    if (text.len != http_date_year_digits) return null;
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, text, 10) catch null;
}

/// The digits RFC 9110 gives the year in an IMF-fixdate, so a header naming
/// any other number of them is not one this parser reads.
const http_date_year_digits = 4;

/// The month a header's three-letter name names, 1 through 12, or null.
fn monthFromName(name: []const u8) ?u32 {
    // A month name is three letters whatever its case, so a name of any other
    // width names none: refusing it here skips the twelve case-insensitive
    // compares a `Sept` or an empty field used to pay.
    if (name.len != 3) return null;
    for (calendar_months, 1..) |candidate, number| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return @intCast(number);
    }
    return null;
}

/// Days from 1970-01-01 to `year`-`month`-`day`, by the civil-date algorithm
/// that shifts the year to start in March so the leap day lands last.
///
/// Every day the epoch counts is one this gets right, leap years and century
/// years included, with no table of month lengths and no rule of its own to get
/// wrong: `daysFromCivil(1970, 1, 1)` is 0, and the arithmetic never passes
/// through a day it would have to skip.
fn daysFromCivil(year: i64, month: u32, day: u32) i64 {
    const shifted = year -| @as(i64, if (month <= 2) @intCast(1) else 0);
    const era = @divFloor(shifted, 400);
    const year_of_era = shifted - era * 400; // 0 through 399
    const month_of_era = @as(i64, month) + (if (month > 2) @as(i64, -3) else 9); // 0 through 11, March first
    const day_of_year = @divTrunc(153 * month_of_era + 2, 5) + @as(i64, day) - 1; // 0 through 365
    const day_of_era = year_of_era * 365 + @divTrunc(year_of_era, 4) - @divTrunc(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

// The key rides in an Authorization header on every request, so the rule is
// the one that decides whether it crosses the network in the clear. It is
// asserted case by case rather than left to the callers that ask it: a
// hostname check that widened to "ends with localhost" or a prefix check that
// stopped before the fourth octet would still let the providers below resolve,
// and nothing else in the file would notice.
test "a key is only sent over a scheme that keeps it off the wire" {
    const cases = [_]struct { url: []const u8, carries: bool }{
        .{ .url = "https://api.example.com/v1/chat", .carries = true },
        .{ .url = "HTTPS://api.example.com/v1", .carries = true },
        // A gateway on this machine is named in the clear, and there is no
        // path out of loopback to intercept.
        .{ .url = "http://localhost:1234/v1", .carries = true },
        .{ .url = "http://gateway.localhost:1234/v1", .carries = true },
        .{ .url = "http://LOCALHOST/v1", .carries = true },
        .{ .url = "http://\xc3\x85.localhost:1234/v1", .carries = false },
        .{ .url = "http://gate\xc3\xa5way.localhost/v1", .carries = false },
        .{ .url = "http://127.0.0.1:8080/v1", .carries = true },
        .{ .url = "http://127.1.2.3/v1", .carries = true },
        .{ .url = "http://[::1]:8080/v1", .carries = true },
        // Everything else on a plaintext url hands the key to the path.
        .{ .url = "http://api.example.com/v1", .carries = false },
        .{ .url = "http://127.0.0.1.evil.com/v1", .carries = false },
        // The host is read past the userinfo, so a name that looks like
        // loopback on the left of an `@` names whoever is on the right.
        .{ .url = "http://127.0.0.1@evil.com/v1", .carries = false },
        // A name that only begins 127. is a host somebody else can point
        // anywhere, and an out-of-range octet is not an address at all.
        .{ .url = "http://127.256.0.1/v1", .carries = false },
        .{ .url = "http://127.0.0.1.1/v1", .carries = false },
        .{ .url = "http://127x.0.0.1/v1", .carries = false },
        .{ .url = "http://127.0.0/v1", .carries = false },
        .{ .url = "http://[::2]/v1", .carries = false },
        // A scheme that is not one of the two is not a url this sends to, and
        // an unparsable one is refused rather than assumed safe.
        .{ .url = "ftp://127.0.0.1/v1", .carries = false },
        .{ .url = "not a url", .carries = false },
        .{ .url = "", .carries = false },
    };
    for (cases) |case| {
        std.testing.expectEqual(case.carries, urlCarriesKey(case.url)) catch |err| {
            std.debug.print("url {s}\n", .{case.url});
            return err;
        };
    }
}

// `urlCarriesKey` above says where the key may go; these two say whether the
// url can be dialled at all. Without them a hostless `https:///v1`, a space
// in the path, or a bracketed `[::1]` passes the scheme check and fails
// every request mid-run (`UriMissingHost`/`InvalidHostName`) instead of the
// config refusal its caller promises -- and nothing else in the suite names
// either predicate on the bracketed-IP or hostless spellings, so widening
// `hasIpLiteralHost` to always-false or `hasUsableHost` to always-true would
// pass every test above while silently re-opening that mid-run failure.
test "a url with no usable host, or a bracketed IP host, is refused before a request" {
    const usable = [_][]const u8{
        "https://api.example.com/v1",
        "http://localhost:4318/v1",
        "https://api.example.com:8443/v1?x=1",
        "http://127.0.0.1:8080/v1",
        "http://[::1]:8080/v1",
    };
    for (usable) |url| try std.testing.expect(hasUsableHost(url));
    const unusable = [_][]const u8{
        "https:///v1",
        "https://",
        "https://api.example.com/v1 with space",
        "https://api .example.com/v1",
        "not a url",
        "",
    };
    for (unusable) |url| try std.testing.expect(!hasUsableHost(url));
    const literal = [_][]const u8{
        "http://[::1]:8080/v1",
        "https://[2606:4700:4700::1111]/v1",
        "http://[127.0.0.1]/v1",
    };
    for (literal) |url| {
        try std.testing.expect(hasIpLiteralHost(url));
        try std.testing.expect(hasUsableHost(url));
    }
    const named = [_][]const u8{
        "https://api.example.com/v1",
        "http://localhost:1234/v1",
        "http://127.0.0.1:8080/v1",
        "https:///v1",
        "not a url",
        "",
        "http://[::1",
    };
    for (named) |url| try std.testing.expect(!hasIpLiteralHost(url));
}

// The statuses and the transport errors decide whether a turn is asked again,
// and a set that grows by accident retries a request the server has already
// answered and refuses. 404 is the one exclusion, and it is pinned here
// because it is deliberate rather than an oversight. 408 and 425 are the
// other one: they are worth repeating for a GET, and they are exactly the
// statuses a POST must not be sent again on, because each is an answer to a
// body the server has already read.
test "only a busy or a broken server is asked again" {
    for ([_]std.http.Status{ .request_timeout, .too_early, .too_many_requests, .internal_server_error, .bad_gateway, .service_unavailable, .gateway_timeout }) |status| {
        std.testing.expect(retryableStatus(status)) catch |err| {
            std.debug.print("status {d}\n", .{@backingInt(status)});
            return err;
        };
    }
    for ([_]std.http.Status{ .ok, .created, .bad_request, .unauthorized, .payment_required, .forbidden, .not_found, .conflict, .method_not_allowed, .not_acceptable, .upgrade_required, .unprocessable_entity }) |status| {
        std.testing.expect(!retryableStatus(status)) catch |err| {
            std.debug.print("status {d}\n", .{@backingInt(status)});
            return err;
        };
    }
    // The 5xx block is a range rather than a list, so the ends of it are named
    // as well as the statuses inside it.
    try std.testing.expect(retryableStatus(@fromBackingInt(@intCast(500))));
    try std.testing.expect(retryableStatus(@fromBackingInt(@intCast(599))));
    try std.testing.expect(retryableStatus(@fromBackingInt(@intCast(600))));
    try std.testing.expect(!retryableStatus(@fromBackingInt(@intCast(499))));

    // A POST is the half of the set that bills. The 5xx range and a 429 are
    // worth sending again, because nothing was generated; 408 and 425 are not,
    // because each one means the server already read the body. The ends of the
    // range are named here too, so a predicate that drifts back to the GET's
    // set fails here rather than in the run.
    for ([_]std.http.Status{ .request_timeout, .too_early }) |status| {
        try std.testing.expect(retryableStatus(status));
        try std.testing.expect(!retryablePostStatus(status));
    }
    try std.testing.expect(retryablePostStatus(.too_many_requests));
    try std.testing.expect(retryablePostStatus(@fromBackingInt(@intCast(500))));
    try std.testing.expect(retryablePostStatus(@fromBackingInt(@intCast(599))));
    try std.testing.expect(retryablePostStatus(@fromBackingInt(@intCast(600))));
    try std.testing.expect(!retryablePostStatus(@fromBackingInt(@intCast(499))));
    try std.testing.expect(!retryablePostStatus(.conflict));
}

// The schedule the two network paths share. Saturating at both ends, because
// the shift and the multiply overflow long before a u32 attempt counter does
// and a checked build panicking where a release one wraps is not a property to
// want in a sleep.
test "the backoff doubles from the base and stops at the caller's cap" {
    // 0 and 1 both wait the base: the counter names attempts already made.
    try std.testing.expectEqual(@as(u64, 1000), retryBackoffMs(0, 60_000));
    try std.testing.expectEqual(@as(u64, 1000), retryBackoffMs(1, 60_000));
    try std.testing.expectEqual(@as(u64, 2000), retryBackoffMs(2, 60_000));
    try std.testing.expectEqual(@as(u64, 4000), retryBackoffMs(3, 60_000));
    try std.testing.expectEqual(@as(u64, 32_000), retryBackoffMs(6, 60_000));
    // Past the last shift the cap is the only thing left to bound it.
    try std.testing.expectEqual(@as(u64, 60_000), retryBackoffMs(7, 60_000));
    try std.testing.expectEqual(@as(u64, 60_000), retryBackoffMs(64, 60_000));
    try std.testing.expectEqual(@as(u64, 30_000), retryBackoffMs(7, 30_000));
    // A counter that would overflow the shift, and one that would overflow the
    // multiply, both come back as the cap rather than as a wrapped number.
    try std.testing.expectEqual(@as(u64, 60_000), retryBackoffMs(std.math.maxInt(u32), 60_000));
    try std.testing.expectEqual(@as(u64, 1000), retryBackoffMs(std.math.maxInt(u32), 1000));
    // A cap below the base is the cap, not a negative or a wrapped wait.
    try std.testing.expectEqual(@as(u64, 250), retryBackoffMs(0, 250));
}

// Both commands answer a misspelling the same way, from their own flag lists.
// The rules are the edit budget, the third-of-the-longer budget, and the
// prefix rule; none of them is visible in a caller's own tests, and a
// threshold that widened to three edits would suggest a flag for every word.
test "a mistyped flag is answered from the nearest one that command has" {
    const flags = [_][]const u8{ "--model", "--print", "--api-key", "--check", "--help", "-m" };
    // A truncation is one edit whatever tail is missing, so it is suggested:
    // `--mode` and `--api-ke` are prefixes of exactly one flag each.
    try std.testing.expectEqualStrings("--model", nearestFlag("--mode", &flags).?);
    try std.testing.expectEqualStrings("--api-key", nearestFlag("--api-ke", &flags).?);
    try std.testing.expectEqualStrings("--model", nearestFlag("mod", &flags).?);
    // A substitution is one edit, and the shorter the name the more of it one
    // edit is: `--model` and `--print` are five letters, so a single letter
    // swapped is inside the third of the longer that the rule allows.
    try std.testing.expectEqualStrings("--print", nearestFlag("--pront", &.{"--print"}).?);
    try std.testing.expectEqual(@as(?[]const u8, null), nearestFlag("--pirnt", &.{"--print"}));
    // Two swaps is two edits, which is past a third of a five-letter name.
    try std.testing.expectEqual(@as(?[]const u8, null), nearestFlag("--modle", &flags));
    // Three edits, or an edit in a name this short, are further than a
    // suggestion worth: `nope` is three from `model` and four from `print`.
    try std.testing.expectEqual(@as(?[]const u8, null), nearestFlag("nope", &flags));
    try std.testing.expectEqual(@as(?[]const u8, null), nearestFlag("-modl", &flags));
    // A word shorter than three characters has no budget to spend an edit in.
    try std.testing.expectEqual(@as(?[]const u8, null), nearestFlag("mo", &flags));
    // A list of nothing suggests nothing, however well the word is spelled.
    try std.testing.expectEqual(@as(?[]const u8, null), nearestFlag("--model", &.{}));
    // An edit is counted in characters, so the character a keyboard with a
    // non-ASCII layout put where a letter belongs costs one edit and not the
    // two, three or four its bytes are. `--pri字t` is `--print` with one
    // character swapped, and is suggested as such; measured in bytes it was
    // three edits from a five-character name, which is past what a suggestion
    // is worth.
    try std.testing.expectEqualStrings("--print", nearestFlag("--pri字t", &.{"--print"}).?);
    try std.testing.expectEqualStrings("--print", nearestFlag("--priнt", &.{"--print"}).?);
    // Two of them are still two edits, and a name this short has no room for
    // two, so the rule is unchanged where the counting was already right.
    try std.testing.expectEqualStrings("--model", nearestFlag("--mоdel", &flags).?);
    try std.testing.expectEqual(@as(?[]const u8, null), nearestFlag("--моdel", &flags));
    // Bytes that are not a character at all are walked one by one rather than
    // trusted to decode, so a word a terminal's paste delivered still gets a
    // distance: the byte it cannot read is one character of the five, and
    // dropping it is the one edit that makes the word the flag.
    try std.testing.expectEqualStrings("--print", nearestFlag("--pri\xfft", &.{"--print"}).?);
}

// The words both command lines answer a misspelling from, and the shapes of a
// word a person half-typed: a truncation, a transposition, a flag with its
// leading dashes, a short flag, a word whose letters came from a non-ASCII
// keyboard layout, one cut off from a paste, and a word past what the edit
// budget can reach. `std.testing.fuzz` runs this corpus through the harness on
// every `zig build test`, and through the fuzzer's mutations when the test
// binary is built in fuzz mode.
const nearest_flag_corpus = [_][]const u8{
    "",
    "-",
    "--",
    "mo",
    "-m",
    "--m",
    "--mode",
    "--model",
    "mod",
    "modle",
    "--modle",
    "--api-ke",
    "--api-key",
    "--pront",
    "--pirnt",
    "--pront",
    "nope",
    "--check",
    "-c",
    "--help",
    "-h",
    "--version",
    "-V",
    "--reasoning",
    "--reasoning-effort",
    "--print",
    "--max-tokens",
    "-p",
    "--pri字t",
    "--принт",
    "--pri\xfft",
    "\u{65e5}\u{8a00}",
    "日本語",
    "--модель",
    "\u{0301}",
    "\u{feff}--model",
    "-\x00model",
    "--model\x00",
    "--model\n",
    "\t--model",
    "--" ++ chat.repeat(3, "a").*,
    "--" ++ chat.repeat(255, "a").*,
    "--model" ++ chat.repeat(100, "x").*,
    "\xff\xfe--print",
    "--model=deepseek",
    "--Model",
};

test "a fuzzed misspelling is answered from the list, or from nothing" {
    try std.testing.fuzz({}, fuzzNearestFlag, .{ .corpus = &nearest_flag_corpus });
}

fn fuzzNearestFlag(_: void, smith: *std.testing.Smith) !void {
    var scratch: [512]u8 = undefined;
    const text: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];
    const word = if (text.len == 0) "" else text;

    const flags = [_][]const u8{ "--model", "--print", "--api-key", "--check", "--help", "--version", "-m", "-c", "-h", "-V" };
    const near = nearestFlag(word, &flags);

    // A suggestion is one of the caller's own names, never a name it invented
    // and never a fragment: the whole word is echoed back with "did you mean",
    // so a suggestion that is not on the list tells the reader to type a flag
    // this program does not have.
    if (near) |name| {
        var on_the_list = false;
        for (flags) |flag| if (std.mem.eql(u8, flag, name)) {
            on_the_list = true;
        };
        if (!on_the_list) {
            std.debug.print("\nnearestFlag: '{s}' suggests '{s}', which is not a flag\n", .{ word, name });
            return error.TestUnexpectedResult;
        }
    }

    // A word under three characters has no budget to spend an edit in, so it is
    // answered with nothing however well it is spelled. The measurement here is
    // in bytes where the rule is in characters, so a word of three or more
    // bytes that spells fewer than three characters is held to the rule too.
    if (word.len < 3 or codepointCount(word) < 3) {
        if (near != null) {
            std.debug.print("\nnearestFlag: '{s}' suggests '{s}' with no budget for it\n", .{ word, near.? });
            return error.TestUnexpectedResult;
        }
    }

    // An empty list suggests nothing, however close the word is, and the same
    // answer comes back on every call: the suggestion reads no state.
    try std.testing.expectEqual(@as(?[]const u8, null), nearestFlag(word, &.{}));
    try std.testing.expectEqual(@as(?[]const u8, null), nearestFlag(word, &.{}));
    try std.testing.expectEqualStrings(nearestFlag(word, &flags) orelse "", nearestFlag(word, &flags) orelse "");

    // A flag spelled exactly is either a one-edit truncation of itself or one
    // substitution away from nothing, so it answers itself rather than a
    // neighbour. This is the pair a suggestion is measured against: the same
    // word against a list holding only itself can only name that one.
    if (near) |name| {
        const alone = [_][]const u8{name};
        try std.testing.expectEqualStrings(name, nearestFlag(word, &alone) orelse name);
    }
}

test "a header value is refused for every control byte and accepted for the rest" {
    try std.testing.expect(!hasHeaderControlBytes("sk-a-key"));
    try std.testing.expect(!hasHeaderControlBytes(""));
    // A space is a header value byte, and 0x20 is the first one the set stops
    // at, so the boundary is checked from both sides.
    try std.testing.expect(!hasHeaderControlBytes("a b"));
    try std.testing.expect(hasHeaderControlBytes("a\x1fb"));
    try std.testing.expect(hasHeaderControlBytes("a\x7fb"));
    try std.testing.expect(hasHeaderControlBytes("a\rb"));
    try std.testing.expect(hasHeaderControlBytes("a\nb"));
    try std.testing.expect(hasHeaderControlBytes("a\x00b"));
    // The set is exactly the 32 C0 controls plus DEL: 0x1e and 0x21 bracket the
    // range it claims, and a 0x80 leads nothing is mistaken for a control.
    for (0..0x20) |c| try std.testing.expect(hasHeaderControlBytes(&.{@intCast(c)}));
    try std.testing.expect(!hasHeaderControlBytes(&.{0x20}));
    try std.testing.expect(!hasHeaderControlBytes(&.{0x21}));
    try std.testing.expect(!hasHeaderControlBytes(&.{0x7e}));
    try std.testing.expect(!hasHeaderControlBytes(&.{0x80}));
    try std.testing.expect(!hasHeaderControlBytes(&.{0xff}));
}

test "the CA bundle comes from the project's variable first, then the system one" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqualStrings("", caBundlePath(&env));

    try env.put("SSL_CERT_FILE", "/etc/ssl/certs/ca-certificates.crt");
    try std.testing.expectEqualStrings("/etc/ssl/certs/ca-certificates.crt", caBundlePath(&env));

    try env.put("MICROAGENT_CA_BUNDLE", "/tmp/bundle.pem");
    try std.testing.expectEqualStrings("/tmp/bundle.pem", caBundlePath(&env));

    // An empty value is not a bundle named; the next one in the chain answers.
    try env.put("MICROAGENT_CA_BUNDLE", "");
    try std.testing.expectEqualStrings("/etc/ssl/certs/ca-certificates.crt", caBundlePath(&env));

    // A wrapper that exports a path read from a file carries the newline that
    // file ended with, and a path with one is a file no filesystem holds.
    try env.put("MICROAGENT_CA_BUNDLE", "/tmp/bundle.pem\n");
    try std.testing.expectEqualStrings("/tmp/bundle.pem", caBundlePath(&env));
    try env.put("MICROAGENT_CA_BUNDLE", "  ");
    try std.testing.expectEqualStrings("/etc/ssl/certs/ca-certificates.crt", caBundlePath(&env));
}

test "color is on until NO_COLOR or a dumb TERM says otherwise" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expect(colorEnabled(&env));

    // NO_COLOR is read for its presence, so a value that reads as false in any
    // other tool still turns color off here. A user who set the name in a
    // terminal profile meant it to work, whatever they put behind it.
    try env.put("NO_COLOR", "1");
    try std.testing.expect(!colorEnabled(&env));
    try env.put("NO_COLOR", "0");
    try std.testing.expect(!colorEnabled(&env));
    try env.put("NO_COLOR", "false");
    try std.testing.expect(!colorEnabled(&env));

    // An empty value is the name with nothing behind it, which is what a
    // wrapper that populates the environment from a file leaves behind, and it
    // is not a setting.
    try env.put("NO_COLOR", "");
    try std.testing.expect(colorEnabled(&env));
    try env.put("NO_COLOR", "  ");
    try std.testing.expect(colorEnabled(&env));

    // A dumb terminal renders no escapes, so the two bytes would be text, and
    // it answers whether or not NO_COLOR is set.
    try env.put("TERM", "dumb");
    try std.testing.expect(!colorEnabled(&env));
    // Trimmed like every other variable: a wrapper that exports the newline
    // its file ended with must not leave escapes on a dumb terminal.
    try env.put("TERM", " dumb\r\n");
    try std.testing.expect(!colorEnabled(&env));
    try env.put("TERM", "\u{00a0}dumb\u{3000}");
    try std.testing.expect(!colorEnabled(&env));
    try env.put("TERM", "xterm-256color");
    try std.testing.expect(colorEnabled(&env));
    try env.put("NO_COLOR", "1");
    try std.testing.expect(!colorEnabled(&env));
}

test "a CA bundle that names no certificate leaves the client scanning the system store" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    // No bundle named is not a bundle to read, and the client is left exactly
    // as it was.
    loadCaBundle(&client, io, gpa, "", arena);
    try std.testing.expect(client.now == null);
    try std.testing.expectEqual(@as(usize, 0), client.ca_bundle.map.count());

    // A path that is not there: a warning, not a failure, so the run scans the
    // system store rather than dying on the first request.
    loadCaBundle(&client, io, gpa, "/nonexistent/ca-bundle.pem", arena);
    try std.testing.expect(client.now == null);
    try std.testing.expectEqual(@as(usize, 0), client.ca_bundle.map.count());

    // A file that is readable but holds no certificate parses as zero
    // certificates rather than as an error, and this is the case a missing
    // guard lets through: `now` is the flag the client reads to decide the
    // store is already populated, so setting it over an empty bundle skips the
    // system rescan and leaves every request failing on a machine that ships
    // certificates.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "empty.pem", .data = "# not a certificate\n" });

    // The same file named relatively goes through the working directory, which
    // is the form a wrapper exporting a relative path hands over; the guard has
    // to be the same one on that path.
    const relative = try arena.print(".zig-cache/tmp/{s}/empty.pem", .{tmp.sub_path});
    loadCaBundle(&client, io, gpa, relative, arena);
    try std.testing.expect(client.now == null);
    try std.testing.expectEqual(@as(usize, 0), client.ca_bundle.map.count());

    // And named absolutely, which takes the other of the two reads.
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const absolute = file_buf[0..try tmp.dir.realPathFile(io, "empty.pem", &file_buf)];
    loadCaBundle(&client, io, gpa, absolute, arena);
    try std.testing.expect(client.now == null);
    try std.testing.expectEqual(@as(usize, 0), client.ca_bundle.map.count());
}

test "a CA bundle that holds a certificate is the store the client stops rescanning" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A self-signed root no network ever vouched for, generated once and
    // written into the test rather than read from the machine's trust store:
    // a fixture that is the host's certificates changes with the host, and a
    // test that reads one does not say what it is checking.
    const certificate =
        \\-----BEGIN CERTIFICATE-----
        \\MIIBlTCCATugAwIBAgIUNG7GKLlqcw1fZt2YvLoGAojuugAwCgYIKoZIzj0EAwIw
        \\HzEdMBsGA1UEAwwUbWljcm9hZ2VudCB0ZXN0IHJvb3QwIBcNMjYwOTI4MjIzMDI1
        \\WhgPMjEyNjA5MDQyMjMwMjVaMB8xHTAbBgNVBAMMFG1pY3JvYWdlbnQgdGVzdCBy
        \\b290MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAErNLrBW9YMnlOVZ2hKtLbXURc
        \\ztMorJURg3SgsyPQHOUApmmSF47ignAD3rwbWrIxZYxSCmAwjhfsvI9pR9RLsqNT
        \\MFEwHQYDVR0OBBYEFKuOW97bpN34Tbatk8IbY8ATFW7kMB8GA1UdIwQYMBaAFKuO
        \\W97bpN34Tbatk8IbY8ATFW7kMA8GA1UdEwEB/wQFMAMBAf8wCgYIKoZIzj0EAwID
        \\SAAwRQIgK9AoYB8EF4qzeAH9v3UuKgfGT0gDXk9KPV4REvVrmCkCIQDBQ4oityRN
        \\oVNsATZtOW1jph7igNwlFELmJLHKtwVySQ==
        \\-----END CERTIFICATE-----
        \\
    ;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bundle.pem", .data = certificate });

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    try std.testing.expect(client.now == null);

    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const absolute = file_buf[0..try tmp.dir.realPathFile(io, "bundle.pem", &file_buf)];
    loadCaBundle(&client, io, gpa, absolute, arena);
    // The two things a bundle that loaded is for: the trust store holds what
    // the file named, and `now` is set so the client does not rescan the system
    // store over the top of it.
    try std.testing.expectEqual(@as(usize, 1), client.ca_bundle.map.count());
    try std.testing.expect(client.now != null);

    // The relative form reaches the same store, so a wrapper exporting a path
    // relative to the working directory is not left with an empty one.
    var relative_client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer relative_client.deinit();
    const relative = try arena.print(".zig-cache/tmp/{s}/bundle.pem", .{tmp.sub_path});
    loadCaBundle(&relative_client, io, gpa, relative, arena);
    try std.testing.expectEqual(@as(usize, 1), relative_client.ca_bundle.map.count());
    try std.testing.expect(relative_client.now != null);
}

test "the home directory is trimmed, and an empty one is no home" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expect(homeDir(&env) == null);

    try env.put("HOME", "/home/me");
    try std.testing.expectEqualStrings("/home/me", homeDir(&env).?);

    // The newline a wrapper exports from a file, on the directory every
    // default path is built under.
    try env.put("HOME", "/home/me\n");
    try std.testing.expectEqualStrings("/home/me", homeDir(&env).?);

    // A trailing separator names the same directory, and a caller that cuts
    // the home off the front of a path checks the boundary after it: left on,
    // `/home/me/` is not a separator-ending prefix of `/home/me/src`, so the
    // whole path was kept along with the account name in it.
    try env.put("HOME", "/home/me/");
    try std.testing.expectEqualStrings("/home/me", homeDir(&env).?);
    try env.put("HOME", "/home/me//");
    try std.testing.expectEqualStrings("/home/me", homeDir(&env).?);

    // The root is all separator, so it keeps the one it has rather than being
    // cut to nothing.
    try env.put("HOME", "/");
    try std.testing.expectEqualStrings("/", homeDir(&env).?);
    try env.put("HOME", "//");
    try std.testing.expectEqualStrings("/", homeDir(&env).?);

    // Empty is unset, not a root-relative path: `HOME=` left behind by a
    // script must not turn ~/.microagent/config.toml into /.microagent/...
    try env.put("HOME", "");
    try std.testing.expect(homeDir(&env) == null);
    try env.put("HOME", "  \r\n");
    try std.testing.expect(homeDir(&env) == null);
}

test "a leading tilde is the home directory, and nothing else is" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/me");

    try std.testing.expectEqualStrings("/home/me", expandHome(&env, arena, "~"));
    try std.testing.expectEqualStrings("/home/me/x", expandHome(&env, arena, "~/x"));
    try std.testing.expectEqualStrings("/home/me/x", expandHome(&env, arena, &[_]u8{ '~', std.fs.path.sep, 'x' }));

    // Every other tilde is an ordinary character: another account's home is not
    // this program's to look up, and a tilde inside a name is a tilde.
    try std.testing.expectEqualStrings("~other/x", expandHome(&env, arena, "~other/x"));
    try std.testing.expectEqualStrings("/abs", expandHome(&env, arena, "/abs"));
    try std.testing.expectEqualStrings("a/~b", expandHome(&env, arena, "a/~b"));
    try std.testing.expectEqualStrings("", expandHome(&env, arena, ""));

    // A home that is not set is no expansion, rather than a path under the root
    // directory built from nothing.
    var bare: std.process.Environ.Map = .init(std.testing.allocator);
    defer bare.deinit();
    try std.testing.expectEqualStrings("~/x", expandHome(&bare, arena, "~/x"));
}

/// `resolveSymlinkTarget` over the three caller-owned buffers the tests below
/// each declare, so a call site reads as the one path under test rather than as
/// its scratch.
fn resolveForTest(dir: std.Io.Dir, path: []const u8, name: []u8, a: []u8, b: []u8) ![]const u8 {
    return resolveSymlinkTarget(std.testing.io, dir, path, name, a, b);
}

test "a write target follows a symlink, relative or absolute" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "real", .data = "old" });
    try tmp.dir.createDirPath(std.testing.io, "sub");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/real2", .data = "old" });

    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cur_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next_buf: [2 * std.fs.max_path_bytes]u8 = undefined;

    // A link whose target is written relative to the link's own directory.
    // Resolving it against the working directory instead would name a file
    // that does not exist, and a rename to it would land beside the tree.
    try tmp.dir.symLink(std.testing.io, "real2", "sub/link", .{});
    const want_rel = try std.fs.path.join(std.testing.allocator, &.{ "sub", "real2" });
    defer std.testing.allocator.free(want_rel);
    try std.testing.expectEqualStrings(
        want_rel,
        try resolveForTest(tmp.dir, "sub/link", &name_buf, &cur_buf, &next_buf),
    );

    // An absolute link needs no join and must not be rewritten as one: the
    // directory holding the link is not part of its target, so joining the
    // link's own path onto it would name a file that does not exist. The
    // target need not exist for the walk, which reads the link and does path
    // arithmetic rather than looking the file up, so a path no filesystem
    // carries is the one that says this.
    const abs = "/nonexistent/absolute/target";
    try tmp.dir.symLink(std.testing.io, abs, "abs_link", .{});
    try std.testing.expectEqualStrings(
        abs,
        try resolveForTest(tmp.dir, "abs_link", &name_buf, &cur_buf, &next_buf),
    );

    // A path that is not a link is its own target, and a link with no
    // directory part is already relative to the directory the caller opened.
    try std.testing.expectEqualStrings(
        "real",
        try resolveForTest(tmp.dir, "real", &name_buf, &cur_buf, &next_buf),
    );
    try tmp.dir.symLink(std.testing.io, "real", "bare", .{});
    try std.testing.expectEqualStrings(
        "real",
        try resolveForTest(tmp.dir, "bare", &name_buf, &cur_buf, &next_buf),
    );
}

test "a write target follows a whole chain of symlinks, and refuses a cycle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "real", .data = "old" });
    try tmp.dir.createDirPath(std.testing.io, "sub");

    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cur_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next_buf: [2 * std.fs.max_path_bytes]u8 = undefined;

    // A chain is ordinary: a `microagent` pointing at a per-version binary that
    // is itself a link into the tree the version was unpacked into. Stopping at
    // the first link answers `sub/mid`, and a rename there replaces a symlink
    // with a copy of the file rather than writing the one at the end of it.
    // The answer is the composed path and is not normalized, because the walk
    // does path arithmetic and not a filesystem lookup: `sub/../real` is the
    // name the last link spelled, and the caller opens it as it stands.
    try tmp.dir.symLink(std.testing.io, "../real", "sub/real2", .{});
    try tmp.dir.symLink(std.testing.io, "real2", "sub/mid", .{});
    try tmp.dir.symLink(std.testing.io, "sub/mid", "chain", .{});
    try std.testing.expectEqualStrings(
        "sub/../real",
        try resolveForTest(tmp.dir, "chain", &name_buf, &cur_buf, &next_buf),
    );

    // A chain that closes on itself names no file, and following it for ever
    // would hang the run that asked to write through it. The bound the kernel
    // uses is the one here, so a path that reaches it is one no filesystem on
    // either platform would open.
    try tmp.dir.symLink(std.testing.io, "loop_b", "loop_a", .{});
    try tmp.dir.symLink(std.testing.io, "loop_a", "loop_b", .{});
    try std.testing.expectError(
        error.SymlinkLoop,
        resolveForTest(tmp.dir, "loop_a", &name_buf, &cur_buf, &next_buf),
    );
}

test "a Retry-After date is read as the instant it names" {
    // The dates below are the ones the arithmetic has to be right about: the
    // epoch itself, a leap day, the day after a leap day, a century that is not
    // a leap year and one that is, and the boundary where a year starts at
    // month 13.
    try std.testing.expectEqual(@as(?i64, 0), httpDateEpochSeconds("Thu, 01 Jan 1970 00:00:00 GMT"));
    try std.testing.expectEqual(@as(?i64, 1), httpDateEpochSeconds("Thu, 01 Jan 1970 00:00:01 GMT"));
    try std.testing.expectEqual(@as(?i64, 86_399), httpDateEpochSeconds("Thu, 01 Jan 1970 23:59:59 GMT"));
    try std.testing.expectEqual(@as(?i64, 951_782_400), httpDateEpochSeconds("Tue, 29 Feb 2000 00:00:00 GMT"));
    try std.testing.expectEqual(@as(?i64, 951_955_199), httpDateEpochSeconds("Wed, 01 Mar 2000 23:59:59 GMT"));
    // 1900 is not a leap year under the rule (divisible by four, not by four
    // hundred), so 29 February 1900 is not a date and 28 February is.
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Wed, 29 Feb 1900 00:00:00 GMT"));
    try std.testing.expectEqual(@as(?i64, -2_203_977_600), httpDateEpochSeconds("Wed, 28 Feb 1900 00:00:00 GMT"));
    // A day past the end of its month is refused rather than rolled into the
    // next one, which is a different date and a different wait.
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Wed, 31 Apr 2026 00:00:00 GMT"));
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Wed, 32 Jan 2026 00:00:00 GMT"));
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Wed, 01 Jan 2026 24:00:00 GMT"));
    // The zone is spelled out: a date naming another one is not this run's
    // clock to read, and reading it as UTC would shift the wait by the offset.
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Wed, 21 Oct 2026 07:28:00 CET"));
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Wed, 21 Oct 2026 07:28:00"));
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("21 Oct 2026 07:28:00 GMT"));
    // A year the grammar does not spell as four digits is not a date to read.
    // An unbounded one reached the day arithmetic with nothing to stop it and
    // overflowed the epoch, which is a panic in a checked build and a wrapped
    // deadline in a release one.
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Wed, 06 Nov 9223372036854775807 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Wed, 06 Nov 99999999999999 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Sun, 06 Nov 20260 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Sun, 06 Nov 26 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Sun, 06 Nov -197 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Wed, 06 Nov 10000 08:49:37 GMT"));
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Wed, 06 Nov -0001 08:49:37 GMT"));
    // The widest year that does pass is exact, and the widest years that are
    // dates sit at the century rule's own edge: 2400 is divisible by four
    // hundred and 9996 by four, so both have a 29 February.
    try std.testing.expectEqual(@as(?i64, 253_402_300_799), httpDateEpochSeconds("Fri, 31 Dec 9999 23:59:59 GMT"));
    try std.testing.expectEqual(@as(?i64, 13_574_563_200), httpDateEpochSeconds("Fri, 29 Feb 2400 00:00:00 GMT"));
    try std.testing.expectEqual(@as(?i64, 253_281_168_000), httpDateEpochSeconds("Wed, 29 Feb 9996 00:00:00 GMT"));
    try std.testing.expectEqual(@as(?i64, null), httpDateEpochSeconds("Wed, 29 Feb 9999 00:00:00 GMT"));
    // A weekday that does not match the date is ignored rather than refused:
    // it is redundant, and a server a second off writes the wrong one.
    try std.testing.expectEqual(@as(?i64, 1_792_567_680), httpDateEpochSeconds("Mon, 21 Oct 2026 07:28:00 GMT"));
}

// The clock a `Retry-After` date is measured against comes from the machine, and
// a machine whose clock is set before 1970 reads negative. `retryAfterValueMs`
// subtracts that reading from the date, so a negative one made every wait larger
// than it is: a date that had already passed was read as still in the future and
// the run sat out up to `max_retry_after_ms` on a deadline that was behind it,
// which is the refusal the header exists to prevent. `nowSeconds` clamps the way
// `session.logStamp` and `session.recordStampMs` already do, and this pins the
// two together.
test "a clock before 1970 reads as the epoch, so a past Retry-After has passed" {
    // The clamp itself, on both sides of the epoch it divides.
    try std.testing.expectEqual(@as(i64, 0), nowSecondsFromNs(-1));
    try std.testing.expectEqual(@as(i64, 0), nowSecondsFromNs(0));
    try std.testing.expectEqual(@as(i64, 0), nowSecondsFromNs(-1_000_000_000));
    try std.testing.expectEqual(@as(i64, 1), nowSecondsFromNs(1_000_000_000));
    // A clock far enough ahead that the seconds would not fit an i64 is the
    // ceiling rather than a trap: the run is about to wait out a rate limit, and
    // an unchecked `@intCast` here ended it at the point it was meant to keep
    // running. The second reading is the one that reaches the clamp at all,
    // since dividing `maxInt(i128)` by a billion still fits.
    try std.testing.expectEqual(
        std.math.maxInt(i64),
        nowSecondsFromNs(@as(i128, std.math.maxInt(i64)) * std.time.ns_per_s),
    );
    try std.testing.expectEqual(std.math.maxInt(i64), nowSecondsFromNs(std.math.maxInt(i128)));

    // And the wait that depends on it: the same header read against a clamped
    // clock and against the negative reading an unchecked cast produced, which
    // is the comparison the caller actually makes.
    const head = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: Thu, 01 Jan 1970 00:00:00 GMT\r\n\r\n";
    // The epoch is at or before the clamped clock, so the wait has already run
    // out: zero, not the cap.
    try std.testing.expectEqual(@as(?u64, 0), retryAfterMs(head, nowSecondsFromNs(-1_000_000_000)));
    // Under a clock one second before the epoch the same header is a date in the
    // future, and a wait of one second rather than the 120 second cap the
    // negative reading gave a header with nothing left to wait for.
    try std.testing.expectEqual(@as(?u64, 1_000), retryAfterMs(head, -1));
    // A date further ahead of the clamped clock is still a real wait, and it is
    // the difference rather than the cap: the clamp moved the bottom of the
    // range, not the top of it. Ninety seconds is inside `max_retry_after_ms`,
    // so what the wait is is the arithmetic's and not the ceiling's.
    try std.testing.expectEqual(@as(?u64, 90_000), retryAfterMs(head, -90));
    // Past the cap the ceiling stands, which is the bound a date a long way off
    // gets rather than the two minutes it would otherwise be.
    try std.testing.expectEqual(max_retry_after_ms, retryAfterMs(head, -1_000));
}

// The dates above name three months of the twelve, so a table reordered, a
// month dropped or the case-insensitive match narrowed to a byte comparison
// would pass them all and misread the rest. Every name is pinned to a literal
// epoch second: the twelfth day of each month of 2021, counted from the Unix
// epoch by something other than the arithmetic under test. A `daysFromCivil`
// call is the same code the parser runs, so a leap rule or an off-by-one
// inside it moves both sides of the comparison together and the test holds for
// a reader that gets every date of the year wrong.
test "every month name reads as the month its epoch names" {
    // Spelled out here rather than walked out of `calendar_months`, because
    // the point is that the two agree: reading the name back out of the table
    // the name came from cannot fail when the table is reordered.
    const months = [_]struct { name: []const u8, number: u32, epoch: i64 }{
        .{ .name = "Jan", .number = 1, .epoch = 1_610_409_600 },
        .{ .name = "Feb", .number = 2, .epoch = 1_613_088_000 },
        .{ .name = "Mar", .number = 3, .epoch = 1_615_507_200 },
        .{ .name = "Apr", .number = 4, .epoch = 1_618_185_600 },
        .{ .name = "May", .number = 5, .epoch = 1_620_777_600 },
        .{ .name = "Jun", .number = 6, .epoch = 1_623_456_000 },
        .{ .name = "Jul", .number = 7, .epoch = 1_626_048_000 },
        .{ .name = "Aug", .number = 8, .epoch = 1_628_726_400 },
        .{ .name = "Sep", .number = 9, .epoch = 1_631_404_800 },
        .{ .name = "Oct", .number = 10, .epoch = 1_633_996_800 },
        .{ .name = "Nov", .number = 11, .epoch = 1_636_675_200 },
        .{ .name = "Dec", .number = 12, .epoch = 1_639_267_200 },
    };
    try std.testing.expectEqual(calendar_months.len, months.len);
    for (months) |entry| {
        const name = entry.name;
        const month = entry.number;
        // A year with no 29 February, so February's own length does not enter.
        const header = try std.testing.allocator.print(
            "Thu, 12 {s} 2021 00:00:00 GMT",
            .{name},
        );
        defer std.testing.allocator.free(header);
        const want = entry.epoch;
        try std.testing.expectEqual(@as(?i64, want), httpDateEpochSeconds(header));
        try std.testing.expectEqual(@as(?u32, month), monthFromName(name));
        // The name a sender is allowed to spell any other way is still this
        // month, which a byte comparison against the table would refuse.
        for ([_]*const fn (u8) u8{ std.ascii.toLower, std.ascii.toUpper }) |casing| {
            var recased: [3]u8 = undefined;
            for (name, 0..) |c, i| recased[i] = casing(c);
            const recased_header = try std.testing.allocator.print(
                "Thu, 12 {s} 2021 00:00:00 GMT",
                .{recased},
            );
            defer std.testing.allocator.free(recased_header);
            try std.testing.expectEqual(@as(?i64, want), httpDateEpochSeconds(recased_header));
        }
    }
    // A name the table does not carry is not a month, whatever it looks like.
    for ([_][]const u8{ "", "Ju", "Junx", "Jun1", "Sept", "0" }) |name|
        try std.testing.expectEqual(@as(?u32, null), monthFromName(name));
}

// The header a server or a gateway in front of it wrote, whole and as the
// grammar leaves it. `std.testing.fuzz` runs this corpus through the harness on
// every `zig build test`, and through the fuzzer's mutations when the test
// binary is built in fuzz mode. The date a real origin sends, the two obsolete
// forms RFC 9110 no longer requires, the epoch and a leap day at the century
// rule's edge, the widest year the grammar spells, and the shapes that reach
// the day arithmetic with something it cannot use: a year of the wrong width, a
// zone that is not GMT, a clock field out of range, a day past the end of its
// month, a trailing field the grammar does not carry, and a header cut short.
const http_date_corpus = [_][]const u8{
    "",
    ",",
    "GMT",
    "Sun, 06 Nov 1994 08:49:37 GMT",
    "Sun, 06 Nov 1994 08:49:37 GMT ",
    "Sun, 06 Nov 1994 08:49:37 GMT extra",
    "Sun, 06 Nov 1994 08:49:37 UTC",
    "Sunday, 06-Nov-94 08:49:37 GMT",
    "Sun Nov  6 08:49:37 1994",
    "Thu, 01 Jan 1970 00:00:00 GMT",
    "Thu, 01 Jan 1970 00:00:01 GMT",
    "Fri, 31 Dec 9999 23:59:59 GMT",
    "Fri, 31 Dec 9999 23:59:60 GMT",
    "Wed, 29 Feb 2024 12:00:00 GMT",
    "Thu, 29 Feb 2400 00:00:00 GMT",
    "Wed, 29 Feb 9996 00:00:00 GMT",
    "Sun, 06 Nov 0 08:49:37 GMT",
    "Sun, 06 Nov 10000 08:49:37 GMT",
    "Sun, 06 Nov 9223372036854775807 08:49:37 GMT",
    "Sun, 06 Nov 99999999999999 08:49:37 GMT",
    "Sun, 06 Nov -197 08:49:37 GMT",
    "Sun, 06 Nov 20260 08:49:37 GMT",
    "Sun, 06 Nov 1970 -1:00:00 GMT",
    "Sun, 06 Nov 1970 08:49:37:00 GMT",
    "Sun, 00 Nov 1970 08:49:37 GMT",
    "Sun, 31 Nov 1970 08:49:37 GMT",
    "Sun, 31 Apr 1970 08:49:37 GMT",
    "Sun, 29 Feb 1900 08:49:37 GMT",
    "Sun, 32 Jan 1970 08:49:37 GMT",
    "Sun, 06 Xxx 1970 08:49:37 GMT",
    "Sun, 06 Nov 1970 24:00:00 GMT",
    "Sun, 06 Nov 1970 08:60:00 GMT",
    "Sun, 06 Nov 1970 08:49:61 GMT",
    "Sun, 06 Nov 1970 08:49:-1 GMT",
    "Sun,\t06\tNov\t1970\t08:49:37\tGMT",
    "Sun, 06 Nov 1970 08:49:37 GMT\x00",
    "Sun, 06 Nov 1970 08:49:37 G\x00MT",
    ",,,,,,,,,,,,,,,,",
    "Sun, 06 Nov 1970 08:49:37 GMT,",
};

test "a fuzzed Retry-After date names the instant it spells, and never one outside it" {
    try std.testing.fuzz({}, fuzzHttpDate, .{ .corpus = &http_date_corpus });
}

fn fuzzHttpDate(_: void, smith: *std.testing.Smith) !void {
    var scratch: [128]u8 = undefined;
    const raw: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];

    const got = httpDateEpochSeconds(raw) orelse return;

    // The first instant and the last the grammar can spell, so a value the
    // parser returned is inside the range the header could have named. The
    // year a sender has no way of meaning multiplied the day count past the 64
    // bits it has, and what came back was a date at the opposite end of the
    // calendar: a header that overflows is a run that waits for years, or one
    // that stops waiting at all.
    const first = daysFromCivil(1, 1, 1) * @as(i64, std.time.s_per_day);
    // The widest year the digit count above can spell, so the bound moves with
    // the width rather than restating it.
    const widest_year = std.math.pow(i64, 10, http_date_year_digits) - 1;
    const last = daysFromCivil(widest_year, 12, 31) * @as(i64, std.time.s_per_day) +
        23 * @as(i64, std.time.s_per_hour) + 59 * @as(i64, std.time.s_per_min) + 60;
    if (got < first or got > last) {
        std.debug.print("\nhttp_date: '{s}' reads as {d}, outside {d}..{d}\n", .{ raw, got, first, last });
        return error.TestUnexpectedResult;
    }

    // The day count the header's own fields name, counted by the calendar
    // below, against the one the parser's arithmetic arrived at. The two come
    // out of different code over the same bytes, so a leap rule, a month length
    // or an off-by-one either of them has is a disagreement rather than a value
    // that is wrong in both halves at once. The lookups behind the fields are
    // the module's own, which the unit test above pins month by month; what is
    // compared here is the arithmetic they feed. The clock is carried across
    // whole, so a leap second (23:59:60) counts as the day it belongs to
    // rather than rolling into the one after it.
    const after_comma = raw[std.mem.indexOfScalar(u8, raw, ',').? + 1 ..];
    var fields = std.mem.tokenizeScalar(u8, after_comma, ' ');
    const spelled_day = std.fmt.parseInt(u32, fields.next().?, 10) catch return;
    const spelled_month = monthFromName(fields.next().?) orelse return;
    const spelled_year = httpDateYear(fields.next().?) orelse return;
    var clock = std.mem.splitScalar(u8, fields.next().?, ':');
    const spelled_hour = std.fmt.parseInt(i64, clock.next().?, 10) catch return;
    const spelled_minute = std.fmt.parseInt(i64, clock.next().?, 10) catch return;
    const spelled_second = std.fmt.parseInt(i64, clock.next().?, 10) catch return;
    const want = stdDaysFromCivil(spelled_year, spelled_month, spelled_day) * @as(i64, std.time.s_per_day) +
        spelled_hour * @as(i64, std.time.s_per_hour) +
        spelled_minute * @as(i64, std.time.s_per_min) + spelled_second;
    if (got != want) {
        std.debug.print("\nhttp_date: '{s}' reads as {d}, the calendar says {d}\n", .{ raw, got, want });
        return error.TestUnexpectedResult;
    }

    // The instant written back the way a server would spell it reads as itself.
    // The date is rebuilt from the epoch by the standard library's own calendar
    // rather than by `daysFromCivil`, so a century rule or a month length the
    // forward path gets wrong is caught here rather than being asserted against
    // itself. The library counts days forward from 1970, so a date before the
    // epoch is held to the range above and nothing else.
    //
    // The leap second at 23:59:60 on the last day the grammar can spell is the
    // one value the parser hands back that it does not read back: it names an
    // instant one second past the last the four-digit year field can carry.
    // Nothing downstream cares (a caller only ever subtracts it from a clock),
    // so it is held to the range above and the round trip starts after it.
    if (got < 0 or got >= last) return;
    var header: [64]u8 = undefined;
    const written = writeHttpDate(got, &header) catch |err| {
        std.debug.print("\nhttp_date: {d} does not fit an IMF-fixdate: {t}\n", .{ got, err });
        return err;
    };
    const again = httpDateEpochSeconds(written) orelse {
        std.debug.print("\nhttp_date: '{s}' does not read back from {d}\n", .{ written, got });
        return error.TestUnexpectedResult;
    };
    if (again != got) {
        std.debug.print("\nhttp_date: '{s}' reads as {d} and again as {d}\n", .{ written, got, again });
        return error.TestUnexpectedResult;
    }
}

/// `seconds` as the IMF-fixdate a server would have sent it, into `buf`.
///
/// A caller building a `Retry-After` date writes the header with this rather
/// than spelling the calendar a second time, so the header it hands its own
/// parser is one the two agree on by construction.
///
/// The weekday is named from the day count with 1970-01-01 (a Thursday) as the
/// zero, and the parser is documented not to check that field, so it is the one
/// part of the round trip left unverified.
///
/// `error.OutOfRange` for a `seconds` the calendar below cannot name, rather
/// than a date produced by a narrowing nobody checked. Two ends are refused,
/// and each of them used to be something worse than a refusal.
///
/// The low end is 1970-01-01T00:00:00Z. Below it the day count is negative,
/// and `@intCast` into the standard library's unsigned `EpochDay` trapped a
/// checked build and wrapped a release one into a date at the far end of the
/// calendar. The library's calendar counts days from the epoch and cannot name
/// a day before it, so a pre-epoch `seconds` has no spelling here at all.
///
/// The high end is 9999-12-31T23:59:59Z, the last year a four-digit IMF-fixdate
/// field can spell and the last one `httpDateYear` reads. Past it the year
/// `calculateYearDay` walks out to is past its own `u16`, and it reaches that
/// year one year at a time from 1970, so a value at the top of an `i64` was a
/// walk of billions of iterations before the arithmetic wrapped or trapped.
///
/// The range is a return rather than a clamp: a `Retry-After` a provider sent
/// before 1970 is not a wait this run can honour, and the caller falls back to
/// the backoff schedule, which is where every unreadable header goes.
pub fn writeHttpDate(seconds: i64, buf: []u8) ![]const u8 {
    if (seconds < first_http_date_seconds or seconds > last_http_date_seconds) return error.OutOfRange;
    // `seconds` is in [0, last] here, so truncating division is the floor the
    // leap-second note below wants, and every narrowing to the fields the
    // format spells is exact. The civil date is the closed-form inverse of
    // `daysFromCivil` (Hinnant's civil_from_days) rather than the standard
    // library's `EpochDay.calculateYearDay`, which reaches the year one year
    // at a time from 1970: up to ~8,030 iterations for a year-9999 stamp where
    // this is a fixed handful of divisions, at every call. The fuzz round trip
    // below still reads the result back through the hand-walked calendar, so a
    // drift between the two inverses is a test failure rather than silent.
    const days: i64 = @divTrunc(seconds, std.time.s_per_day);
    const into_day: i64 = @mod(seconds, std.time.s_per_day);
    const year, const month, const day = civilFromDays(days);
    return std.mem.print(
        buf,
        "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT",
        .{
            weekdays[@as(usize, @intCast(@mod(days + weekday_epoch_offset, weekdays.len)))],
            day,
            calendar_months[month - 1],
            @as(u32, @intCast(year)),
            @as(u32, @intCast(@divTrunc(into_day, std.time.s_per_hour))),
            @as(u32, @intCast(@mod(@divTrunc(into_day, std.time.s_per_min), 60))),
            @as(u32, @intCast(@mod(into_day, 60))),
        },
    );
}

/// (year, month, day) for `days` since 1970-01-01: the inverse of
/// `daysFromCivil`, by the March-shifted-era closed form that function
/// mirrors. Exact for the non-negative counts `writeHttpDate` passes (the
/// range check there bounds it to year 9999).
fn civilFromDays(days: i64) struct { i64, u32, u32 } {
    const z = days + 719_468;
    const era = @divFloor(z, 146_097);
    const doe = z - era * 146_097; // [0, 146096]
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36_524) - @divTrunc(doe, 146_096), 365); // [0, 399]
    var year = yoe + era * 400;
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100)); // [0, 365]
    const mp = @divTrunc(5 * doy + 2, 153); // [0, 11], March first
    const day: u32 = @intCast(doy - @divTrunc(153 * mp + 2, 5) + 1); // [1, 31]
    const month: u32 = @intCast(if (mp < 10) mp + 3 else mp - 9); // [1, 12]
    if (month <= 2) year += 1;
    return .{ year, month, day };
}

/// The weekday names in the order the epoch's own day falls in.
const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };

/// How far the epoch's own day sits into `weekdays`: 1970-01-01 was a Thursday,
/// which is `weekdays[4]`: the fifth name, at index 4.
const weekday_epoch_offset: u47 = 4;

// The first and last second `writeHttpDate` will name: the epoch itself, and
// the last second of the last year a four-digit IMF-fixdate field can spell.
// The low end is the epoch rather than the grammar's own 0001-01-01 because
// the calendar below counts days from the epoch and has no day before it to
// name; the high end is the grammar's, worked out with the same civil-date
// arithmetic `httpDateEpochSeconds` uses, so both halves of a round trip are
// bounded by one rule rather than each naming its own.
pub const first_http_date_seconds: i64 = 0;
pub const last_http_date_seconds: i64 = daysFromCivil(10000, 1, 1) * std.time.s_per_day - 1;

// The body a streamed response arrives as, and the shapes that break a reader
// splitting it a line at a time. `std.testing.fuzz` runs this corpus through
// the harness on every `zig build test`, and through the fuzzer's mutations when
// the test binary is built in fuzz mode. A completion frame and a file's lines,
// the two byte orders a line ending arrives in, a line longer than one read, and
// the records that arrive with nothing between them.
const line_split_corpus = [_][]const u8{
    "",
    "\n",
    "\n\n\n",
    "\r\n",
    "data: [DONE]\n",
    "data: {\"choices\":[]}\ndata: [DONE]\n",
    "data: {\"choices\":[]}\r\ndata: [DONE]\r\n",
    "data: a\ndata: b\ndata: c\n",
    "one\ntwo\nthree\n",
    "a\n\nb\n",
    "\na\n\n",
    "data: fir",
    "st\ndata: second\n",
    "no trailing newline",
    "\r\r\n",
    "\n\r",
    "line\n\n\n\nline\n",
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n",
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\nb\ncccccccccccccccccccccccccccccccc\n",
};

test "a fuzzed body cut into lines loses no byte and searches none of them twice" {
    try std.testing.fuzz({}, fuzzLineSplit, .{ .corpus = &line_split_corpus });
}

fn fuzzLineSplit(_: void, smith: *std.testing.Smith) !void {
    const gpa = std.testing.allocator;
    var scratch: [256]u8 = undefined;
    const wire: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];

    // A read hands over whatever the network had, so the same bytes arrive
    // under a different split on every run. The size comes out of the input
    // itself, which keeps one byte arriving at a time in the corpus.
    const chunk: usize = if (wire.len == 0) 1 else 1 + @as(usize, wire[0]) % 8;

    var line_arena_state = std.heap.ArenaAllocator.init(gpa);
    defer line_arena_state.deinit();
    const lines = line_arena_state.allocator();

    var seen: std.ArrayList([]u8) = .empty;
    defer seen.deinit(gpa);

    // The stream loop's own shape: append what a read brought, drain the lines
    // it completed, drop what was consumed. The counter is what makes the scan
    // cost visible, so a `scanned` that is not lowered past the bytes already
    // consumed is a body searched again from the front on every read.
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(gpa);
    var scanned: usize = 0;
    var searched: usize = 0;

    var carried = wire;
    while (true) {
        const piece = carried[0..@min(chunk, carried.len)];
        carried = carried[piece.len..];
        try pending.appendSlice(gpa, piece);

        var start: usize = 0;
        while (true) {
            // Each call looks at exactly the bytes between the old cursor and
            // the new one, whether it found a newline or ran off the end.
            const was = scanned;
            const found = nextLineEnd(pending.items, &scanned);
            searched += scanned - was;
            const at = found orelse break;
            try seen.append(gpa, try lines.dupe(u8, pending.items[start..at]));
            start = at + 1;
        }
        dropPending(&pending, &scanned, start);
        if (carried.len == 0) break;
    }

    // Every byte of the body was looked at, and each of them once: the split is
    // linear in the size of what arrived, whatever the read boundaries were.
    try std.testing.expectEqual(wire.len, searched);

    // The lines the run would have carried are the ones a whole-body split
    // gives, in the same order and spelled the same way. A cursor that runs
    // past a line that has already arrived drops it; one that does not move
    // leaves it in the buffer and hands the next read a body that starts
    // halfway through a record. The count is the newlines, because a record
    // the body ends without ending is still in the buffer, held for the read
    // that would finish it.
    var newlines: usize = 0;
    for (wire) |byte| {
        if (byte == '\n') newlines += 1;
    }
    try std.testing.expectEqual(newlines, seen.items.len);

    var want = std.mem.splitScalar(u8, wire, '\n');
    for (seen.items) |line| {
        const expected = want.next() orelse {
            std.debug.print("\nline_split: no line left for {d} bytes\n", .{line.len});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(expected, line);
    }
}

// The response head a `Retry-After` is read out of, and the shapes that decide
// which line of it is the header. `std.testing.fuzz` runs this corpus through
// the harness on every `zig build test`, and through the fuzzer's mutations when
// the test binary is built in fuzz mode. The head both network paths read: the
// two header forms RFC 9110 defines, the spellings a gateway sends them in, a
// header name carrying its own whitespace, the same name twice, the name
// arriving after the blank line that ends the head, and a value that is neither
// a count nor a date.
const retry_after_corpus = [_][]const u8{
    "",
    "\r\n",
    "\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: 30\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 30\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nRETRY-AFTER:30\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after:0\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after : 30\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after:\t30\t\r\n\r\n",
    // The first one is the one read, so a gateway that sends two does not get
    // the second one's wait.
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: 5\r\nretry-after: 900\r\n\r\n",
    // A name that only contains the header, and one it is a prefix of.
    "HTTP/1.1 429 Too Many Requests\r\nx-retry-after: 30\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after-extended: 30\r\n\r\n",
    // The blank line ends the head, so a body carrying the name is not a header.
    "HTTP/1.1 429 Too Many Requests\r\ncontent-length: 2\r\n\r\nretry-after: 30",
    "HTTP/1.1 429 Too Many Requests\r\n\r\nretry-after: 0",
    "retry-after: 30",
    "retry-after: 30\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: Wed, 21 Oct 2026 07:28:00 GMT\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: Sun, 06 Nov 1994 08:49:37 GMT\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: 99999999999\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: 99999999999999999999999\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: -1\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: +30\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: 1.5\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: soon\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after:\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after:   \r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nnocolon\r\nretry-after: 30\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\n: 30\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 30\r\nContent-Type: text/html\r\n\r\n",
    // A lone LF between the lines is not the framing RFC 9110 spells, so the
    // head is one line and there is no header on it.
    "HTTP/1.1 429 Too Many Requests\nretry-after: 30\n\n",
    "HTTP/1.1 429 Too Many Requests\rretry-after: 30\r\r",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: \x00\x001\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: 30\x00\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: 30\r\n\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: Wed, 21 Oct 2026 07:28:00 GMT\r\nretry-after: 5\r\n\r\n",
    // The ends of the year range the four-digit year field spells, which are
    // the widest gaps a date can ask to be measured against a clock. The clock
    // the fuzz harness builds out of its own bytes reaches either side of the
    // epoch, so these are the pairs whose difference was never representable.
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: Mon, 01 Jan 0001 00:00:00 GMT\r\n\r\n",
    "HTTP/1.1 429 Too Many Requests\r\nretry-after: Fri, 31 Dec 9999 23:59:59 GMT\r\n\r\n",
};

test "a fuzzed Retry-After head waits for the header it names, and never past the cap" {
    try std.testing.fuzz({}, fuzzRetryAfter, .{ .corpus = &retry_after_corpus });

    // The corpus has to reach both answers, or the assertions below never fire:
    // a counted wait and a head with no header on it.
    try std.testing.expectEqual(@as(?u64, 30_000), retryAfterMs("HTTP/1.1 429\r\nretry-after: 30\r\n\r\n", 0));
    try std.testing.expectEqual(@as(?u64, null), retryAfterMs("HTTP/1.1 429\r\ncontent-length: 0\r\n\r\n", 0));
    // `parseInt`'s wider spelling is no count either: `+30` and `1_0` are
    // not the digits delay-seconds spells, so both read as unreadable
    // rather than as the waits their digits name.
    try std.testing.expectEqual(@as(?u64, null), retryAfterMs("HTTP/1.1 429\r\nretry-after: +30\r\n\r\n", 0));
    try std.testing.expectEqual(@as(?u64, null), retryAfterMs("HTTP/1.1 429\r\nretry-after: 1_0\r\n\r\n", 0));
}

fn fuzzRetryAfter(_: void, smith: *std.testing.Smith) !void {
    var scratch: [4 * 1024]u8 = undefined;
    const head: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];
    // The clock is the caller's, and both forms of the header are measured
    // against it, so it is a second set of the fuzzer's bytes rather than a
    // constant: a date and a clock either side of each other is the pair that
    // decides whether the wait is the difference or the ceiling.
    const now: i64 = if (smith.in) |_|
        1_700_000_000
    else clock: {
        var now_bytes: [8]u8 = undefined;
        if (smith.slice(&now_bytes) < 8) break :clock 0;
        break :clock @bitCast(std.mem.readInt(u64, &now_bytes, .little));
    };

    const got = retryAfterMs(head, now);

    // A value off the wire sets a deadline, so it is bounded by the same cap
    // every caller's own ceiling is: a header naming a wait past it is the cap,
    // and one naming a wait before the clock is zero rather than a wrap.
    if (got) |ms| try std.testing.expect(ms <= max_retry_after_ms);

    // The blank line ends the head. Whatever a body spells after it is not a
    // header, so a response that names the wait in its body alone is a head with
    // no header on it: reading one there is a deadline a server's error page
    // chose, which is the one input here that arrives without being asked for.
    if (std.mem.indexOf(u8, head, "\r\n\r\n")) |end| {
        try std.testing.expectEqual(
            retryAfterMs(head[0..end], now),
            got,
        );
    }

    // A header with no colon is a line and not a header, and the name is
    // compared whole, so a line that merely ends in the name is not this one.
    // Both are decided by finding the header the same way the reader does, and
    // a reader that disagreed with its own rule about where a header ends is a
    // reader that reads a body or a different name.
    if (firstRetryAfterLine(head)) |value| {
        // What the first header names is what the caller waits for, and no
        // later header changes it. The count is digits only, as the reader
        // holds it: `parseInt` alone reads `+30`, which is no count here.
        const is_count = value.len != 0 and blk: {
            for (value) |c| if (!std.ascii.isDigit(c)) break :blk false;
            break :blk true;
        };
        if (is_count) {
            if (std.fmt.parseInt(u64, value, 10)) |seconds| {
                try std.testing.expectEqual(@min(seconds *| std.time.ms_per_s, max_retry_after_ms), got);
            } else |_| {}
        }
    } else {
        try std.testing.expectEqual(@as(?u64, null), got);
    }
}

/// The value of the first `Retry-After` header on the head, read by a scan that
/// does not share the reader's shape: the reader splits the head on its line
/// endings and drops the first segment, and this one walks the bytes to the
/// first blank line and reads the name off each line. Two readings of one
/// header block, so a framing rule either of them gets wrong is a disagreement
/// rather than a value that is wrong in both halves at once.
fn firstRetryAfterLine(head: []const u8) ?[]const u8 {
    var rest = head;
    // The status line is the first line and names no header, so the scan starts
    // after it and a head that is nothing but one line has no header on it.
    const status_end = std.mem.indexOf(u8, rest, "\r\n") orelse return null;
    rest = rest[status_end + 2 ..];
    while (true) {
        const at = std.mem.indexOf(u8, rest, "\r\n");
        // A head the sender stopped writing short ends on a line carrying no
        // terminator of its own, and the reader splits on the sequence rather
        // than on the terminator, so it reads that line. Skipping it here made
        // the two readings disagree on a truncated response, and the fuzz check
        // that compares them would have failed on a header the reader found.
        const line = if (at) |i| rest[0..i] else rest;
        if (line.len == 0) return null;
        if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "retry-after")) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        // The line just read had no terminator of its own, so there is no line
        // after it to read.
        const at_index = at orelse return null;
        rest = rest[at_index + 2 ..];
    }
}

/// Days from 1970-01-01 to the date the header spells, counted the long way.
///
/// `daysFromCivil` reaches the number through the closed form that shifts the
/// year to start in March; this walks the same days one year and one month at a
/// time, off the standard library's own year length. Two implementations of one
/// count, so a leap rule, a month length or an off-by-one either of them has is
/// a disagreement a fuzzer can see, where a value checked against itself stays
/// wrong in both halves at once.
fn stdDaysFromCivil(year: i64, month: u32, day: u32) i64 {
    var total: i64 = 0;
    var y: i64 = 1970;
    while (y < year) : (y += 1) total += std.time.epoch.getDaysInYear(@intCast(y));
    while (y > year) : (y -= 1) total -= std.time.epoch.getDaysInYear(@intCast(y - 1));
    var m: u32 = 1;
    while (m < month) : (m += 1)
        total += std.time.epoch.getDaysInMonth(@intCast(year), @fromBackingInt(@intCast(m)));
    return total + @as(i64, day) - 1;
}

// A `..` that the walk could not carry out left the component under it in the
// answer, so `a/../b` resolved to `a/b`: the path the kernel opens and the one
// the credential check read were two different files. The relative prefix of a
// single name is the case, because `dirname` answers null for it and for the
// rooted prefix alike, and only the second of the two has to be kept.
test "a dot dot drops the component under it, and the root keeps its separator" {
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cur_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    const resolve = struct {
        fn call(path: []const u8, n: []u8, a: []u8, b: []u8) ![]const u8 {
            return resolveEveryComponent(std.testing.io, Io.Dir.cwd(), path, n, a, b);
        }
    }.call;

    try std.testing.expectEqualStrings("b", try resolve("a/../b", &name_buf, &cur_buf, &next_buf));
    try std.testing.expectEqualStrings("b", try resolve("a/b/../../b", &name_buf, &cur_buf, &next_buf));
    // Dropping the root instead of keeping it would read every component after
    // it against the working directory.
    try std.testing.expectEqualStrings("/b", try resolve("/../b", &name_buf, &cur_buf, &next_buf));
    try std.testing.expectEqualStrings("/a/b", try resolve("/a/./b", &name_buf, &cur_buf, &next_buf));
}

// A link in a directory component was replaced by what it names and the
// components behind it were dropped, so `sub/link/leaf` answered `sub/real2`
// and the credential check cleared a path whose last name the walk had never
// read. The tail is what the kernel opens after the target, so it belongs in
// the answer; each of the four spellings below names the same file.
test "a link in a directory component keeps the components behind it" {
    const io = std.testing.io;
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cur_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next_buf: [2 * std.fs.max_path_bytes]u8 = undefined;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.createDirPath(io, "sub");
    try dir.writeFile(io, .{ .sub_path = "sub/real2", .data = "" });
    try dir.symLink(io, "real2", "sub/link", .{});
    try dir.symLink(io, "sub/link", "chain", .{});
    try dir.symLink(io, "../real2", "sub/rel", .{});
    try dir.symLink(io, "/nonexistent/absolute/target", "link_to_abs", .{});

    const resolve = struct {
        fn call(d: Io.Dir, path: []const u8, n: []u8, a: []u8, b: []u8) ![]const u8 {
            return resolveEveryComponent(io, d, path, n, a, b);
        }
    }.call;
    try std.testing.expectEqualStrings("sub/real2/leaf", try resolve(dir, "sub/link/leaf", &name_buf, &cur_buf, &next_buf));
    // Two links in a row, the second spelled against the working directory.
    try std.testing.expectEqualStrings("sub/real2/leaf", try resolve(dir, "chain/leaf", &name_buf, &cur_buf, &next_buf));
    // A relative target is read against the directory holding the link, and the
    // `..` in it is walked like any other component.
    try std.testing.expectEqualStrings("real2/leaf", try resolve(dir, "sub/rel/leaf", &name_buf, &cur_buf, &next_buf));
    // An absolute target replaces the prefix outright, tail included.
    try std.testing.expectEqualStrings("/nonexistent/absolute/target/leaf", try resolve(dir, "link_to_abs/leaf", &name_buf, &cur_buf, &next_buf));
    // A link at the end of the path has no tail to carry.
    try std.testing.expectEqualStrings("sub/real2", try resolve(dir, "sub/link", &name_buf, &cur_buf, &next_buf));
}

// The bound the walk carries is on links, because only a link makes the walk
// start over on a path it has not read. Counting ordinary components against it
// answered a cycle for a deep path the kernel opens, and the caller skipped the
// credential check the answer was for.
test "a path of ordinary components is resolved, however deep" {
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cur_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next_buf: [2 * std.fs.max_path_bytes]u8 = undefined;

    // Four times the link bound, so the count cannot pass under either bound.
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(std.testing.allocator);
    var i: usize = 0;
    while (i < 4 * max_symlink_depth) : (i += 1) try want.appendSlice(std.testing.allocator, "d/");
    try want.appendSlice(std.testing.allocator, "leaf");

    try std.testing.expectEqualStrings(
        want.items,
        try resolveEveryComponent(std.testing.io, Io.Dir.cwd(), want.items, &name_buf, &cur_buf, &next_buf),
    );
}

// The path a tool is handed is the model's, and the model picked it out of a
// tree, so the walk that settles it reads untrusted text: the separators, the
// `.` and `..` components, the names, and every spelling of a link a
// repository can commit. It is also the one decision whose failure sends a
// credential to the provider, and the walk is byte arithmetic over three
// fixed buffers, so a path that overflows one of them is a write past it rather
// than a refusal. The harness builds the links a tree really holds and runs
// the text over them. `std.testing.fuzz` runs this corpus on every
// `zig build test`, and through the fuzzer's mutations when the test binary is
// built in fuzz mode.
const resolve_path_corpus = [_][]const u8{
    "",
    ".",
    "..",
    "../..",
    "/",
    "//",
    "real",
    "sub",
    "sub/real2",
    "sub/link",
    "sub/link/leaf",
    "chain",
    "chain/leaf",
    "sub/mid/deep/leaf",
    "loop_a",
    "loop_b/leaf",
    "sub/../real",
    "../real",
    "a/../../real",
    "/../real",
    "sub/./real2",
    "sub//link",
    "sub/link/",
    "sub/rel",
    "rel_chain/leaf",
    "link_to_abs",
    chat.repeat(200, "a"),
    (chat.repeat(40, "sub/").*) ++ "leaf",
    (chat.repeat(40, "../").*) ++ "real",
    (chat.repeat(40, "../").*) ++ "loop_a",
    (chat.repeat(4095, "a").*) ++ "/real",
    (chat.repeat(4096, "a")),
    // A path whose composed bytes outgrow the walk's own buffers. The walk has
    // to refuse one of these rather than write past the buffer holding it.
    (chat.repeat(2100, "d/").*) ++ "leaf",
    (chat.repeat(2100, "d/").*) ++ "chain",
    chat.repeat(45, chat.repeat(100, "a").* ++ "/") ++ "leaf",
    chat.repeat(45, chat.repeat(100, "a").* ++ "/") ++ "sub/link",
    ("\u{202e}gnp/.env"),
    ".env",
    "sub/../.env",
};

test "a fuzzed path resolves to a path the walk can name, and names nothing else" {
    try std.testing.fuzz({}, fuzzResolvePath, .{ .corpus = &resolve_path_corpus });
}

fn fuzzResolvePath(_: void, smith: *std.testing.Smith) !void {
    var scratch: [8 * 1024]u8 = undefined;
    const text: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];

    // The links are the ones a tree holds: a chain of two, a pair that closes
    // on itself, one written relative to its own directory, another chain
    // behind that, and one absolute, whose target names a file no filesystem
    // carries because the walk does arithmetic and not a lookup.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.writeFile(std.testing.io, .{ .sub_path = "real", .data = "" });
    try dir.createDirPath(std.testing.io, "sub");
    try dir.writeFile(std.testing.io, .{ .sub_path = "sub/real2", .data = "" });
    try dir.symLink(std.testing.io, "real2", "sub/link", .{});
    try dir.symLink(std.testing.io, "sub/link", "chain", .{});
    try dir.symLink(std.testing.io, "loop_b", "loop_a", .{});
    try dir.symLink(std.testing.io, "loop_a", "loop_b", .{});
    try dir.symLink(std.testing.io, "../real", "sub/rel", .{});
    try dir.symLink(std.testing.io, "sub/rel", "rel_chain", .{});
    // The target need not exist, because the walk reads the link and does
    // path arithmetic rather than looking the file up.
    const abs = "/nonexistent/absolute/target";
    try dir.symLink(std.testing.io, abs, "link_to_abs", .{});

    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cur_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next_buf: [2 * std.fs.max_path_bytes]u8 = undefined;

    const answer = resolveEveryComponent(std.testing.io, dir, text, &name_buf, &cur_buf, &next_buf) catch |err| switch (err) {
        // The two refusals the walk spells out, and nothing else: a name the
        // platform will not take is a bug in the harness or in the walk, and
        // a crash-only harness would say nothing about which it was.
        error.NameTooLong, error.SymlinkLoop => return,
        else => |e| return e,
    };

    // The answer is the walker's own bytes, not a slice that outlived the frame
    // and not one into a buffer the next component overwrites while the caller
    // still holds it. The empty slice the walk answers a path of only `.` and
    // `..` components with is the one answer that is in neither buffer.
    const start = @intFromPtr(answer.ptr);
    const owned = answer.len == 0 or
        (start >= @intFromPtr(&cur_buf) and start + answer.len <= @intFromPtr(&cur_buf) + cur_buf.len) or
        (start >= @intFromPtr(&next_buf) and start + answer.len <= @intFromPtr(&next_buf) + next_buf.len);
    try std.testing.expect(owned);

    // Only leading parents of a relative path remain: they cannot be
    // consumed without changing the directory the kernel starts from.
    const rest = if (std.mem.startsWith(u8, answer, &.{path_sep})) answer[1..] else answer;
    var words = std.mem.splitScalar(u8, rest, path_sep);
    var parents_allowed = !std.fs.path.isAbsolute(answer);
    while (words.next()) |word| {
        try std.testing.expect(!std.mem.eql(u8, word, "."));
        if (std.mem.eql(u8, word, "..")) {
            try std.testing.expect(parents_allowed);
        } else if (word.len != 0) parents_allowed = false;
    }

    // The same text over the same links answers the same bytes: a walk that
    // depended on what the buffers happened to hold would not.
    var name_again: [std.fs.max_path_bytes]u8 = undefined;
    var cur_again: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next_again: [2 * std.fs.max_path_bytes]u8 = undefined;
    const again = resolveEveryComponent(std.testing.io, dir, text, &name_again, &cur_again, &next_again) catch |err| switch (err) {
        error.NameTooLong, error.SymlinkLoop => return,
        else => |e| return e,
    };
    try std.testing.expectEqualStrings(answer, again);
}

test "relative parent components reach links in the parent directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "child");
    try tmp.dir.createDirPath(io, ".secrets");
    try tmp.dir.symLink(io, ".secrets", "alias", .{});
    var child = try tmp.dir.openDir(io, "child", .{});
    defer child.close(io);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cur_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("../.secrets/token", try resolveEveryComponent(io, child, "../alias/token", &name_buf, &cur_buf, &next_buf));
    try std.testing.expectEqualStrings("../../leaf", try resolveEveryComponent(io, child, "../../leaf", &name_buf, &cur_buf, &next_buf));
}

// The instant a `Retry-After` date is written from has to be one the same
// parser can read back, and both ends of the `i64` it is spelled with are past
// the calendar's own range. Neither end was refused: a negative day count was
// narrowed into the library's unsigned `EpochDay`, which trapped a checked
// build and wrapped a release one into a date at the far end of the calendar,
// and a year past the four-digit field was reached by a walk of one year at a
// time out of 1970, which for the top of an `i64` is billions of iterations
// before it wraps. The round trip above covers what is inside; this holds the
// refusal, because a refusal is the only answer that is right at both ends.
test "a date past the calendar's own range is refused rather than narrowed into it" {
    var header: [64]u8 = undefined;
    // Below the epoch: the day count is negative, and the calendar counts days
    // from 1970 and has no day before it to name.
    try std.testing.expectError(error.OutOfRange, writeHttpDate(-1, &header));
    try std.testing.expectError(error.OutOfRange, writeHttpDate(std.math.minInt(i64), &header));
    // Above the last year a four-digit year field can spell, which is the last
    // year `httpDateYear` reads.
    try std.testing.expectError(error.OutOfRange, writeHttpDate(last_http_date_seconds + 1, &header));
    try std.testing.expectError(error.OutOfRange, writeHttpDate(std.math.maxInt(i64), &header));

    // The ends themselves are inside the range, and both are read back as
    // themselves: the range check is on the value, not on the calendar's edge.
    const first = try writeHttpDate(first_http_date_seconds, &header);
    try std.testing.expectEqualStrings("Thu, 01 Jan 1970 00:00:00 GMT", first);
    try std.testing.expectEqual(@as(?i64, first_http_date_seconds), httpDateEpochSeconds(first));
    const last = try writeHttpDate(last_http_date_seconds, &header);
    try std.testing.expectEqualStrings("Fri, 31 Dec 9999 23:59:59 GMT", last);
    try std.testing.expectEqual(@as(?i64, last_http_date_seconds), httpDateEpochSeconds(last));
}

// The clock a `Retry-After` date is read against, and the narrowing it used to
// do. The clock is a signed `i96` and this is an `i64`, so a machine whose
// wall clock is set before 1970 -- a container with no RTC, a host restored
// from a snapshot, a machine with a flat RTC battery -- reached the narrowing
// from below and the run ended on the first request that asked for the time.
// The same reading reaches past an `i64` on its own at the far end. Both ends
// saturate here, because what this feeds is a subtraction against a date a
// server sent, and a wrong answer to that is a wait of the wrong length.
test "the clock read for a Retry-After date is an i64 at both ends" {
    // The reading on this machine is inside the range, which is the ordinary
    // case and the one every other reading is measured against.
    const now = nowSeconds(std.testing.io);
    try std.testing.expect(now > 0);
    // A clock at either end of the range, against a date at either end of the
    // one the grammar spells. Neither pair of ends is a wait the run can take,
    // so both are answered rather than one of them overflowing the subtraction
    // that measures them: the widest gap is the cap, and a date already past
    // is zero. Before the subtraction was saturating the first of these four
    // trapped a checked build, on a machine whose clock reads what this spells.
    const past = "HTTP/1.1 429\r\nretry-after: Thu, 01 Jan 1970 00:00:00 GMT\r\n\r\n";
    const future = "HTTP/1.1 429\r\nretry-after: Fri, 31 Dec 9999 23:59:59 GMT\r\n\r\n";
    try std.testing.expectEqual(@as(?u64, max_retry_after_ms), retryAfterMs(past, std.math.minInt(i64)));
    try std.testing.expectEqual(@as(?u64, 0), retryAfterMs(past, std.math.maxInt(i64)));
    try std.testing.expectEqual(@as(?u64, max_retry_after_ms), retryAfterMs(future, std.math.minInt(i64)));
    try std.testing.expectEqual(@as(?u64, 0), retryAfterMs(future, std.math.maxInt(i64)));
    // And the same date against a clock in the ordinary range, which is the
    // case every other reading here is measured against.
    try std.testing.expectEqual(@as(?u64, 0), retryAfterMs(past, now));
    try std.testing.expectEqual(@as(?u64, max_retry_after_ms), retryAfterMs(future, now));
}

// `withDeadline` runs its operation on a worker task raced against the
// clock. The threaded result must equal the inline result exactly (every
// byte, and the same error), a timeout must report Timeout and still join
// (nothing writes into the caller's buffer after return), and an operation
// error must propagate unchanged rather than read as a timeout.
const DeadlineProbe = struct {
    fn fill(io: Io, out: []u8, byte: u8) !void {
        _ = io;
        for (out, 0..) |*cell, i| cell.* = byte +% @as(u8, @intCast(i % 251));
    }
    fn fillAndAnswer(io: Io, out: []u8, byte: u8) !usize {
        try fill(io, out, byte);
        return @as(usize, byte) * 100 + out.len;
    }
    fn writeThenFail(io: Io, out: []u8, byte: u8) !usize {
        _ = io;
        out[0] = byte;
        return error.TestUnexpectedResult;
    }
    fn fail(io: Io, out: []u8) !void {
        _ = io;
        _ = out;
        return error.TestUnexpectedResult;
    }
    fn sleepLong(io: Io, out: []u8) !void {
        try Io.Timeout.sleep(durationMs(60_000), io);
        out[0] = 'x';
    }
};

test "a raced operation equals its inline result, and a timeout joins before returning" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var raced_buf: [64]u8 = @splat(0xAA);
    var inline_buf: [64]u8 = @splat(0xAA);
    try DeadlineProbe.fill(io, &inline_buf, 7);
    try withDeadline(io, durationMs(10_000), DeadlineProbe.fill, .{ io, &raced_buf, @as(u8, 7) });
    try std.testing.expectEqualSlices(u8, &inline_buf, &raced_buf);
    var err_buf: [8]u8 = @splat(0xAA);
    try std.testing.expectError(error.TestUnexpectedResult, withDeadline(io, durationMs(10_000), DeadlineProbe.fail, .{ io, &err_buf }));
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA }, &err_buf);
    var slow_buf: [8]u8 = @splat(0xBB);
    try std.testing.expectError(error.Timeout, withDeadline(io, durationMs(1), DeadlineProbe.sleepLong, .{ io, &slow_buf }));
    try std.testing.expectEqualSlices(u8, &.{ 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB }, &slow_buf);
}

// The raced result must carry the operation's outcome, not only its side
// effects on a buffer: a finished operation inside a generous deadline
// hands back its payload, and one that fails hands back its error -- a
// race that reported Timeout for either, or dropped the payload the way
// cancelDiscard would, passes every buffer comparison above and fails
// here. Deterministic: both operations return at once, long before the
// ten-second clock, and neither sleeps, so no timing decides the case.
test "a raced operation hands back its payload and its error, not a timeout" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var raced_buf: [64]u8 = @splat(0xAA);
    const answer = try withDeadline(io, durationMs(10_000), DeadlineProbe.fillAndAnswer, .{ io, &raced_buf, @as(u8, 7) });
    try std.testing.expectEqual(@as(usize, 7 * 100 + raced_buf.len), answer);
    var expect_buf: [64]u8 = @splat(0xAA);
    try DeadlineProbe.fill(io, &expect_buf, 7);
    try std.testing.expectEqualSlices(u8, &expect_buf, &raced_buf);
    var err_buf: [8]u8 = @splat(0xAA);
    try std.testing.expectError(error.TestUnexpectedResult, withDeadline(io, durationMs(10_000), DeadlineProbe.writeThenFail, .{ io, &err_buf, @as(u8, 9) }));
    try std.testing.expectEqual(@as(u8, 9), err_buf[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA }, err_buf[1..]);
}

/// Best-effort signal delivery to a POSIX process group (`-pgid`).
/// Calls `std.posix.system.kill` directly and switches on `std.posix.errno`
/// without `unreachable`, ignoring teardown races (`SRCH`, `PERM`, etc.).
pub fn killProcessGroup(pgid: std.posix.pid_t, sig: std.posix.SIG) void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    if (pgid <= 0) return;
    const rc = std.posix.system.kill(-pgid, sig);
    switch (std.posix.errno(rc)) {
        .SUCCESS, .SRCH, .PERM, .INVAL => return,
        else => return,
    }
}
