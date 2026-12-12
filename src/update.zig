//! `microagent update`: compare this build with the latest GitHub release and,
//! unless `--check`, replace the running executable once the downloaded asset
//! matches the `.sha256` sidecar the release publishes.

const std = @import("std");
const builtin = @import("builtin");
const net = @import("net.zig");
const chat = @import("chat.zig");
const clispec = @import("clispec.zig");

const version = @import("build_options").version;

const default_repo = "maci0/microagent";
const tool_name = "microagent";
const release_api_url = "https://api.github.com/repos/" ++ default_repo ++ "/releases/latest";

const exec_mode: std.Io.File.Permissions = @fromBackingInt(@intCast(@as(std.posix.mode_t, 0o755)));

const max_api_bytes: usize = 10 * 1024 * 1024;
const max_sidecar_bytes: usize = 64 * 1024;
const max_asset_bytes: usize = 256 * 1024 * 1024;

/// The room a response buffer is given up front. A body larger than this grows
/// into it, and one smaller never allocates more than it read.
const initial_body_capacity: usize = 64 * 1024;

/// The longest DNS name, so the buffer that lowercases a host has a fixed size.
const max_host_len: usize = 253;

/// One printed line: a whole install path (unquoted) beside a sentence. The
/// path is quoted by `safeTextAll`, which spends up to `chat.safe_text_widening`
/// bytes on an input byte, so a path of every possible length still fits beside
/// the sentence naming it: a buffer sized for the raw path turned every
/// diagnostic about a long one into "message too long", which is the one line
/// that says nothing about what went wrong.
const line_bytes: usize = std.fs.max_path_bytes * chat.safe_text_widening + 256;

/// Release-body text (tag, asset name, argument) as safe to print: cut on a
/// codepoint boundary, control and invisible characters escaped, invalid UTF-8
/// replaced.
fn quoteUntrusted(arena: std.mem.Allocator, text: []const u8) []const u8 {
    return chat.safeText(arena, text, net.quoted_value_bytes);
}

const ListedAsset = struct {
    name: []const u8,
    url: []const u8,
};

const Release = struct {
    tag: []const u8,
    page: []const u8,
    assets: []const ListedAsset,
};

/// Equal after dropping one leading `v` from each side.
fn sameRelease(running: []const u8, tag: []const u8) bool {
    return std.mem.eql(u8, bareVersion(running), bareVersion(tag));
}

fn bareVersion(release: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, release, "v")) release[1..] else release;
}

const Version = struct {
    triple: [3]u64,
    prerelease: bool,
};

/// `major.minor.patch` (missing components are 0) with an optional `-pre` or
/// `+build` suffix; null for anything else. A `-` suffix marks a pre-release,
/// `+` does not.
fn parseVersion(release: []const u8) ?Version {
    const v = bareVersion(release);
    const cut = std.mem.indexOfAny(u8, v, "-+") orelse v.len;
    var out: Version = .{ .triple = .{ 0, 0, 0 }, .prerelease = cut != v.len and v[cut] == '-' };
    var it = std.mem.splitScalar(u8, v[0..cut], '.');
    var n: usize = 0;
    while (it.next()) |c| {
        if (n == out.triple.len or c.len == 0) return null;
        // Digits only, accumulated with an early cap: `parseInt` also reads
        // `1_0` as 10 and `+1` as 1, so a tag spelled `v1_0.0.0` ordered as
        // 10.0.0 and could replace a running 9.0.0 build. A version
        // component is unsigned decimal digits and nothing else, the same
        // reading `check-macos-floor.py` and the port check above give a
        // packed byte. Accumulating past `maxInt(u64)` is refused as the
        // overflow `parseInt` refused it, before the value can wrap.
        var value: u64 = 0;
        for (c) |ch| {
            if (!std.ascii.isDigit(ch)) return null;
            const digit: u64 = ch - '0';
            if (value > (std.math.maxInt(u64) - digit) / 10) return null;
            value = value * 10 + digit;
        }
        out.triple[n] = value;
        n += 1;
    }
    return out;
}

/// Where the running build sits against a tag. A pre-release sorts below its
/// own triple. Either side that is not a version is `.eq`, which leaves the
/// caller on `sameRelease`.
fn compareVersions(running: []const u8, tag: []const u8) std.math.Order {
    return compareParsed(parseVersion(running) orelse return .eq, parseVersion(tag) orelse return .eq);
}

fn compareParsed(a: Version, b: Version) std.math.Order {
    for (a.triple, b.triple) |an, bn| {
        if (an != bn) return if (an < bn) .lt else .gt;
    }
    // Two pre-releases of the same triple are the same release, so neither
    // sorts below the other; only a pre-release against its own final build is
    // an ordering.
    if (a.prerelease != b.prerelease) return if (a.prerelease) .lt else .gt;
    return .eq;
}

/// The release asset for a target: Linux is always the static musl build,
/// other systems carry no abi.
fn assetName(arena: std.mem.Allocator, tag: []const u8, arch: std.Target.Cpu.Arch, os: std.Target.Os.Tag) ![]const u8 {
    const abi = if (os == .linux) "-musl" else "";
    return arena.print(tool_name ++ "-{s}-{t}-{t}{s}", .{ tag, arch, os, abi });
}

fn hostTrusted(host: []const u8) bool {
    if (host.len == 0 or host.len > max_host_len) return false;
    // A label boundary, not a byte suffix: `Å.github.com` is a host DNS does
    // not fold into a subdomain of `github.com`, and the asset it names is not
    // one this binary fetched from GitHub. Only the final label needs folding:
    // `asciiLabelSuffix` already folds case on the suffix and refuses a
    // non-ASCII prefix, so lowercasing the whole host bought nothing.
    if (std.ascii.eqlIgnoreCase(host, "github.com")) return true;
    // The longest suffix first: `x.githubusercontent.com` also ends in the
    // shorter name, but not at a label boundary the dot check accepts.
    inline for ([_][]const u8{ "githubusercontent.com", "github.com" }) |name| {
        if (net.asciiLabelSuffix(host, name)) return true;
    }
    return false;
}

/// https, no userinfo, whitespace or backslash, an optional numeric port, and a
/// host that is `github.com`, `*.github.com` or `*.githubusercontent.com`.
fn trustedGithubUrl(url: []const u8) bool {
    const prefix = "https://";
    if (!std.ascii.startsWithIgnoreCase(url, prefix)) return false;
    const rest = url[prefix.len..];
    // One scan for the three things the authority needs (first `/`, first
    // authority `:`, and any `@`/backslash/whitespace anywhere in `rest`), in
    // place of a whole-`rest` `indexOfAny` plus a `/` scan plus a `:` scan.
    // The bad-byte refuse still covers the path, exactly as the whole-`rest`
    // scan did; only the authority's `:` is recorded, and only before the `/`.
    var slash: usize = rest.len;
    var colon_at: ?usize = null;
    for (rest, 0..) |c, i| {
        switch (c) {
            '@', '\\', ' ', '\t', '\r', '\n' => return false,
            '/' => {
                if (slash == rest.len) slash = i;
            },
            ':' => {
                if (colon_at == null and i < slash) colon_at = i;
            },
            else => {},
        }
    }
    var host = rest[0..slash];
    if (colon_at) |colon| {
        const port = host[colon + 1 ..];
        if (port.len == 0) return false;
        // A port is a 16-bit field: digits alone admit 65536 and
        // 99999999999999999999, which no TCP port can hold. Accumulate with
        // an early cap (the same shape `check-macos-floor.py` uses for a
        // packed version byte) so an unbounded digit string is refused
        // without ever overflowing, and 0 -- never a connectable port --
        // is refused with it.
        var value: u32 = 0;
        for (port) |c| {
            if (!std.ascii.isDigit(c)) return false;
            value = value * 10 + (c - '0');
            if (value > 65535) return false;
        }
        if (value == 0) return false;
        host = host[0..colon];
    }
    return hostTrusted(host);
}

/// Where the `GITHUB_TOKEN` stands for this run: usable as a bearer, absent
/// (unset or blank, which is an anonymous request by design), or set but
/// unusable. Lives in the run arena when it carries the bearer.
const GithubBearer = union(enum) {
    bearer: []const u8,
    absent,
    /// Set, not blank, and holding a control character that cannot go in an
    /// `Authorization` line. Named on stderr by the caller, never silently
    /// folded into `absent`: a token the operator exported believing it
    /// lifts the anonymous rate limit, dropped without a line, arrives only
    /// as that rate-limit refusal.
    malformed,
};

/// The `GITHUB_TOKEN` read the way `GithubBearer` describes it.
///
/// The outer error is the allocation the header is built with. It is not
/// folded into `absent`: a token that is simply absent is an anonymous
/// request, and one that was set and could not be copied is the same
/// anonymous request with nothing on stderr, which arrives as the rate-limit
/// refusal the token was there to avoid.
fn githubBearer(arena: std.mem.Allocator, env: *std.process.Environ.Map) (std.mem.Allocator.Error!GithubBearer) {
    const tok = net.trimEnvValue(env.get("GITHUB_TOKEN") orelse return .absent);
    if (tok.len == 0) return .absent;
    // The token rides in an `Authorization` line, so a byte below 0x20 ends
    // that line and the rest of the value is a header of the environment's own
    // making. The API key and the MCP key are both held to this rule.
    if (net.hasHeaderControlBytes(tok)) return .malformed;
    return .{ .bearer = try arena.print("Bearer {s}", .{tok}) };
}

/// The bearer only for api.github.com; the public asset hosts never see it.
fn bearerFor(url: []const u8, bearer: ?[]const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(url, "https://api.github.com/")) return null;
    return bearer;
}

/// Sidecar first line as `sha256sum` writes it: `<hex>  <basename>`, matching
/// the SHA-256 of `asset`.
fn checksumMatches(asset: []const u8, sidecar: []const u8, basename: []const u8) bool {
    const line_end = std.mem.findScalar(u8, sidecar, '\n') orelse sidecar.len;
    var line = sidecar[0..line_end];
    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
    const hex_len = std.crypto.hash.sha2.Sha256.digest_length * 2;
    const name_at = hex_len + 2;
    if (line.len < name_at) return false;
    if (!std.mem.eql(u8, line[hex_len..name_at], "  ")) return false;
    if (!std.mem.eql(u8, line[name_at..], basename)) return false;
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(asset, &digest, .{});
    const got = std.fmt.bytesToHex(digest, .lower);
    return std.ascii.eqlIgnoreCase(line[0..hex_len], &got);
}

/// Errors: `MalformedRelease` for a body that is not a release object,
/// `OutOfMemory` for the machine. Strings live in `arena`.
fn parseRelease(arena: std.mem.Allocator, body_in: []const u8) !Release {
    // The same BOM a provider can put ahead of its JSON: the release API's
    // proxy can re-emit a body that way, and the parser refuses the mark, so a
    // healthy release read as malformed. The mark is not content.
    const body = chat.stripBom(body_in);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedRelease,
    };
    const obj = switch (parsed) {
        .object => |o| o,
        else => return error.MalformedRelease,
    };
    const tag = chat.str(obj.get("tag_name")) orelse return error.MalformedRelease;
    const page = chat.str(obj.get("html_url")) orelse return error.MalformedRelease;
    const arr = switch (obj.get("assets") orelse return error.MalformedRelease) {
        .array => |a| a,
        else => return error.MalformedRelease,
    };
    var list: std.ArrayList(ListedAsset) = .empty;
    for (arr.items) |item| {
        const asset_obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const name = chat.str(asset_obj.get("name")) orelse continue;
        const url = chat.str(asset_obj.get("browser_download_url")) orelse continue;
        try list.append(arena, .{ .name = name, .url = url });
    }
    return .{ .tag = tag, .page = page, .assets = try list.toOwnedSlice(arena) };
}

fn assetUrl(rel: Release, name: []const u8) ?[]const u8 {
    for (rel.assets) |asset| {
        if (std.mem.eql(u8, asset.name, name)) return asset.url;
    }
    return null;
}

/// Both urls in one walk, for the run that needs the asset and its sidecar:
/// two `assetUrl` calls walked the (short) list twice, re-comparing every
/// name the first walk had already passed. First match per name wins,
/// exactly as two calls would return.
const AssetUrls = struct { asset: ?[]const u8, sidecar: ?[]const u8 };

fn assetUrls(rel: Release, name: []const u8, side_name: []const u8) AssetUrls {
    var found: AssetUrls = .{ .asset = null, .sidecar = null };
    for (rel.assets) |asset| {
        if (found.asset == null and std.mem.eql(u8, asset.name, name)) found.asset = asset.url;
        if (found.sidecar == null and std.mem.eql(u8, asset.name, side_name)) found.sidecar = asset.url;
        if (found.asset != null and found.sidecar != null) break;
    }
    return found;
}

/// A response body buffer that refuses bytes past `limit`: the write that would
/// cross it is not stored and fails with `over` set, so memory stays within
/// `limit` however large the response is. Set up in place with `start`, since
/// `writer` points into the struct.
const Capped = struct {
    body: std.Io.Writer.Allocating,
    writer: std.Io.Writer,
    limit: usize,
    over: bool = false,
    vtable: std.Io.Writer.VTable = .{ .drain = drain, .rebase = rebase },

    fn start(self: *Capped, allocator: std.mem.Allocator, limit: usize) !void {
        self.* = .{
            .body = try std.Io.Writer.Allocating.initCapacity(allocator, @min(limit, initial_body_capacity)),
            .writer = undefined,
            .limit = limit,
        };
        self.writer = .{ .vtable = &self.vtable, .buffer = &.{} };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Capped = @fieldParentPtr("writer", w);
        const n = std.Io.Writer.countSplat(data, splat);
        if (n > self.limit -| self.body.written().len) {
            self.over = true;
            return error.WriteFailed;
        }
        if (data.len == 0) return n;
        for (data[0 .. data.len - 1]) |part| try self.body.writer.writeAll(part);
        try self.body.writer.splatBytesAll(data[data.len - 1], splat);
        return n;
    }

    /// There is no buffer of its own to make room in.
    fn rebase(_: *std.Io.Writer, _: usize, _: usize) std.Io.Writer.Error!void {}
};

fn say(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [line_bytes]u8 = undefined;
    net.writeErr(io, std.mem.print(&buf, fmt ++ "\n", args) catch "microagent update: message too long\n");
}

fn fail(io: std.Io, comptime fmt: []const u8, args: anytype) u8 {
    say(io, "microagent update: " ++ fmt, args);
    if (clispec.jsonMode()) {
        var buf: [line_bytes]u8 = undefined;
        const msg = std.mem.print(&buf, fmt, args) catch "update failed";
        clispec.writeError(io, "failure", msg, "");
    }
    return 1;
}

/// The outcome of a download that could not be started, waited for, or read.
/// These are the failures of this process rather than of the network, so the
/// line says which and the caller is not asked to retry: the run has no body to
/// give and no other endpoint to try, and a second attempt would print the same
/// line.
fn giveUp(io: std.Io, what: []const u8, err: anyerror) Outcome {
    _ = fail(io, "could not download {s} ({s})", .{ what, @errorName(err) });
    return .{ .body = null, .retry = false };
}

/// The reason a status is worth reading past the number. `not_found` is
/// answered differently for each of the three downloads, so the sentence names
/// what is not there rather than the release, which the caller already named:
/// a release that does not exist, an asset a release forgot, and a sidecar an
/// asset came without are three different mistakes.
///
/// A `429` is the API saying it is out of quota, so the token is what fixes it.
/// A `403` is not one thing: it is also the answer to a token without the
/// scope, or to a repository nobody may read, and telling a reader to set a
/// token there sends them after a fix that changes nothing. GitHub says which
/// of the two it is in the body, so `body` is read and the sentence is only
/// added when the refusal really is the rate limit.
fn statusHint(status: std.http.Status, body: []const u8) []const u8 {
    return switch (status) {
        .not_found => " (nothing published at that url)",
        .too_many_requests => " (rate limited; set GITHUB_TOKEN)",
        .forbidden => if (isRateLimited(body)) " (rate limited; set GITHUB_TOKEN)" else "",
        else => "",
    };
}

/// Whether a refusal body is the API's rate limit rather than a permission
/// refusal. GitHub words the first one "rate limit" in every spelling it uses,
/// and a body too short to hold a word or an empty one is not it: an empty
/// refusal is a server that said no, and a reader told to set a token they
/// already have set is worse than one told nothing.
fn isRateLimited(body: []const u8) bool {
    if (body.len == 0) return false;
    return std.ascii.findIgnoreCase(body, "rate limit") != null;
}

/// How many times one download is attempted before it is given up on, and the
/// ceiling on the wait between two of them. The base and the doubling count
/// are the shared ones in `net`; only the cap is this path's, and it is
/// shorter than the agent run's because nobody is waiting on a turn here: a
/// person watching `microagent update` should be asked again while they are
/// still there.
const max_attempts: u32 = 3;
const max_backoff_ms: u64 = 30_000;
/// The most head this path keeps from a response. A release page answers in a
/// few kilobytes, and the part of a head a decision reads is the status line
/// and the handful of headers beside it, so this is a ceiling rather than a
/// budget: a head that does not fit is cut, and `net.retryAfterMs` still reads
/// the status line and what follows it.
const max_head_bytes: usize = 16 * 1024;
/// The redirects one download is allowed to follow, which is the allowance
/// `std.http.Client.fetch` gives a request that does not name another. An
/// asset is answered by a `302` to the release CDN, so this is a requirement
/// of the download rather than a choice about it; the key travels in a
/// privileged header, which the client drops when a redirect names another
/// host.
const default_redirects: u16 = 3;

/// The shortest a download may take, and the rate a body has to arrive at for
/// the clock to be consulted at all.
///
/// `std.http` takes no deadline of its own, so a host that accepts the
/// connection and then stops answering holds this process open for as long as
/// it likes: the release page is a few kilobytes, so a floor is what it is
/// held to, and the asset's size is known before the request goes out, so the
/// rest of the budget is an allowance for a slow link. A link that slow is a
/// long download rather than a dead one, and a dead one is what the floor and
/// the rate together catch.
const fetch_timeout_floor_ms: u64 = 30_000;
const fetch_timeout_bytes_per_s: u64 = 2 * 1024 * 1024;

/// The deadline one download of at most `limit` bytes is given.
fn fetchTimeoutMs(limit: usize) u64 {
    // Divide before multiplying, because the product is the overflow: a
    // `usize` near its own top times 1000 does not fit a `u64`, and the
    // saturating multiply the product used to get saturates at `maxInt(u64)`,
    // whose quotient is still the largest deadline -- but only just, and by
    // accident of the rate: had the saturating product been divided by
    // anything larger than it, a huge `limit` would have wrapped the other
    // side of the floor below and been handed a thirty-second deadline.
    // Splitting the limit into whole rate-seconds and a remainder makes the
    // largest deadline exact arithmetic rather than a saturation: the first
    // term is at most `maxInt(u64) / rate` seconds of milliseconds, and the
    // second is a remainder under the rate times 1000, which fits because
    // the rate is 2 MiB. Every `limit` in this file today is a constant no
    // larger than `max_asset_bytes`, so this is a promise rather than a
    // behavior, and the promise is what keeps it one when the next caller
    // passes a size it read off the wire.
    const limit64: u64 = @intCast(limit);
    const whole_s = limit64 / fetch_timeout_bytes_per_s;
    const rest_bytes = limit64 % fetch_timeout_bytes_per_s;
    const for_the_body = whole_s *| std.time.ms_per_s +| (rest_bytes * std.time.ms_per_s) / fetch_timeout_bytes_per_s;
    return @max(fetch_timeout_floor_ms, for_the_body);
}

/// What one attempt made of a download: the body, or null with whether another
/// attempt could answer differently. Every failure has already been said by
/// the time this returns, so the loop above only decides and waits. A refusal
/// that carries a `Retry-After` names the wait it wants, and the loop spends
/// that wait in place of its own: the header is there to stop a caller asking
/// again while the server is still refusing, and the release API spells a rate
/// limit that way more than any other.
const Outcome = struct { body: ?[]u8, retry: bool, wait_ms: ?u64 = null };

/// The wait before the next attempt: the one the server named, or the shared
/// schedule's. This is the agent run's rule (`retryWaitMs`, `src/main.zig`),
/// with this path's shorter cap: the reader in `net` bounds a header at the
/// run's longer ceiling, and nobody is waiting on a turn here, so a person
/// watching `microagent update` is asked again while they are still there.
/// The cap applies to a wait that was named, since a refusal that outlives
/// the process is a refusal the operator restarts.
///
/// Zero is not a wait, and the two spellings of this rule treat it the same
/// way: a header that names a wait already spent -- a literal `retry-after: 0`,
/// or a date this machine's clock has passed -- falls through to the schedule
/// rather than spending its place. Sending all three attempts milliseconds
/// apart is what the schedule exists to prevent, and a refusal that named none
/// is the ordinary reason to reach the schedule at all.
fn waitMs(attempt: u32, asked: ?u64) u64 {
    const backoff = net.retryBackoffMs(attempt, max_backoff_ms);
    const wait = asked orelse return backoff;
    if (wait == 0) return backoff;
    return @min(wait, max_backoff_ms);
}

/// One GET of `url`, body capped at `limit`, owned by `allocator`. The attempt
/// loop: a download whose failure is the network's rather than the request's
/// is tried again on the shared backoff, up to `max_attempts`, and every reason
/// is printed as it happens rather than only for the last one, so an operator
/// watching a slow network sees why each attempt was made.
fn fetch(
    io: std.Io,
    client: *std.http.Client,
    allocator: std.mem.Allocator,
    what: []const u8,
    url: []const u8,
    bearer: ?[]const u8,
    limit: usize,
) ?[]u8 {
    var attempt: u32 = 0;
    while (true) {
        attempt += 1;
        const outcome = fetchOnce(io, client, allocator, what, url, bearer, limit);
        if (outcome.body) |body| return body;
        if (!outcome.retry or attempt >= max_attempts) return null;
        const wait = waitMs(attempt, outcome.wait_ms);
        say(io, "could not download {s}, trying again in {d}ms (attempt {d}/{d})", .{
            what, wait, attempt + 1, max_attempts,
        });
        // A wait that could not be taken is not a wait. Answering the same URL
        // the instant the sleep failed is the one thing the backoff exists to
        // prevent, and the line above has already promised a delay, so a sleep
        // that failed ends the download instead.
        std.Io.sleep(io, .{ .nanoseconds = wait *| std.time.ns_per_ms }, sleep_clock) catch |err| {
            _ = fail(io, "could not download {s}; the {d}ms wait before another attempt could not be taken ({s}), and it is not tried again at once", .{
                what, wait, @errorName(err),
            });
            return null;
        };
    }
}

/// The clock the waits between attempts are taken on. `.awake` rather than the
/// run's `.boot`: this path has no budget clock to keep in step with, and a
/// machine that suspended mid-wait is a machine whose operator is not watching.
const sleep_clock: std.Io.Clock = .awake;

/// One GET, raced against its own deadline. `client.fetch` has no timeout
/// option, so the clock is a task of its own and the exchange is the other:
/// whichever finishes first ends this, and the one that did not is cancelled
/// and joined before the body is read, so nothing writes into `capped` after
/// it is deinitialized.
fn fetchOnce(
    io: std.Io,
    client: *std.http.Client,
    allocator: std.mem.Allocator,
    what: []const u8,
    url: []const u8,
    bearer: ?[]const u8,
    limit: usize,
) Outcome {
    var capped: Capped = undefined;
    capped.start(allocator, limit) catch |err| return giveUp(io, what, err);
    defer capped.body.deinit();

    const Timed = union(enum) {
        answered: anyerror!std.http.Client.FetchResult,
        expired: std.Io.Cancelable!void,
    };
    // The head is kept whole rather than a `Retry-After` read out of it, so
    // the reader is the one in `net` rather than a second spelling of it. A
    // head past this is cut: the answer stops being text a reader can be
    // trusted with, and the status is what the decision turns on.
    var head: [max_head_bytes]u8 = undefined;
    var head_len: usize = 0;
    var slots: [2]Timed = undefined;
    var select: std.Io.Select(Timed) = .init(io, &slots);
    defer while (select.cancel()) |outcome| switch (outcome) {
        .answered => |result| {
            _ = result catch {};
        },
        .expired => {},
    };
    const timeout_ms = fetchTimeoutMs(limit);
    select.concurrent(.answered, exchange, .{ client, &capped, &head, &head_len, url, bearer, true }) catch |err| return giveUp(io, what, err);
    select.concurrent(.expired, std.Io.Timeout.sleep, .{ net.durationMs(timeout_ms), io }) catch |err| return giveUp(io, what, err);
    const answer = select.await() catch |err| return giveUp(io, what, err);
    switch (answer) {
        .answered => |result| {
            const received = result catch |err| {
                const reason = if (capped.over) "PayloadTooLarge" else @errorName(err);
                _ = fail(io, "could not download {s} ({s})", .{ what, reason });
                return .{ .body = null, .retry = net.transientTransportError(err) };
            };
            if (@backingInt(received.status) >= 400) {
                _ = fail(io, "GitHub returned HTTP {d} for {s}{s}", .{ @backingInt(received.status), what, statusHint(received.status, capped.body.written()) });
                return .{
                    .body = null,
                    .retry = net.retryableStatus(received.status),
                    // The wait a rate limit names, read against this machine's
                    // own clock: the agent run spends the same header this way,
                    // and an update that ignored it would be the one caller of
                    // the release API that keeps asking inside the window it
                    // was told to stay out of.
                    .wait_ms = net.retryAfterMs(head[0..head_len], net.nowSeconds(io)),
                };
            }
        },
        .expired => {
            _ = fail(io, "could not download {s} (no answer within {d}ms)", .{ what, timeout_ms });
            return .{ .body = null, .retry = true };
        },
    }
    const body = capped.body.toOwnedSlice() catch |err| return giveUp(io, what, err);
    return .{ .body = body, .retry = false };
}

/// The one request, as a task the clock can race. The key travels in a
/// privileged header, so a redirect to another host never carries it.
fn exchange(
    client: *std.http.Client,
    capped: *Capped,
    head: *[max_head_bytes]u8,
    head_len: *usize,
    url: []const u8,
    bearer: ?[]const u8,
    trusted_hosts_only: bool,
) anyerror!std.http.Client.FetchResult {
    var auth: [1]std.http.Header = undefined;
    const auth_headers: []const std.http.Header = if (bearerFor(url, bearer)) |b| blk: {
        auth[0] = .{ .name = "Authorization", .value = b };
        break :blk &auth;
    } else &.{};
    // The request is opened here rather than through `Client.fetch`, which was
    // the whole of this function until the retry policy wanted the response
    // head: `fetch` hands back the status and not the head, and a
    // `Retry-After` is header. A caller that has to ask for a second time what
    // the first answer already said cannot read a rate limit. Redirects are
    // followed with the same allowance `fetch` gave them, because an asset
    // download is answered by a `302` to the release CDN; the key is a
    // privileged header, so it is not replayed to whatever host that names.
    // The initial url is trusted before the request; a redirect is the
    // second host, chosen by the first answer, so the bytes that land are
    // only the ones the final uri still names a trusted GitHub host. An
    // untrusted hop is an error rather than a download: the checksum sidecar
    // would vouch for the asset, but fetching it from a host the release
    // never named is a second supplier the sidecar check cannot see.
    var request = try client.request(.GET, try std.Uri.parse(url), .{
        .redirect_behavior = @fromBackingInt(@intCast(default_redirects)),
        .headers = .{ .user_agent = .{ .override = net.user_agent } },
        .privileged_headers = auth_headers,
    });
    defer request.deinit();
    try request.sendBodiless();
    var redirect_buffer: [8 * 1024]u8 = undefined;
    var response = try request.receiveHead(&redirect_buffer);
    {
        if (trusted_hosts_only) {
            var final_buf: [std.fs.max_path_bytes]u8 = undefined;
            var final_writer: std.Io.Writer = .fixed(&final_buf);
            request.uri.format(&final_writer) catch return error.UriTooLong;
            if (!trustedGithubUrl(final_writer.buffered())) return error.UntrustedRedirect;
        }
    }
    head_len.* = @intCast(@min(response.head.bytes.len, head.len));
    @memcpy(head[0..head_len.*], response.head.bytes[0..head_len.*]);

    var transfer: [64 * 1024]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    var decompress_buffer: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = response.readerDecompressing(&transfer, &decompress, &decompress_buffer);
    _ = reader.streamRemaining(&capped.writer) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr().?,
        else => |e| return e,
    };
    return .{ .status = response.head.status };
}

/// The name beside the install the previous binary is kept under, so a bad
/// deploy keeps a way back that needs no network and no re-download (the
/// release that produced it may be gone, or the host offline). One copy,
/// replaced on each install: a second bad deploy in a row spends it, but the
/// copy it spends is the one the bad deploy already proved broken.
const prev_binary_suffix = ".prev";

/// Two `microagent update` processes installing to the same binary race on
/// more than the rename: each first deletes `<target>.prev` and links the
/// current binary in its place, then renames its download over `target`
/// through its own random temp. The renames are atomic, so `target` is never
/// torn, but the pair is not: the later rename can land an older download
/// over a newer one, and the `.prev` the loser linked (or the winner then
/// deletes) leaves the rollback naming a binary two releases back rather
/// than the one the installed bytes superseded. No ordering of the two
/// processes' steps makes that pair come out right, so the
/// resolve-to-rename section runs under an exclusive advisory lock on a file
/// beside the executable's name, taken before the symlink is resolved and
/// held until the rename and its directory flush are done. Advisory only: a writer that never takes it can still rename, but
/// every installer of this tool takes it, which is the race here. A crashed
/// holder loses the lock with its file descriptor, so a later update is
/// never wedged by a stale lock file; the file itself is left in place,
/// since unlinking a lock file another process may already hold open would
/// let a third process lock a fresh inode past it.
const install_lock_suffix = ".update-lock";

/// Links the file at `target` to `<target>.prev` beside it, replacing any copy
/// an earlier install kept, and syncs the directory so the name is durable.
/// A hard link where the filesystem allows it (no bytes copied, same inode);
/// where it does not, the bytes are copied through the atomic writer instead,
/// still before the install renames anything over `target`. Best-effort only:
/// a failure here costs the way back, never the install, so it is named on
/// stderr and `replaceBinary` goes on. `target` is relative to `dir` here,
/// the way `resolveSymlinkTarget` spells it.
fn keepPreviousBinary(io: std.Io, dir: std.Io.Dir, target: []const u8) void {
    // No file there yet (a first install to a fresh path) leaves nothing to
    // set aside, and is not a failure to name.
    _ = dir.access(io, target, .{}) catch return;
    var prev_buf: [std.fs.max_path_bytes]u8 = undefined;
    const prev = std.mem.print(&prev_buf, "{s}{s}", .{ target, prev_binary_suffix }) catch return;
    // A stale copy from an earlier install must not survive as a link target
    // that `hardLink` would refuse, nor be mistaken for the binary this
    // install is about to set aside.
    dir.deleteFile(io, prev) catch {};
    var linked = true;
    dir.hardLink(target, dir, prev, io, .{}) catch {
        linked = false;
    };
    if (linked) {
        // A hard link publishes a name, not bytes: the inode it names is the
        // running binary's own, whose bytes are durable because that binary
        // runs, but the link's directory entry is this call's to make durable,
        // and the `syncDir` after the copy path below is shared with it.
        net.syncDir(dir, prev) catch |err| {
            say(io, "microagent update: the previous binary beside {s} was linked but its directory could not be flushed ({s}); a power loss may lose the way back", .{ target, @errorName(err) });
        };
        return;
    }
    {
        // Streamed through a fixed buffer rather than read whole: the file
        // is up to max_asset_bytes, and holding it all to write it back out
        // is a second full copy of the binary in memory for a fallback the
        // hard link above already avoids on filesystems that allow it. Positional
        // reads at explicit offsets keep the count honest: a short read is
        // bytes copied so far, and one past the cap refuses the copy exactly
        // where readFileAlloc refused the read.
        var src = dir.openFile(io, target, .{}) catch |err| {
            say(io, "microagent update: the previous binary could not be kept beside {s} ({s}); no rollback copy", .{ target, @errorName(err) });
            return;
        };
        defer src.close(io);
        var af = dir.createFileAtomic(io, prev, .{ .replace = true, .make_path = false, .permissions = exec_mode }) catch |err| {
            say(io, "microagent update: the previous binary could not be kept beside {s} ({s}); no rollback copy", .{ target, @errorName(err) });
            return;
        };
        defer af.deinit(io);
        var copied: usize = 0;
        var chunk: [64 * 1024]u8 = undefined;
        stream_prev: while (true) {
            const want = @min(chunk.len, max_asset_bytes -| copied);
            if (want == 0) {
                // At the cap the next read is the probe: EOF there is a file
                // of exactly the cap, which the old readFileAlloc accepted,
                // and one byte is StreamTooLong.
                const probe = src.readPositionalAll(io, chunk[0..1], copied) catch |err| {
                    say(io, "microagent update: the previous binary could not be kept beside {s} ({s}); no rollback copy", .{ target, @errorName(err) });
                    return;
                };
                if (probe == 0) break :stream_prev;
                say(io, "microagent update: the previous binary could not be kept beside {s} (StreamTooLong); no rollback copy", .{target});
                return;
            }
            const n = src.readPositionalAll(io, chunk[0..want], copied) catch |err| {
                say(io, "microagent update: the previous binary could not be kept beside {s} ({s}); no rollback copy", .{ target, @errorName(err) });
                return;
            };
            if (n == 0) break :stream_prev;
            af.file.writeStreamingAll(io, chunk[0..n]) catch |err| {
                say(io, "microagent update: the previous binary could not be kept beside {s} ({s}); no rollback copy", .{ target, @errorName(err) });
                return;
            };
            copied += n;
            if (n < want) break :stream_prev;
        }
        af.file.sync(io) catch |err| {
            say(io, "microagent update: the previous binary could not be kept beside {s} ({s}); no rollback copy", .{ target, @errorName(err) });
            return;
        };
        af.replace(io) catch |err| {
            say(io, "microagent update: the previous binary could not be kept beside {s} ({s}); no rollback copy", .{ target, @errorName(err) });
            return;
        };
    }
    net.syncDir(dir, prev) catch |err| {
        say(io, "microagent update: the previous binary beside {s} was kept but its directory could not be flushed ({s}); a power loss may lose the way back", .{ target, @errorName(err) });
    };
}

/// Replaces the file at `exe` with `bytes`, mode 0755, through an atomic
/// rename. A symlink (or chain) is followed so the real binary changes and the
/// links stay. On error the file is unchanged. Before the rename the file
/// being replaced is linked beside it as `<name>.prev` (see
/// `keepPreviousBinary`), so restoring the previous release is copying that
/// file back over `exe`; the install line names it.
fn replaceBinary(io: std.Io, exe: []const u8, bytes: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(exe) orelse ".", .{});
    defer dir.close(io);
    // The lock is taken on the executable's own name, before the symlink is
    // resolved, so the resolve below runs under it: named by the resolved
    // target, a link swapped while an installer waited would leave it
    // holding the old target's lock and installing over a file the
    // executable no longer names, its `.prev` beside the wrong binary.
    var lock_buf: [std.fs.max_path_bytes]u8 = undefined;
    const lock_path = try std.mem.print(&lock_buf, "{s}{s}", .{ std.fs.path.basename(exe), install_lock_suffix });
    var install_lock = try dir.createFile(io, lock_path, .{ .read = true, .truncate = false, .lock = .exclusive });
    defer install_lock.close(io);

    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cur_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    const target = try net.resolveSymlinkTarget(io, dir, std.fs.path.basename(exe), &link_buf, &cur_buf, &next_buf);
    // The resolve above settles where the bytes land, and everything between
    // it and the rename -- keeping the previous binary, writing and flushing
    // the download -- is time for a writer that never takes the install lock
    // (an editor, a package manager repointing the link) to swap the symlink
    // or replace the target file. Landing then puts the verified bytes on a
    // file the executable no longer names, with `.prev` beside the wrong
    // binary. The stat taken here is what the re-validation before the rename
    // compares against; like `net.writeFileAtomic`, it fails closed rather
    // than publish over a destination that changed under the write, which at
    // worst costs a retry of the whole update.
    const before_stat = dir.statFile(io, target, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |e| return e,
    };

    keepPreviousBinary(io, dir, target);

    var af = try dir.createFileAtomic(io, target, .{ .replace = true, .make_path = true, .permissions = exec_mode });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, bytes);
    // The run reported this install as done once `replace` returns, and the
    // only copy of the new binary is the file the rename moved. A machine that
    // loses power between the rename and the disk taking the bytes comes back
    // with the name in place and nothing behind it, which is a working
    // invocation that fails to exec: the one repair an operator least expects
    // to need after a successful update. The flush costs one disk round trip
    // once per update.
    try af.file.sync(io);
    // Re-validate the destination immediately before the rename, the same
    // narrowed window `net.writeFileAtomic` closes: the resolve and stat
    // above ran before the write and sync, so a symlink swapped or a target
    // replaced in between would otherwise redirect these bytes to a file
    // this install never named. The rename itself is still the atomic
    // publish; this check narrows the window to the rename without closing
    // it against a writer that never takes any lock.
    {
        var link2_buf: [std.fs.max_path_bytes]u8 = undefined;
        var cur2_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
        var next2_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
        const again = try net.resolveSymlinkTarget(io, dir, std.fs.path.basename(exe), &link2_buf, &cur2_buf, &next2_buf);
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
    // The rename published the name, and that name lives in the directory that
    // holds the binary rather than in the file the flush above covered. A
    // power loss in that gap loses the directory entry while the old inode is
    // already replaced, so the invocation comes back missing entirely. The
    // bytes are durable before the rename, so this is the last step the
    // install can fail at.
    try net.syncDir(dir, target);
}

/// The one gate between a download and the running binary: `exe` is replaced only when `sidecar`
/// vouches for `asset` under `asset_name`. A refusal touches nothing.
fn installIfVerified(io: std.Io, exe: []const u8, asset: []const u8, sidecar: []const u8, asset_name: []const u8) !void {
    if (!checksumMatches(asset, sidecar, asset_name)) return error.ChecksumMismatch;
    try replaceBinary(io, exe, asset);
}

const usage_text = chat.coldBytes(
    \\usage: microagent update [-c | --check]
    \\       microagent update -h | -V
    \\
    \\Alias: microagent upgrade.
    \\
    \\Downloads microagent-<tag>-<target> and its .sha256 sidecar from the latest
    \\GitHub release and replaces this binary only when the digest matches.
    \\
    \\  -c, --check    report the latest release, install nothing
    \\  -h, --help     this text ("microagent help update" too)
    \\  -V, --version  version
    \\
    \\environment:
    \\  GITHUB_TOKEN          bearer for api.github.com, past the anonymous rate limit
    \\  MICROAGENT_CA_BUNDLE  PEM file to trust instead of the system store,
    \\                        else SSL_CERT_FILE
    \\
    \\stdout is the release page URL with --check, else one "Installed <tag> to
    \\<path>" line naming the kept previous binary beside it (nothing when
    \\already current). -o json replaces that stdout
    \\with one document (tag, page, running, relation, current, changed, path)
    \\and an already-current install sets changed to false. auto and text keep
    \\the text. Notes go to stderr. Exit 0:
    \\checked, installed or current. Exit 1: failed. Exit 2: usage error, with the
    \\reason and this text on stderr. A misspelled flag is answered with the one
    \\it is closest to, so --chek says did you mean --check?
    \\
    \\examples:
    \\  microagent update --check       report the latest release, install nothing
    \\  GITHUB_TOKEN=... microagent update
    \\                                 install it, past the anonymous rate limit
    \\
);

const Parsed = union(enum) {
    install,
    check,
    help,
    version,
    unknown: []const u8,
};

/// `-h` and `-V` end the parse where they appear; any other word is unknown.
fn parseArgs(args: []const []const u8) Parsed {
    var parsed: Parsed = .install;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return .help;
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) return .version;
        if (std.mem.eql(u8, arg, "--check") or std.mem.eql(u8, arg, "-c")) {
            parsed = .check;
        } else {
            return .{ .unknown = arg };
        }
    }
    return parsed;
}

/// The three words this subcommand reads, and the two spellings of each, so a
/// misspelling is answered with the flag rather than left to the reader to find.
/// The list is written out rather than built from `parseArgs` for the reason the
/// agent's is: this is the one line a reader sees when they typed a flag wrong,
/// and a name spelled here has to be the name they should type. The test below
/// holds the two together.
const known_words = [_][]const u8{ "--check", "-c", "--help", "-h", "--version", "-V" };

/// A word this subcommand has no flag for, naming the one it is closest to when
/// there is one. Same rule and same wording as the agent's, so a reader who has
/// mistyped one flag does not have to learn two error messages.
fn unknownArgument(arena: std.mem.Allocator, arg: []const u8) []const u8 {
    const shown = quoteUntrusted(arena, arg);
    const near = net.nearestFlag(shown, &known_words) orelse
        return arena.print("unknown argument '{s}'", .{shown}) catch "unknown argument";
    return arena.print("unknown argument '{s}'; did you mean {s}?", .{ shown, near }) catch "unknown argument";
}

/// The subcommand's usage text on stdout, for `microagent update --help` and
/// for `microagent help update`, so both spellings print one text. False when
/// stdout refused it for any reason but a broken pipe -- the reader who read
/// a few lines and left costs nothing, a full disk does -- so the caller
/// exits 1 rather than 0 over text that never arrived.
pub fn printUsage(io: std.Io) bool {
    if (net.writeOutBestEffort(io, usage_text)) return true;
    say(io, "microagent update: could not write to stdout", .{});
    if (clispec.jsonMode()) clispec.writeError(io, "failure", "could not write to stdout", "");
    return false;
}

/// Subcommand entry, called by main with the arguments after `update`.
/// Returns the process exit code.
pub fn run(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    env: *std.process.Environ.Map,
    args: []const []const u8,
) u8 {
    const check_only = switch (parseArgs(args)) {
        .help => return if (printUsage(io)) 0 else 1,
        .version => {
            if (clispec.jsonMode()) {
                clispec.writeVersion(io) catch |err| {
                    if (err == error.BrokenPipe) return 0;
                    return fail(io, "could not write the version", .{});
                };
            } else {
                if (!net.writeOutBestEffort(io, clispec.version_line))
                    return fail(io, "could not write the version", .{});
            }
            return 0;
        },
        .unknown => |arg| {
            const msg = unknownArgument(arena, arg);
            if (clispec.jsonMode()) {
                clispec.writeError(io, "usage", msg, "microagent update --help");
            } else {
                say(io, "microagent update: {s}", .{msg});
                net.writeErr(io, usage_text);
            }
            return 2;
        },
        .check => true,
        .install => false,
    };

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    net.loadCaBundle(&client, io, gpa, net.caBundlePath(env), arena);
    const bearer = switch (githubBearer(arena, env) catch
        return fail(io, "the GITHUB_TOKEN could not be held for the request; the release is fetched anonymously", .{})) {
        .bearer => |b| b,
        .absent => null,
        .malformed => blk: {
            say(io, "microagent update: GITHUB_TOKEN holds a control character that cannot go in a header; the release is fetched anonymously", .{});
            break :blk null;
        },
    };

    const body = fetch(io, &client, arena, "the latest release of " ++ default_repo, release_api_url, bearer, max_api_bytes) orelse return 1;
    const rel = parseRelease(arena, body) catch |err|
        return fail(io, "the latest release of " ++ default_repo ++ " could not be read ({s})", .{@errorName(err)});
    if (!trustedGithubUrl(rel.page)) return fail(io, "refusing to install unverified binary", .{});

    const tag = quoteUntrusted(arena, rel.tag);
    // Parse each side once and compare the results: the run used to re-parse
    // the tag (and the running version) here after `compareVersions` had
    // already parsed both, so the same strings were split and parsed three
    // times to answer three questions that two parses answer.
    const running_parsed = parseVersion(version);
    const tag_parsed = parseVersion(rel.tag);
    const order: std.math.Order = if (running_parsed) |a| (if (tag_parsed) |b| compareParsed(a, b) else .eq) else .eq;
    const current = sameRelease(version, rel.tag);
    // A tag that is not a version triple cannot be ordered against the running
    // build, so the message above says so and nothing is installed from it: an
    // unversioned asset published under such a tag is not a release, and a run
    // that replaced the binary with it said the running build was older.
    const tag_is_version = tag_parsed != null;
    // `compareVersions` reads a missing component as 0, so `0.1` and `v0.1.0`
    // are the same release spelled two ways and a build suffix a tag does not
    // carry compares equal to the triple. Installing over either would download
    // the bytes already running, so those end here with the equal spelling does.
    // It is separate from `current` because that one compares the two names
    // themselves, and a name `parseVersion` cannot read reaches `.eq` without
    // anything to say about the release but that it could not be compared.
    const same_version = order == .eq and running_parsed != null and tag_is_version;
    switch (order) {
        .eq => if (current or same_version)
            say(io, "{s} {s} is current (latest release: {s})", .{ tool_name, version, tag })
        else
            say(io, "{s} {s} is not the latest release ({s}), which is not a version this run can compare against", .{ tool_name, version, tag }),
        .gt => say(io, "{s} is newer than the latest release ({s}); nothing to install", .{ version, tag }),
        .lt => say(io, "New release: {s} (running {s})", .{ tag, version }),
    }
    const relation: []const u8 = if (order == .gt)
        "newer"
    else if (order == .lt)
        "older"
    else if (current or same_version)
        "current"
    else
        "incomparable";
    const is_current = std.mem.eql(u8, relation, "current");

    if (check_only or current or same_version or order == .gt) {
        if (clispec.jsonMode()) {
            clispec.writeUpdateStatus(io, arena, .{
                .tag = rel.tag,
                .page = rel.page,
                .running = version,
                .relation = relation,
                .current = is_current,
                .changed = false,
                .path = null,
            }) catch |err| return fail(io, "could not write the status to stdout ({s})", .{@errorName(err)});
        } else if (check_only) writeLine(io, arena, quoteUntrusted(arena, rel.page)) catch |err|
            return fail(io, "could not write the release page to stdout ({s})", .{@errorName(err)});
        return 0;
    }
    if (!tag_is_version) {
        if (clispec.jsonMode()) {
            clispec.writeUpdateStatus(io, arena, .{
                .tag = rel.tag,
                .page = rel.page,
                .running = version,
                .relation = relation,
                .current = false,
                .changed = false,
                .path = null,
            }) catch |err| return fail(io, "could not write the status to stdout ({s})", .{@errorName(err)});
        }
        return 0;
    }

    const asset_name = assetName(arena, rel.tag, builtin.target.cpu.arch, builtin.target.os.tag) catch
        return fail(io, "out of memory", .{});
    const side_name = arena.print("{s}.sha256", .{asset_name}) catch
        return fail(io, "out of memory", .{});
    const shown_asset = quoteUntrusted(arena, asset_name);

    const urls = assetUrls(rel, asset_name, side_name);
    const asset_url = urls.asset orelse
        return fail(io, "missing release asset {s}; the binary was not replaced", .{shown_asset});
    const side_url = urls.sidecar orelse
        return fail(io, "missing checksum sidecar for {s}; the binary was not replaced", .{shown_asset});
    if (!trustedGithubUrl(asset_url) or !trustedGithubUrl(side_url))
        return fail(io, "refusing to install unverified binary", .{});

    // The small sidecar first: a release without a usable one costs no asset download.
    const side_what = arena.print("the checksum sidecar for {s}", .{shown_asset}) catch
        return fail(io, "out of memory", .{});
    const sidecar = fetch(io, &client, arena, side_what, side_url, bearer, max_sidecar_bytes) orelse return 1;
    const asset = fetch(io, &client, gpa, shown_asset, asset_url, bearer, max_asset_bytes) orelse return 1;
    defer gpa.free(asset);

    const exe = std.process.executablePathAlloc(io, arena) catch |err|
        return fail(io, "could not locate the running binary ({s})", .{@errorName(err)});
    const shown_exe = chat.safeTextAll(arena, exe);
    installIfVerified(io, exe, asset, sidecar, asset_name) catch |err| return switch (err) {
        error.ChecksumMismatch => fail(io, "checksum mismatch; refusing to install unverified binary", .{}),
        else => fail(io, "could not replace {s} ({s}); the binary was not replaced", .{ shown_exe, @errorName(err) }),
    };
    if (clispec.jsonMode()) {
        clispec.writeUpdateStatus(io, arena, .{
            .tag = rel.tag,
            .page = rel.page,
            .running = version,
            .relation = relation,
            .current = false,
            .changed = true,
            .path = exe,
        }) catch |err| return fail(io, "{s} was installed, but the status could not be written to stdout ({s})", .{ shown_exe, @errorName(err) });
    } else {
        const line = arena.print("Installed {s} to {s} (previous kept at {s}{s})", .{ tag, shown_exe, shown_exe, prev_binary_suffix }) catch
            return fail(io, "{s} was installed", .{shown_exe});
        writeLine(io, arena, line) catch |err|
            return fail(io, "{s} was installed, but the install line could not be written to stdout ({s})", .{ shown_exe, @errorName(err) });
    }
    return 0;
}

fn writeLine(io: std.Io, arena: std.mem.Allocator, line: []const u8) !void {
    try net.writeOut(io, try arena.print("{s}\n", .{line}));
}

const abc_sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
const asset_base = "microagent-v0.1.0-x86_64-linux-musl";

test "update: a v-prefixed tag equals the running version exactly" {
    try std.testing.expect(sameRelease("0.1.0", "v0.1.0"));
    try std.testing.expect(sameRelease("v0.1.0", "0.1.0"));
    try std.testing.expect(sameRelease("0.1.10", "v0.1.10"));
    try std.testing.expect(!sameRelease("0.1.0", "v0.1.0.1"));
    try std.testing.expect(!sameRelease("0.1.1", "v0.1.10"));
    try std.testing.expect(!sameRelease("0.1.0", "vv0.1.0"));
}

test "update: asset names are the four the release matrix publishes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("microagent-v0.1.0-x86_64-linux-musl", try assetName(arena, "v0.1.0", .x86_64, .linux));
    try std.testing.expectEqualStrings("microagent-v0.1.0-aarch64-linux-musl", try assetName(arena, "v0.1.0", .aarch64, .linux));
    try std.testing.expectEqualStrings("microagent-v0.1.0-x86_64-macos", try assetName(arena, "v0.1.0", .x86_64, .macos));
    try std.testing.expectEqualStrings("microagent-v0.1.0-aarch64-macos", try assetName(arena, "v0.1.0", .aarch64, .macos));
}

test "update: only a github host is fetched from, however the url spells it" {
    try std.testing.expect(trustedGithubUrl("https://github.com/maci0/microagent/releases/tag/v0.1.0"));
    try std.testing.expect(trustedGithubUrl("https://api.github.com/repos/maci0/microagent/releases/latest"));
    try std.testing.expect(trustedGithubUrl("https://release-assets.githubusercontent.com/microagent"));
    try std.testing.expect(trustedGithubUrl("HTTPS://GITHUB.COM/maci0/microagent"));
    try std.testing.expect(trustedGithubUrl("https://Release-Assets.GitHubUserContent.com/x"));
    try std.testing.expect(trustedGithubUrl("https://codeload.github.com/x"));
    try std.testing.expect(trustedGithubUrl("https://github.com:443/maci0/microagent"));
    try std.testing.expect(trustedGithubUrl("https://api.github.com:8443/x"));
    try std.testing.expect(trustedGithubUrl("https://github.com:65535/x"));
    try std.testing.expect(trustedGithubUrl("https://github.com:0443/x"));

    // The bare githubusercontent.com is not trusted, only its subdomains.
    for ([_][]const u8{
        "https://githubusercontent.com/x",
        "https://evil.githubusercontent.com.evil.com/x",
        "https://github.com.evil.com/maci0/microagent",
        // A byte above ASCII is not a letter DNS folds, so a label holding one
        // is not a subdomain of github.com and the asset it names is not one
        // this binary fetched from GitHub.
        "https://\xc3\x85.github.com/x",
        "https://evil\xc3\x85.github.com/x",
        "https://\xc3\x85.githubusercontent.com/x",
        "https://objects.githubusercontent.com.evil.com/x",
        "https://notgithub.com/x",
        "https://github.co/x",
        "https://example.com/microagent",
        "http://github.com/x",
        "//github.com/x",
        "github.com/x",
        "",
        "https://",
        "https:///maci0/microagent",
        "https://github.com:/x",
        "https://github.com:0/x",
        "https://github.com:0000/x",
        "https://github.com:65536/x",
        "https://github.com:99999999999999999999/x",
        "https://github.com:443abc/x",
        "https://github.com:443@evil.com/x",
        "https://user@github.com/x",
        "https://user:pass@github.com/x",
        "https://github.com\\@evil.com/x",
        "https://github.com x",
        "https://github.com\tx",
        "https://github.com\n/x",
        "https://github.com/x\r\nHost: evil.example",
        "https://github.com/x\nHost: evil.example",
    }) |url| {
        if (trustedGithubUrl(url)) {
            std.debug.print("trusted an untrusted url: {s}\n", .{url});
            return error.TestUnexpectedResult;
        }
    }

    // A host at the DNS ceiling is read, one byte past it is refused.
    const suffix = ".github.com";
    var host: [max_host_len + 1]u8 = undefined;
    @memset(host[0 .. max_host_len - suffix.len], 'a');
    @memcpy(host[max_host_len - suffix.len .. max_host_len], suffix);
    var url_buf: [max_host_len + 16]u8 = undefined;
    try std.testing.expect(trustedGithubUrl(try std.mem.print(&url_buf, "https://{s}/x", .{host[0..max_host_len]})));
    host[max_host_len] = 'a';
    try std.testing.expect(!trustedGithubUrl(try std.mem.print(&url_buf, "https://{s}/x", .{host[0 .. max_host_len + 1]})));
}

// The trailing labels of a host, read one at a time rather than matched as a
// suffix, so the oracle the harness below uses is a second reading of "a github
// host" and not the one `hostTrusted` happens to implement. A host the install
// accepts is `github.com` itself, or a name in front of `github.com` or
// `githubusercontent.com`: the bare `githubusercontent.com` is not one of
// them, which is the case a suffix match is most likely to lose.
fn githubHostByLabels(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "github.com")) return true;
    // `*.github.com`: at least one label in front of `github` `com`.
    // `*.githubusercontent.com`: at least one in front of `githubusercontent` `com`.
    // DNS folds the 26 ASCII letters and nothing else, so a label holding a
    // byte above ASCII is a different name: `Å.github.com` is not a subdomain
    // of `github.com`, and a check that reads it as one trusts a host the
    // resolver does not send to GitHub.
    var labels = std.mem.splitBackwardsScalar(u8, host, '.');
    const last = labels.next() orelse return false;
    if (!asciiDnsLabel(last, "com")) return false;
    const owner = labels.next() orelse return false;
    if (asciiDnsLabel(owner, "github")) return labels.next() != null;
    if (!asciiDnsLabel(owner, "githubusercontent")) return false;
    return labels.next() != null;
}

/// Whether `label` is exactly `want`, folded the way DNS folds a label: the 26
/// ASCII letters, and a byte above ASCII is a different character rather than a
/// letter in another case.
fn asciiDnsLabel(label: []const u8, want: []const u8) bool {
    if (label.len != want.len) return false;
    for (label, want) |got, expected| {
        if (got > 0x7f) return false;
        if (std.ascii.toLower(got) != expected) return false;
    }
    return true;
}

// The url a release body spells is the second half of the trust chain:
// `parseRelease` reads `browser_download_url` and `html_url` out of a body from
// the API, and what those bytes say is what decides whether a binary is
// downloaded and installed over the running one. A host check that answers
// true for a url the HTTP client would send somewhere else is the one bug in
// this file that ends with somebody else's binary running as this one, so the
// check is fuzzed rather than left to the table above: that table can only hold
// the spellings somebody already thought of, and this reads a host out of a
// string, where a string has more spellings than a list of them.
//
// The assertions are the properties the install path relies on, and each is one
// a crash would not show. `std.testing.fuzz` runs this corpus on every `zig
// build test`, and through the fuzzer's mutations when the test binary is built
// in fuzz mode.
const trusted_url_corpus = [_][]const u8{
    "",
    "https://github.com/maci0/microagent/releases/tag/v0.1.0",
    "https://api.github.com/repos/maci0/microagent/releases/latest",
    "https://release-assets.githubusercontent.com/microagent",
    "https://objects.githubusercontent.com/x",
    "https://codeload.github.com/x",
    "HTTPS://GITHUB.COM/maci0/microagent",
    "HttPs://GitHub.CoM/x",
    "https://github.com:443/maci0/microagent",
    "https://api.github.com:8443/x",
    "https://github.com:/x",
    "https://github.com:443abc/x",
    "https://github.com:0/x",
    "https://github.com:65535/x",
    "https://github.com:65536/x",
    "https://github.com:99999999999999999999/x",
    "https://github.com.evil.com/x",
    "https://evil.githubusercontent.com.evil.com/x",
    "https://githubusercontent.com/x",
    "https://notgithub.com/x",
    "https://github.co/x",
    "https://github.commmm/x",
    "https://xgithub.com/x",
    "https://github.com\\@evil.com/x",
    "https://github.com\\.evil.com/x",
    "https://user@github.com/x",
    "https://user:pass@github.com/x",
    "https://user@api.github.com/x",
    "https://user@release-assets.githubusercontent.com/x",
    "https://x@github.com:443@evil.com/x",
    "https://@github.com/x",
    "https://github.com@evil.com/x",
    "https://github.com x",
    "https://github.com\tx",
    "https://github.com\n/x",
    "https://github.com/x\r\nHost: evil.example",
    "https://github.com/x\nHost: evil.example",
    "https://\ngithub.com/x",
    "https://github.com\r/x",
    "http://github.com/x",
    "//github.com/x",
    "github.com/x",
    "/github.com/x",
    "https:/github.com/x",
    "https:github.com/x",
    "https//github.com/x",
    "httpsx://github.com/x",
    "://github.com/x",
    "https://",
    "https:///maci0/microagent",
    "https://github.com",
    "https://github.com/",
    "https://github.com?x=1",
    "https://github.com#f",
    "https://github.com:443?x=1",
    "https://.github.com/x",
    "https://github.com./x",
    "https://GITHUB.COM/x",
    "https://github.com/%2e%2e/x",
    "https://github.com/../x",
    "https://\x00github.com/x",
    "https://github.com\x00/x",
    "https://github.com/日/x",
    "https://xn--github.com/x",
    "https://github.com." ++ chat.repeat(300, "a").*,
    "https://" ++ chat.repeat(300, "a").* ++ ".github.com/x",
};

test "update: fuzz: a url is trusted only for the host and the scheme it names" {
    try std.testing.fuzz({}, fuzzTrustedUrl, .{ .corpus = &trusted_url_corpus });

    // Both answers are reachable, or every assertion below is vacuous: a
    // harness whose seeds all take one branch proves nothing about the other.
    try std.testing.expect(trustedGithubUrl("https://github.com/maci0/microagent/releases/tag/v0.1.0"));
    try std.testing.expect(!trustedGithubUrl("https://github.com.evil.com/x"));
}

fn fuzzTrustedUrl(_: void, smith: *std.testing.Smith) !void {
    var raw: [2 * 1024]u8 = undefined;
    const url: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];

    const trusted = trustedGithubUrl(url);

    // The answer is the same every time, because the check reads only its
    // argument: one run asks about three urls out of one release body, and a
    // check that answered differently for two of them would be one holding
    // state between them.
    try std.testing.expectEqual(trusted, trustedGithubUrl(url));

    if (!trusted) return;

    // A trusted url is sent as a request line and as header values, so no byte
    // of one ends a line: the same rule the API key and an MCP server's key are
    // held to, on the one url an attacker writes.
    try std.testing.expect(!net.hasHeaderControlBytes(url));
    try std.testing.expect(std.ascii.startsWithIgnoreCase(url, "https://"));

    // The host the check read is the host the request will name, and it has to
    // be a host the answer is allowed to name. This is the assertion a bypass
    // breaks, and its oracle is `githubHostByLabels` above rather than
    // `hostTrusted`, so two copies of the same mistake cannot agree.
    const rest = url["https://".len..];
    const slash = std.mem.findScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    var host = authority;
    if (std.mem.findScalar(u8, host, ':')) |colon| {
        // A trusted url's port, when it spells one, is a connectable TCP
        // port: 1..=65535, read with the same early cap the check uses so
        // a mutation cannot overflow the oracle either.
        const port = host[colon + 1 ..];
        var value: u32 = 0;
        for (port) |c| {
            if (!std.ascii.isDigit(c)) return error.TestUnexpectedResult;
            value = value * 10 + (c - '0');
            if (value > 65535) return error.TestUnexpectedResult;
        }
        try std.testing.expect(value != 0);
        host = host[0..colon];
    }
    if (!githubHostByLabels(host)) {
        std.debug.print("\ntrusted a url whose host is '{s}': {s}\n", .{ host, url });
        return error.TestUnexpectedResult;
    }

    // The userinfo and the backslash are the two ways a url names one host and
    // reaches another, so what is left before the host is `https://` and
    // nothing else.
    try std.testing.expect(std.mem.indexOfAny(u8, authority, "@\\ \t\r\n") == null);
    // A port is digits, and the request names it after the host: a trusted url
    // whose port is not a number is one this check and the HTTP client read
    // differently.
    if (std.mem.findScalar(u8, authority, ':')) |colon| {
        const port = authority[colon + 1 ..];
        try std.testing.expect(port.len > 0);
        for (port) |c| try std.testing.expect(std.ascii.isDigit(c));
    }
}

test "update: the command line reads --check, -h and -V, and refuses the rest" {
    try std.testing.expect(parseArgs(&.{}) == .install);
    try std.testing.expect(parseArgs(&.{"--check"}) == .check);
    try std.testing.expect(parseArgs(&.{ "-c", "--check" }) == .check);
    try std.testing.expect(parseArgs(&.{ "--check", "--help" }) == .help);
    try std.testing.expect(parseArgs(&.{"-h"}) == .help);
    try std.testing.expect(parseArgs(&.{"-V"}) == .version);
    try std.testing.expect(parseArgs(&.{"--version"}) == .version);
    for ([_][]const []const u8{ &.{"--nope"}, &.{"help"}, &.{"--repo=you/x"}, &.{"--"}, &.{ "--check", "extra" } }) |args| {
        try std.testing.expect(parseArgs(args) == .unknown);
    }
    try std.testing.expectEqualStrings("--nope", parseArgs(&.{ "--check", "--nope" }).unknown);
}

test "update: a misspelled flag names the one it is closest to" {
    // The same rule and the same wording as the agent's, so a reader who has
    // mistyped one flag does not have to learn two error messages. A word far
    // from every flag is left without a suggestion: `--nope` is three
    // substitutions from `--check` and naming it sends a reader nowhere.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("unknown argument '--chek'; did you mean --check?", unknownArgument(arena, "--chek"));
    try std.testing.expectEqualStrings("unknown argument '--hep'; did you mean --help?", unknownArgument(arena, "--hep"));
    // A short flag is one or two letters, so there is no misspelling of one far
    // enough from it to be worth naming, and `-chek` gets no suggestion rather
    // than the `--check` whose letters it is missing.
    try std.testing.expectEqualStrings("unknown argument '-chek'", unknownArgument(arena, "-chek"));
    try std.testing.expectEqualStrings("unknown argument '--nope'", unknownArgument(arena, "--nope"));
    try std.testing.expectEqualStrings("unknown argument 'x'", unknownArgument(arena, "x"));
}

// The drift this names is a flag added to `parseArgs` and not to `known_words`,
// so the check is driven from the parser rather than from the list: iterating
// `known_words` against a hand copy of itself can only fail if the list is
// edited, and passes untouched for the edit it exists to catch. The parser's
// own flag literals are read out of its source at compile time, so a seventh
// flag is compared against a list that did not grow.
test "update: every flag the parser reads is one a misspelling can be answered from" {
    const source = @embedFile("update.zig");
    const start = std.mem.indexOf(u8, source, "fn parseArgs(") orelse return error.TestUnexpectedResult;
    const body = source[start..];
    const end = std.mem.indexOf(u8, body, "\n}\n") orelse return error.TestUnexpectedResult;
    const parser = body[0..end];

    var read: usize = 0;
    var flags_read: usize = 0;
    while (std.mem.indexOfPos(u8, parser, read, "\"")) |open| {
        const close = std.mem.indexOfPos(u8, parser, open + 1, "\"") orelse break;
        const word = parser[open + 1 .. close];
        read = close + 1;
        if (word.len < 2 or word[0] != '-') continue;
        var listed = false;
        for (known_words) |known| {
            if (std.mem.eql(u8, known, word)) listed = true;
        }
        if (!listed) {
            std.debug.print("\n{s} is a flag parseArgs reads and known_words does not carry\n", .{word});
            return error.TestUnexpectedResult;
        }
        flags_read += 1;
    }
    // The scan found something, or it found nothing and the guard is vacuous:
    // the parser's body is six literals and this count is what proves the
    // window above is the parser's and not an empty slice of the file.
    try std.testing.expectEqual(@as(usize, 6), flags_read);

    // The other direction: a word the parser answers for that a reader would
    // never be told about is a word `known_words` invented.
    for (known_words) |word| {
        const parsed = parseArgs(&.{word});
        if (parsed == .unknown) {
            std.debug.print("\n{s} is in known_words and no flag of parseArgs reads it\n", .{word});
            return error.TestUnexpectedResult;
        }
    }
}

const args_corpus = [_][]const u8{
    "",
    " ",
    "-",
    "--",
    "-h",
    "--help",
    "help",
    "-V",
    "--version",
    "-c",
    "--check",
    "--check --help",
    "-c -V",
    "--check --check",
    "--check extra",
    "--repo you/microagent",
    "--nope",
    "\u{0}\u{1}\u{7f}",
    "--\u{65e5}\u{8a00}",
    "\xff\xfe",
    chat.repeat(200, "a"),
};

/// Whether the first word that is not a check flag is one of the two spellings
/// of the flag asked for. `parseArgs` returns at that word, so a run that
/// answers `.help` or `.version` has one, and it is the one that decided it.
fn isFirstNonCheck(words: []const []const u8, short: []const u8, long: []const u8) bool {
    for (words) |w| {
        if (std.mem.eql(u8, w, "--check") or std.mem.eql(u8, w, "-c")) continue;
        return std.mem.eql(u8, w, short) or std.mem.eql(u8, w, long);
    }
    return false;
}

test "update: fuzz: a fuzzed command line is read as flags or quoted as unknown" {
    try std.testing.fuzz({}, fuzzArgs, .{ .corpus = &args_corpus });
}

fn fuzzArgs(_: void, smith: *std.testing.Smith) !void {
    var raw: [8 * 1024]u8 = undefined;
    const text = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];
    // One word per run of blanks, up to the array: a parser is handed arguments
    // rather than one opaque word.
    var argv: [64][]const u8 = undefined;
    var split = std.mem.tokenizeAny(u8, text, " \t\n");
    var n: usize = 0;
    while (n < argv.len) : (n += 1) argv[n] = split.next() orelse break;
    const words = argv[0..n];

    switch (parseArgs(words)) {
        .install => try std.testing.expectEqual(@as(usize, 0), words.len),
        .check => for (words) |w| {
            try std.testing.expect(std.mem.eql(u8, w, "-c") or std.mem.eql(u8, w, "--check"));
        },
        // A help or a version is reached only by the exact word that asks for
        // it: the parser returns at the first word that is not a check flag,
        // and that word has to be the one asking. A parser answering either to
        // arbitrary bytes would pass without these.
        .help => try std.testing.expect(isFirstNonCheck(words, "-h", "--help")),
        .version => try std.testing.expect(isFirstNonCheck(words, "-V", "--version")),
        .unknown => |arg| {
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const quoted = quoteUntrusted(arena_state.allocator(), arg);
            try std.testing.expect(quoted.len <= net.quoted_value_bytes);
            try std.testing.expect(std.unicode.utf8ValidateSlice(quoted));
            for (quoted) |c| try std.testing.expect(c >= 0x20 and c != 0x7f);
        },
    }
}

test "update: a build ahead of the latest release is not downgraded" {
    try std.testing.expectEqual(std.math.Order.lt, compareVersions("0.1.0", "v0.2.0"));
    try std.testing.expectEqual(std.math.Order.gt, compareVersions("0.2.0", "v0.1.1"));
    try std.testing.expectEqual(std.math.Order.gt, compareVersions("1.0.0", "v0.9.9"));
    try std.testing.expectEqual(std.math.Order.eq, compareVersions("0.1.0", "v0.1.0"));
    try std.testing.expectEqual(std.math.Order.eq, compareVersions("0.1", "v0.1.0"));
    // A pre-release sorts below its own triple, dotted suffixes included.
    try std.testing.expectEqual(std.math.Order.gt, compareVersions("0.2.0-rc1", "v0.1.1"));
    try std.testing.expectEqual(std.math.Order.lt, compareVersions("0.1.0", "v0.2.0-rc1"));
    try std.testing.expectEqual(std.math.Order.gt, compareVersions("0.2.0", "v0.2.0-rc1"));
    try std.testing.expectEqual(std.math.Order.lt, compareVersions("v0.2.0-rc1", "0.2.0"));
    try std.testing.expectEqual(std.math.Order.gt, compareVersions("0.3.0", "v0.2.0-rc.1"));
    try std.testing.expectEqual(std.math.Order.gt, compareVersions("0.2.0", "v0.2.0-rc.1"));
    try std.testing.expectEqual(std.math.Order.eq, compareVersions("0.2.0", "v0.2.0+build.1"));
    // A tag that is not a version carries no order.
    try std.testing.expectEqual(std.math.Order.eq, compareVersions("0.2.0", "nightly"));
    try std.testing.expectEqual(std.math.Order.eq, compareVersions("0.2.0", "v0.1.x"));
    try std.testing.expectEqual(std.math.Order.eq, compareVersions("0.2.0", "v1.2.3.4"));
    // An underscore or a sign is not a digit: `v1_0.0.0` is not 10.0.0, so
    // it carries no order against a running 9.0.0 either, and a component
    // past `u64` is still refused rather than wrapping onto a small one.
    try std.testing.expectEqual(std.math.Order.eq, compareVersions("9.0.0", "v1_0.0.0"));
    try std.testing.expectEqual(std.math.Order.eq, compareVersions("0.2.0", "v18446744073709551616.0.0"));
    try std.testing.expect(parseVersion("v1_0.0.0") == null);
    try std.testing.expect(parseVersion("v18446744073709551615.0.0") != null);
}

// The spellings a GitHub tag really carries, plus the ones that are not a
// version at all: the `v` prefix, a missing component, a `-pre` and a `+build`
// suffix, four components, a component too large for `u64`, and the names a
// release is tagged with instead. `std.testing.fuzz` runs this corpus on every
// `zig build test`, and through the fuzzer's mutations when the test binary is
// built in fuzz mode.
const version_corpus = [_][]const u8{
    "0.1.0\x00v0.2.0",
    "1.0.0\x00v0.9.9",
    "0.2.0-rc1\x00v0.1.1",
    "0.2.0\x00v0.2.0-rc1",
    "0.2.0\x00v0.2.0+build.1",
    "0.1\x00v0.1.0",
    "0.2.0\x00nightly",
    "0.2.0\x00v1.2.3.4",
    "0.2.0\x00v0.1.x",
    "0.2.0\x00v-",
    "0.2.0\x00v..",
    "0.2.0\x00v1.2.99999999999999999999999",
    "0.2.0\x00v99999999999999999999999999999.0.0",
    "0.2.0\x00v18446744073709551616.0.0",
    "0.2.0\x00v18446744073709551615.0.0",
    "0.2.0\x00v1.2.3-",
    "0.2.0\x00v+",
    "0.2.0\x00v1.2.3+",
    "vv1.2.3\x00v1.2.3",
    "\x00",
    "v1.0.0\x00v1.0.0-rc",
    "1.2.3\x00v2.0.0-alpha.1+build.7",
};

test "update: fuzz: a tag and a running version order the way their triples read" {
    try std.testing.fuzz({}, fuzzVersion, .{ .corpus = &version_corpus });
}

fn flip(o: std.math.Order) std.math.Order {
    return switch (o) {
        .lt => .gt,
        .eq => .eq,
        .gt => .lt,
    };
}

/// The running build against a tag the GitHub API chose, which is the one
/// decision that decides whether a binary is replaced. The assertions are the
/// order the caller relies on rather than a crash: a comparison that is not
/// antisymmetric, or that reports a version as below itself, would replace a
/// good binary with an old one or hold one forever, and neither shows up as a
/// failure anywhere else.
fn fuzzVersion(_: void, smith: *std.testing.Smith) !void {
    var raw: [512]u8 = undefined;
    const bytes: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];
    // Two versions from one seed, so a mutation reaches either side. A nul
    // separates them because no version reads it and it cannot appear inside
    // one; a seed with none is one version against itself.
    const nul = std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len;
    const running = bytes[0..nul];
    const tag = bytes[@min(nul + 1, bytes.len)..];

    const order = compareVersions(running, tag);
    // Antisymmetry: the same pair read the other way round is the other order,
    // and the same pair read the same way is the same answer.
    const flipped = compareVersions(tag, running);
    try std.testing.expectEqual(order, flip(flipped));
    try std.testing.expectEqual(order, compareVersions(running, tag));
    // Nothing is below itself, whatever it spells. This is the one that a
    // pre-release flag read off the wrong byte of the tag would break.
    try std.testing.expectEqual(std.math.Order.eq, compareVersions(running, running));
    try std.testing.expectEqual(std.math.Order.eq, compareVersions(tag, tag));

    const a = parseVersion(running) orelse return;
    const b = parseVersion(tag) orelse return;
    // Two versions that agree on every component and on whether they are a
    // pre-release are the same release, so the dotted suffixes and the build
    // metadata cannot decide anything.
    if (std.mem.eql(u64, &a.triple, &b.triple) and a.prerelease == b.prerelease)
        try std.testing.expectEqual(std.math.Order.eq, order);
    // The order follows the first component that differs and nothing after it,
    // which is what keeps a long suffix from reordering a pair the triple
    // already decided.
    for (a.triple, b.triple) |an, bn| {
        if (an == bn) continue;
        try std.testing.expectEqual(if (an < bn) std.math.Order.lt else std.math.Order.gt, order);
        break;
    }
    // The pre-release flag is read off the spelling and not off a second
    // parse of the same bytes, which is the only way a wrong `-`/`+` cut, or a
    // flag that never got set, shows up here rather than as a release that
    // replaces itself forever.
    try std.testing.expectEqual(spelledPrerelease(running), a.prerelease);
    try std.testing.expectEqual(spelledPrerelease(tag), b.prerelease);
    // And a pre-release sorts below the final build carrying the same triple.
    if (a.prerelease) {
        var buf: [64]u8 = undefined;
        const final = try std.mem.print(&buf, "{d}.{d}.{d}", .{ a.triple[0], a.triple[1], a.triple[2] });
        try std.testing.expectEqual(std.math.Order.lt, compareVersions(running, final));
    }
    // A `+build` suffix is not a pre-release, so a build tagged with one is the
    // same release as the same triple without it, and the suffix cannot demote a
    // final build the way a `-` suffix does.
    const plus_at = std.mem.indexOfScalar(u8, bareVersion(running), '+') orelse return;
    const without = bareVersion(running)[0..plus_at];
    const stripped = parseVersion(without) orelse return;
    try std.testing.expectEqual(stripped.prerelease, a.prerelease);
    try std.testing.expectEqual(std.math.Order.eq, compareVersions(running, without));
}

/// The spelling that marks a pre-release: a `-` that ends the triple, before
/// any `+`. Whether `parseVersion` agrees is the caller's reading of the same
/// bytes, so the harness checks it against this and not against itself.
fn spelledPrerelease(v: []const u8) bool {
    const bare = bareVersion(v);
    const dash = std.mem.indexOfScalar(u8, bare, '-') orelse return false;
    const plus = std.mem.indexOfScalar(u8, bare, '+') orelse return true;
    return dash < plus;
}

test "update: the GitHub token is trimmed, and an empty one is no token" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try std.testing.expect((try githubBearer(arena, &env)) == .absent);
    try env.put("GITHUB_TOKEN", "ghp_abc123\n");
    try std.testing.expectEqualStrings("Bearer ghp_abc123", (try githubBearer(arena, &env)).bearer);
    try env.put("GITHUB_TOKEN", "  ");
    try std.testing.expect((try githubBearer(arena, &env)) == .absent);
    // A token copied out of a page ends in a Unicode space the ASCII set
    // leaves on: it is not a control, so it rode into the Authorization
    // line and every request was refused with the token looking right.
    try env.put("GITHUB_TOKEN", "\u{00a0}ghp_abc123\u{3000}");
    try std.testing.expectEqualStrings("Bearer ghp_abc123", (try githubBearer(arena, &env)).bearer);
    try env.put("GITHUB_TOKEN", "\u{00a0}");
    try std.testing.expect((try githubBearer(arena, &env)) == .absent);
    // Set and not blank, but a control character inside it cannot go in an
    // Authorization line: malformed, not absent, so the caller names it on
    // stderr instead of fetching anonymously in silence.
    try env.put("GITHUB_TOKEN", "ghp_a\r\nInjected: x");
    try std.testing.expect((try githubBearer(arena, &env)) == .malformed);
}

test "update: only the releases API carries the GitHub token" {
    const bearer: ?[]const u8 = "Bearer ghp_abc123";
    try std.testing.expectEqualStrings("Bearer ghp_abc123", bearerFor(release_api_url, bearer).?);
    try std.testing.expectEqualStrings("Bearer ghp_abc123", bearerFor("HTTPS://API.GITHUB.COM/repos/o/r", bearer).?);
    try std.testing.expect(bearerFor("https://github.com/maci0/microagent/releases/download/v0.2.0/" ++ asset_base, bearer) == null);
    try std.testing.expect(bearerFor("https://release-assets.githubusercontent.com/x", bearer) == null);
    try std.testing.expect(bearerFor("https://api.github.com.evil.com/repos/o/r", bearer) == null);
    try std.testing.expect(bearerFor("https://user@api.github.com/repos/o/r", bearer) == null);
    try std.testing.expect(bearerFor("https://api.github.com", bearer) == null);
    try std.testing.expect(bearerFor(release_api_url, null) == null);

    // The download is answered by a redirect: GitHub hands an asset a `302` to
    // the release CDN, so a path that stopped following one stopped updating.
    // The allowance is the one `std.http.Client.fetch` gives a request that
    // names none, pinned here because `exchange` now opens the request itself
    // and could name any number without this failing. The key rides in a
    // privileged header, which the client drops when the redirect names another
    // host, so following one does not replay `GITHUB_TOKEN` to the CDN.
    try std.testing.expectEqual(@as(u16, 3), default_redirects);
    try std.testing.expect(bearerFor("https://release-assets.githubusercontent.com/x", "Bearer t") == null);
    try std.testing.expect(bearerFor(release_api_url, "Bearer t") != null);
}

// The second half of the same trust chain, and the one that costs a secret
// rather than a binary: `bearerFor` decides whether a request carries the
// `GITHUB_TOKEN`, and the url it reads is the one a release body or a redirect
// wrote. A prefix check that answers true for a host the request will not go
// to is a token handed to whoever asked for it, so the check is fuzzed for the
// same reason `trustedGithubUrl` is and against the same oracle: the answer has
// to be the one a reader of the url would give, and not the one this check's
// own prefix literal happens to produce.
//
// The oracle is spelled out here rather than taken from the check. A url that
// is `https` and whose host is exactly `api.github.com` is the only one that
// may carry the token, so the harness reads the host out of the url the way the
// install does and compares. `std.testing.fuzz` runs this corpus on every `zig
// build test`, and through the fuzzer's mutations when the test binary is built
// in fuzz mode.
const bearer_url_corpus = [_][]const u8{
    "",
    "https://api.github.com/repos/o/r/releases/latest",
    "https://api.github.com/",
    "https://api.github.com",
    "HTTPS://API.GITHUB.COM/repos/o/r",
    "HttPs://Api.GitHub.Com/x",
    "https://API.GITHUB.COM/x",
    "https://api.github.com:443/x",
    "https://api.github.com:8443/x",
    "https://api.github.com./x",
    "https://api.github.com.evil.com/x",
    "https://api.github.com@evil.com/x",
    "https://user@api.github.com/x",
    "https://api.github.com\\@evil.com/x",
    "https://api.github.comevil.com/x",
    "https://evilapi.github.com/x",
    "https://x.api.github.com/x",
    "https://api.github.com\n/x",
    "https://api.github.com x",
    "https://api.github.com\t/x",
    "https://api.github.com\x00/x",
    "https://api.github.com/%0d%0aHost:evil",
    "http://api.github.com/x",
    "//api.github.com/x",
    "api.github.com/x",
    "https:/api.github.com/x",
    "https://github.com/maci0/microagent/releases/download/v0.2.0/x",
    "https://release-assets.githubusercontent.com/x",
    "https://codeload.github.com/x",
    "https://objects.githubusercontent.com/x",
    "https://api.github.com",
    "xhttps://api.github.com/x",
    " https://api.github.com/x",
    "https://api.github.com//x",
    "https://api.github.com/../x",
    "https://api.github.com/日",
};

test "update: fuzz: the token rides only to the api host, whatever the url spells" {
    try std.testing.fuzz({}, fuzzBearerFor, .{ .corpus = &bearer_url_corpus });

    // Both answers are reachable, or the assertions below prove nothing.
    try std.testing.expectEqualStrings("Bearer t", bearerFor("https://api.github.com/x", "Bearer t").?);
    try std.testing.expect(bearerFor("https://github.com/x", "Bearer t") == null);
}

fn fuzzBearerFor(_: void, smith: *std.testing.Smith) !void {
    var raw: [2 * 1024]u8 = undefined;
    const url: []const u8 = if (smith.in) |seed| seed else raw[0..smith.slice(&raw)];
    const bearer: ?[]const u8 = "Bearer ghp_example";

    const got = bearerFor(url, bearer);

    // The answer reads only its arguments, so the same call twice is the same
    // answer, and no token is the answer however the url is spelled.
    try std.testing.expectEqual(got != null, bearerFor(url, bearer) != null);
    try std.testing.expect(bearerFor(url, null) == null);

    // The oracle: a url is the API's only when it is `https`, when the host
    // before the first `/` is exactly `api.github.com`, and when there is a `/`
    // at all. Read here from the bytes rather than from the check's own
    // literal, so the two cannot be the same reading of the same bug.
    const rest = if (std.ascii.startsWithIgnoreCase(url, "https://")) url["https://".len..] else "";
    const slash = std.mem.indexOfScalar(u8, rest, '/');
    const host = if (slash) |at| rest[0..at] else "";
    const is_api = std.ascii.eqlIgnoreCase(host, "api.github.com") and slash != null;
    const want = if (is_api) bearer else null;
    if (got != null or want != null) {
        try std.testing.expectEqual(want, got);
    }

    // Whatever it decided, the value it handed over is the caller's own token
    // and not a copy, an extension, or a url spliced into it: a bearer that is
    // not the one that went in is a token this path invented.
    if (got) |b| try std.testing.expectEqualStrings("Bearer ghp_example", b);
}

test "update: checksum line is the published hex, two spaces, and the basename" {
    const sidecar = abc_sha ++ "  " ++ asset_base ++ "\n";
    try std.testing.expect(checksumMatches("abc", sidecar, asset_base));
    try std.testing.expect(!checksumMatches("abd", sidecar, asset_base));
    try std.testing.expect(!checksumMatches("abc", sidecar, "other"));
    try std.testing.expect(!checksumMatches("abc", abc_sha ++ " " ++ asset_base, asset_base));

    // CRLF, no line ending and upper-case hex still match.
    try std.testing.expect(checksumMatches("abc", abc_sha ++ "  " ++ asset_base ++ "\r\n", asset_base));
    try std.testing.expect(checksumMatches("abc", abc_sha ++ "  " ++ asset_base, asset_base));
    var upper: [abc_sha.len]u8 = undefined;
    for (abc_sha, 0..) |c, i| upper[i] = std.ascii.toUpper(c);
    try std.testing.expect(checksumMatches("abc", upper ++ "  " ++ asset_base ++ "\n", asset_base));

    // An empty sidecar, a trailing word, a missing separator and a name that
    // is a prefix or extension of the asset's do not match.
    try std.testing.expect(!checksumMatches("abc", "", asset_base));
    try std.testing.expect(!checksumMatches("abc", abc_sha ++ "  " ++ asset_base ++ " extra\n", asset_base));
    try std.testing.expect(!checksumMatches("abc", abc_sha ++ asset_base ++ "\n", asset_base));
    try std.testing.expect(!checksumMatches("abc", sidecar, asset_base[0 .. asset_base.len - 1]));
    try std.testing.expect(!checksumMatches("abc", sidecar, "x" ++ asset_base));
}

test "update: a release lists its assets by name, and their urls are checked" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body =
        \\{"tag_name":"v0.1.0","html_url":"https://github.com/maci0/microagent/releases/tag/v0.1.0","assets":[
        \\{"name":"microagent-v0.1.0-aarch64-macos","browser_download_url":"https://example.com/nope"},
        \\{"name":"microagent-v0.1.0-x86_64-linux-musl","browser_download_url":"https://github.com/maci0/microagent/releases/download/v0.1.0/microagent-v0.1.0-x86_64-linux-musl"}
        \\]}
    ;
    const rel = try parseRelease(arena, body);
    try std.testing.expectEqualStrings("v0.1.0", rel.tag);
    const name = try assetName(arena, rel.tag, .x86_64, .linux);
    try std.testing.expect(trustedGithubUrl(assetUrl(rel, name).?));
    try std.testing.expect(assetUrl(rel, "microagent-v0.1.0-no-such") == null);
    try std.testing.expect(!trustedGithubUrl(assetUrl(rel, "microagent-v0.1.0-aarch64-macos").?));
}

test "update: a malformed body and a failed allocation are not the same error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.MalformedRelease, parseRelease(arena, "not json at all"));
    try std.testing.expectError(error.MalformedRelease, parseRelease(arena, "[]"));
    try std.testing.expectError(error.MalformedRelease, parseRelease(arena, "{\"tag_name\":\"v1\",\"html_url\":\"x\",\"assets\":3}"));
    // A BOM ahead of the body is not content: the parser refuses the mark, so
    // a healthy release re-emitted through one read as malformed. A lone
    // surrogate is refused the same way, by the parser itself, rather than
    // reaching a value this program or a provider has to re-encode.
    const bommed = try std.mem.concat(arena, u8, &.{ chat.bom, "{\"tag_name\":\"v1\",\"html_url\":\"x\",\"assets\":[]}" });
    try std.testing.expectEqualStrings("v1", (try parseRelease(arena, bommed)).tag);
    try std.testing.expectError(error.MalformedRelease, parseRelease(arena, "{\"tag_name\":\"v\\ud8001\",\"html_url\":\"x\",\"assets\":[]}"));

    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, parseRelease(failing.allocator(), "{\"tag_name\":\"v1\"}"));
}

test "update: text from the network is quoted before it is printed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A tag with ESC, BEL and a C1 control, read from a real release body.
    const hostile = "{\"tag_name\":\"v0.1.0\\u001b[2J\\u0007\\u009b31m\",\"html_url\":\"https://github.com/o/r\",\"assets\":[]}";
    const rel = try parseRelease(arena, hostile);
    try std.testing.expectEqualStrings("v0.1.0\x1b[2J\x07\u{009b}31m", rel.tag);
    try std.testing.expectEqualStrings("v0.1.0\\x1b[2J\\x07\\x9b31m", quoteUntrusted(arena, rel.tag));

    // Invalid UTF-8 becomes U+FFFD, and the cut lands on a whole character.
    try std.testing.expectEqualStrings("bad\\x1b[31m\u{fffd}", quoteUntrusted(arena, "bad\x1b[31m\xff"));
    try std.testing.expectEqualStrings(chat.repeat(26, "日"), quoteUntrusted(arena, chat.repeat(40, "日")));
    try std.testing.expectEqualStrings("microagent", quoteUntrusted(arena, "microagent"));
}

test "update: a body over the cap is refused while it arrives" {
    var capped: Capped = undefined;
    try capped.start(std.testing.allocator, 8);
    defer capped.body.deinit();

    try capped.writer.writeAll("short");
    try std.testing.expect(!capped.over);
    // A zero splat writes no copy of the pattern; one repetition writes one.
    try capped.writer.splatBytesAll("xy", 0);
    try std.testing.expectEqualStrings("short", capped.body.written());

    // The write that would cross the cap is not stored, so memory stays under it.
    try std.testing.expectError(error.WriteFailed, capped.writer.writeAll("abcd"));
    try std.testing.expect(capped.over);
    try std.testing.expectEqualStrings("short", capped.body.written());
    try std.testing.expectError(error.WriteFailed, capped.writer.splatBytesAll("ab", 2));

    // Exactly the cap is accepted.
    capped.over = false;
    try capped.writer.writeAll("abc");
    try std.testing.expectEqualStrings("shortabc", capped.body.written());
}

// A download has no deadline of its own in `std.http`, so the one this path
// imposes is the only thing between a host that stops answering and an
// operator whose terminal never comes back. The floor holds the small requests
// to it, and the rate is what keeps a slow link a slow download rather than a
// failed one: the asset is up to `max_asset_bytes`, and cutting that off at the
// floor would refuse an install over a link that is working.
test "update: a download's deadline is its floor until the body needs more" {
    try std.testing.expectEqual(fetch_timeout_floor_ms, fetchTimeoutMs(1024));
    try std.testing.expectEqual(fetch_timeout_floor_ms, fetchTimeoutMs(max_sidecar_bytes));
    // The largest published asset is allowed the time its size buys at the
    // named rate, which is well past the floor.
    try std.testing.expect(fetchTimeoutMs(max_asset_bytes) > fetch_timeout_floor_ms);
    // Monotone in the cap, so a bigger download is never given less time than
    // a smaller one.
    try std.testing.expect(fetchTimeoutMs(2 * max_asset_bytes) >= fetchTimeoutMs(max_asset_bytes));
    // Exact at the top of the range, not saturated onto it: the deadline for
    // the largest `usize` limit is whole rate-seconds converted in
    // milliseconds plus the remainder's share, and a deadline computed
    // through a saturating product would land on `maxInt(u64) / rate * 1000`
    // for two different huge limits instead of ordering them.
    const top = std.math.maxInt(usize);
    try std.testing.expect(fetchTimeoutMs(top) > fetchTimeoutMs(top / 2));
    try std.testing.expect(fetchTimeoutMs(top) > fetchTimeoutMs(max_asset_bytes));
    // Forty rate-seconds of body buy exactly forty seconds of deadline.
    try std.testing.expectEqual(@as(u64, 40_000), fetchTimeoutMs(@intCast(40 * fetch_timeout_bytes_per_s)));
}

// The sentence a status is read with. Three statuses carry one and the rest
// carry none, and the two that share a sentence are the two a token fixes, so
// a hint that moved between them sends a reader after the wrong thing.
//
// The 403 is read out of the body rather than taken from the status, because a
// 403 is also a permission refusal and one told to set a token goes after a fix
// that changes nothing. A 429 needs no body to say which of the two it is.
test "update: a status names what a person has to do about it" {
    try std.testing.expectEqualStrings(" (nothing published at that url)", statusHint(.not_found, ""));
    try std.testing.expectEqualStrings(" (rate limited; set GITHUB_TOKEN)", statusHint(.too_many_requests, ""));
    try std.testing.expectEqualStrings(" (rate limited; set GITHUB_TOKEN)", statusHint(.forbidden, rate_limit_body));
    // The two 403s that are not the rate limit, so the number is all there is.
    try std.testing.expectEqualStrings("", statusHint(.forbidden, ""));
    try std.testing.expectEqualStrings("", statusHint(.forbidden, permission_body));
    // Nothing to do about these, so nothing is said past the number.
    for ([_]std.http.Status{ .ok, .internal_server_error, .bad_gateway, .unauthorized }) |status| {
        try std.testing.expectEqualStrings("", statusHint(status, rate_limit_body));
    }
}

// The two bodies the 403 is told apart by, spelled the way GitHub writes them.
const rate_limit_body =
    \\{"message":"API rate limit exceeded for 1.2.3.4. (But here's the good news: Authenticated requests get a higher rate limit.)","documentation_url":"https://docs.github.com/rest/overview/resources-in-the-rest-api#rate-limiting"}
;
const permission_body =
    \\{"message":"Resource not accessible by personal access token","documentation_url":"https://docs.github.com/rest"}
;

// Which of the two a refusal body is, which is the whole of what separates the
// 403 that a token fixes from the 403 that no token fixes.
test "update: a 403 is a rate limit only when the body says so" {
    try std.testing.expect(isRateLimited(rate_limit_body));
    // Either spelling, because the limit is announced as both across the
    // endpoints that answer with one.
    try std.testing.expect(isRateLimited("secondary rate limit; please wait"));
    try std.testing.expect(!isRateLimited(permission_body));
    // A body too short to carry a word is not the rate limit, and neither is
    // one that never arrived: a reader told to set a token they already set is
    // worse off than one told nothing.
    try std.testing.expect(!isRateLimited(""));
    try std.testing.expect(!isRateLimited("denied"));
}

// The two waits the loop can take are the shared schedule under this path's
// own, shorter cap: three attempts means two waits, and neither is longer than
// what `net` was written to be given here.
test "update: a retried download waits on the shared backoff under its own cap" {
    try std.testing.expectEqual(@as(u32, 3), max_attempts);
    try std.testing.expectEqual(@as(u64, 1000), net.retryBackoffMs(1, max_backoff_ms));
    try std.testing.expectEqual(@as(u64, 2000), net.retryBackoffMs(2, max_backoff_ms));
    try std.testing.expectEqual(@as(u64, 4000), net.retryBackoffMs(3, max_backoff_ms));
    // The cap is this path's and not the run's, which is what `net` says the
    // two waits are not the same promise about.
    try std.testing.expect(max_backoff_ms < 60_000);
}

// A refusal that names its own wait is spent as it was named, and the only
// thing this path's cap changes is how long a person is left watching. This is
// the agent run's rule applied to the one caller that had none: the release
// API spells a rate limit as a `Retry-After` far more often than anything else
// does, and a caller that ignores it is the one asking again inside the window
// it was told to stay out of.
test "update: a refusal that names a wait is spent on that wait" {
    const head = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 7\r\nContent-Length: 0\r\n\r\n";
    const asked = net.retryAfterMs(head, net.nowSeconds(std.testing.io));
    try std.testing.expectEqual(@as(?u64, 7000), asked);
    try std.testing.expectEqual(@as(u64, 7000), waitMs(1, asked));
    // A header past this path's patience is the cap, not the run's ceiling,
    // because a person watching this command is asked again while they are
    // still there.
    const long = "HTTP/1.1 429 Too Many Requests\r\nretry-after: 99999999999\r\n\r\n";
    try std.testing.expectEqual(max_backoff_ms, waitMs(1, net.retryAfterMs(long, net.nowSeconds(std.testing.io))));
    // A refusal that names no wait keeps the shared schedule, which is what
    // the two waits above already answer for.
    try std.testing.expectEqual(@as(?u64, null), net.retryAfterMs("HTTP/1.1 503 Service Unavailable\r\n\r\n", 0));
    try std.testing.expectEqual(@as(u64, 1000), waitMs(1, null));
    try std.testing.expectEqual(@as(u64, 2000), waitMs(2, null));
    // A wait already spent is not a wait, and takes the schedule's place
    // rather than its own: the agent run reads a zero the same way, and
    // taking it here sent every attempt milliseconds apart.
    const zero = net.retryAfterMs("HTTP/1.1 429 Too Many Requests\r\nretry-after: 0\r\n\r\n", 0);
    try std.testing.expectEqual(@as(?u64, 0), zero);
    try std.testing.expectEqual(@as(u64, 1000), waitMs(1, zero));
    try std.testing.expectEqual(@as(u64, 2000), waitMs(2, zero));

    // The date form is where a zero reaches this path from on its own, and it
    // is not the same header: `net` reads a deadline this machine's clock has
    // already passed as a wait of none rather than an absent one, so a CDN or
    // gateway running its own clock even a minute ahead turns every refusal it
    // answers into `0` here. A `waitMs` that only knew about the literal
    // `retry-after: 0` above would take that zero, and all three attempts
    // would go out milliseconds apart, which is the outcome this rule exists
    // to prevent. The date is the one `net` writes, so the header the test
    // builds is one the parser has to agree with.
    const now = net.nowSeconds(std.testing.io);
    var date_buf: [64]u8 = undefined;
    var head_buf: [160]u8 = undefined;
    for ([_]i64{ -60, -1, 0 }) |spent| {
        const written = try net.writeHttpDate(now + spent, &date_buf);
        const spent_head = try std.mem.print(&head_buf, "HTTP/1.1 429 Too Many Requests\r\nretry-after: {s}\r\n\r\n", .{written});
        const spent_wait = net.retryAfterMs(spent_head, now);
        try std.testing.expectEqual(@as(?u64, 0), spent_wait);
        try std.testing.expectEqual(@as(u64, 1000), waitMs(1, spent_wait));
        try std.testing.expectEqual(@as(u64, 2000), waitMs(2, spent_wait));
    }
    // The same date past only proves the parser read it: a wait still in the
    // future is this path's to spend as named, so the zero above is the
    // deadline form reaching the schedule rather than a header whose date was
    // simply never checked.
    const ahead = try net.writeHttpDate(now + 7, &date_buf);
    const ahead_head = try std.mem.print(&head_buf, "HTTP/1.1 429 Too Many Requests\r\nretry-after: {s}\r\n\r\n", .{ahead});
    try std.testing.expectEqual(@as(?u64, 7000), net.retryAfterMs(ahead_head, now));
    try std.testing.expectEqual(@as(u64, 7000), waitMs(1, net.retryAfterMs(ahead_head, now)));
}

// Which failures another attempt could answer differently, and which could not.
// A 404 names something that is not published and asking again changes nothing;
// a 503 is the server being busy, and the same set the agent run retries on.
//
// The two are enumerated rather than sampled. This path decides whether a
// second GET is worth making from both, so a name added to either set is a
// policy change to this command and a member dropped from either is a loop that
// gives up on a server that was only busy. Two examples of each are not enough
// to notice either, and this test's whole job is to notice.
test "update: a download retries the statuses and errors the run retries on" {
    for ([_]std.http.Status{ .request_timeout, .too_early, .too_many_requests, .internal_server_error, .bad_gateway, .service_unavailable, .gateway_timeout }) |status| {
        std.testing.expect(net.retryableStatus(status)) catch |err| {
            std.debug.print("update would not retry {d}\n", .{@backingInt(status)});
            return err;
        };
    }
    for ([_]std.http.Status{ .ok, .bad_request, .unauthorized, .payment_required, .forbidden, .not_found, .conflict, .method_not_allowed }) |status| {
        std.testing.expect(!net.retryableStatus(status)) catch |err| {
            std.debug.print("update would retry {d}\n", .{@backingInt(status)});
            return err;
        };
    }
    // Every transport failure a second connection can answer, not one of them.
    // A name left out here is a dropped connection that ends an update the
    // network could have finished, and the set is written out in `net`.
    for ([_]anyerror{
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
    }) |err| {
        std.testing.expect(net.transientTransportError(err)) catch |failure| {
            std.debug.print("update would not retry a {s}\n", .{@errorName(err)});
            return failure;
        };
    }
    // A failure this run got wrong is not weather, and neither is the machine
    // running out of memory: a second attempt is handed the same buffer, which
    // is what ran out.
    for ([_]anyerror{ error.InvalidUrl, error.TlsCertificateInvalid, error.OutOfMemory, error.StreamTooLong }) |err| {
        std.testing.expect(!net.transientTransportError(err)) catch |failure| {
            std.debug.print("update would retry a {s}\n", .{@errorName(err)});
            return failure;
        };
    }
}

/// A tmp-dir file as a path `replaceBinary` opens from the working directory.
fn tmpFile(tmp: std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.testing.allocator.print(".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
}

fn expectFile(dir: std.Io.Dir, name: []const u8, want: []const u8) !void {
    const got = try dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "update: replacing the binary writes the bytes with mode 0755" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try tmpFile(tmp, "microagent");
    defer std.testing.allocator.free(exe);

    try tmp.dir.writeFile(io, .{ .sub_path = "microagent", .data = "old-binary" });
    try replaceBinary(io, exe, "abc");
    try expectFile(tmp.dir, "microagent", "abc");
    const mode = (try tmp.dir.statFile(io, "microagent", .{})).permissions.toMode();
    try std.testing.expectEqual(exec_mode.toMode(), mode & 0o7777);
}

test "update: replacing follows a symlinked destination" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try tmpFile(tmp, "microagent");
    defer std.testing.allocator.free(exe);

    try tmp.dir.writeFile(io, .{ .sub_path = "real_bin", .data = "old-content" });
    try tmp.dir.symLink(io, "real_bin", "microagent", .{});
    try replaceBinary(io, exe, "new-content");

    var link_buf: [256]u8 = undefined;
    const n = try tmp.dir.readLink(io, "microagent", &link_buf);
    try std.testing.expectEqualStrings("real_bin", link_buf[0..n]);
    try expectFile(tmp.dir, "real_bin", "new-content");
}

test "update: replacing follows a chain of symlinked destinations" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try tmpFile(tmp, "microagent");
    defer std.testing.allocator.free(exe);

    try tmp.dir.writeFile(io, .{ .sub_path = "real_bin", .data = "old-content" });
    try tmp.dir.symLink(io, "real_bin", "versioned_bin", .{});
    try tmp.dir.symLink(io, "versioned_bin", "microagent", .{});
    try replaceBinary(io, exe, "new-content");

    // Both links survive: stopping at the first would replace it with a copy.
    var link_buf: [256]u8 = undefined;
    const outer = try tmp.dir.readLink(io, "microagent", &link_buf);
    try std.testing.expectEqualStrings("versioned_bin", link_buf[0..outer]);
    const inner = try tmp.dir.readLink(io, "versioned_bin", &link_buf);
    try std.testing.expectEqualStrings("real_bin", link_buf[0..inner]);
    try expectFile(tmp.dir, "real_bin", "new-content");
    try expectFile(tmp.dir, "real_bin.prev", "old-content");
}

// The copy an install sets aside is the one release back, so a rollback needs
// no network: copy `<name>.prev` back over `<name>`. A second install
// replaces it with the binary that install superseded, never an older one.
test "update: replacing keeps the previous binary beside the install" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try tmpFile(tmp, "microagent");
    defer std.testing.allocator.free(exe);

    try tmp.dir.writeFile(io, .{ .sub_path = "microagent", .data = "old-binary" });
    try tmp.dir.setFilePermissions(io, "microagent", exec_mode, .{});
    try replaceBinary(io, exe, "new-binary");
    try expectFile(tmp.dir, "microagent", "new-binary");
    try expectFile(tmp.dir, "microagent.prev", "old-binary");
    const prev_mode = (try tmp.dir.statFile(io, "microagent.prev", .{})).permissions.toMode();
    try std.testing.expectEqual(exec_mode.toMode(), prev_mode & 0o7777);

    try replaceBinary(io, exe, "newer-binary");
    try expectFile(tmp.dir, "microagent", "newer-binary");
    try expectFile(tmp.dir, "microagent.prev", "new-binary");
}

test "update: replacing the binary twice leaves the one install" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try tmpFile(tmp, "microagent");
    defer std.testing.allocator.free(exe);

    try tmp.dir.writeFile(io, .{ .sub_path = "real_bin", .data = "old-content" });
    try tmp.dir.symLink(io, "real_bin", "microagent", .{});
    try replaceBinary(io, exe, "new-content");
    try replaceBinary(io, exe, "new-content");

    var link_buf: [256]u8 = undefined;
    const n = try tmp.dir.readLink(io, "microagent", &link_buf);
    try std.testing.expectEqualStrings("real_bin", link_buf[0..n]);
    try expectFile(tmp.dir, "real_bin", "new-content");
}

// The lock `replaceBinary` holds from the resolve through the rename is
// what serializes two installers: without it, keep-prev, keep-prev, rename,
// rename interleavings delete the first installer's `.prev` link before
// either rename lands, leaving the installed binary's rollback two releases
// back. Driven through `replaceBinary` itself, not a second descriptor
// re-enacting the flock: a tryLock on a sibling proves only that flock
// excludes, which the kernel guarantees regardless of this code. If the
// lock acquisition were deleted or made non-blocking-tolerant, the call
// below would install `new-binary` over `old-binary` and refresh `.prev`
// while the first installer still holds the lock; asserting the old bytes
// and the absence of `.prev` is what fails then.
test "update: a second installer is refused the install lock while one is held" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try tmpFile(tmp, "microagent");
    defer std.testing.allocator.free(exe);

    try tmp.dir.writeFile(io, .{ .sub_path = "microagent", .data = "old-binary" });
    var held = try tmp.dir.createFile(io, "microagent" ++ install_lock_suffix, .{ .read = true, .truncate = false, .lock = .exclusive });

    // `replaceBinary` takes the lock with a blocking createFile, so driving
    // it inline here would wait on the held lock forever. Run it on a
    // threaded io and give it a bounded chance to (wrongly) complete: a
    // lock-free or lock-ignored install finishes well inside the window,
    // a correctly blocked one is still waiting when it expires.
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const tio = threaded.io();
    const Install = struct {
        fn run(task_io: std.Io, task_exe: []const u8, task_bytes: []const u8, done: *std.atomic.Value(bool)) void {
            replaceBinary(task_io, task_exe, task_bytes) catch {};
            done.store(true, .release);
        }
    };
    var done = std.atomic.Value(bool).init(false);
    var future = tio.async(Install.run, .{ tio, exe, @as([]const u8, "new-binary"), &done });
    defer _ = future.cancel(tio);

    try net.durationMs(500).sleep(io);
    try std.testing.expect(!done.load(.acquire));
    try expectFile(tmp.dir, "microagent", "old-binary");
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "microagent.prev", .{}));

    // Released, the same installer lands whole: bytes, rollback copy, and
    // the lock file left in place for the next installer to contend on.
    held.close(io);
    _ = future.await(tio);
    try std.testing.expect(done.load(.acquire));
    try expectFile(tmp.dir, "microagent", "new-binary");
    try expectFile(tmp.dir, "microagent.prev", "old-binary");
}

// Resolving before the lock is taken splits installers across lock files: a
// link swapped while an installer waits for the lock leaves it holding the
// old target's lock and landing its verified bytes (and its `.prev`) on a
// file the executable no longer names. The resolve has to happen under the
// lock, taken on the executable's own name, so a waiter re-reads the link
// once it holds the lock and installs where the link then points.
test "update: an installer blocked on the lock re-resolves the symlink once it holds it" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try tmpFile(tmp, "microagent");
    defer std.testing.allocator.free(exe);

    try tmp.dir.writeFile(io, .{ .sub_path = "real_bin", .data = "old-real" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other_bin", .data = "old-other" });
    try tmp.dir.symLink(io, "real_bin", "microagent", .{});

    // The install lock a first installer would hold, on the executable's name.
    var held = try tmp.dir.createFile(io, "microagent" ++ install_lock_suffix, .{ .read = true, .truncate = false, .lock = .exclusive });

    const Install = struct {
        fn run(task_io: std.Io, task_exe: []const u8, task_bytes: []const u8, done: *std.atomic.Value(bool)) void {
            replaceBinary(task_io, task_exe, task_bytes) catch {};
            done.store(true, .release);
        }
    };
    var done = std.atomic.Value(bool).init(false);
    var future = io.async(Install.run, .{ io, exe, @as([]const u8, "new-bytes"), &done });
    defer _ = future.cancel(io);

    // While the lock is held the installer must not have resolved or landed
    // anything: given half a second, an installer that resolved first would
    // already be done, over `real_bin`.
    try net.durationMs(500).sleep(io);
    try std.testing.expect(!done.load(.acquire));

    // The link is repointed while the installer waits, then the lock frees.
    try tmp.dir.deleteFile(io, "microagent");
    try tmp.dir.symLink(io, "other_bin", "microagent", .{});
    held.close(io);

    // Join, do not poll: `future.await` blocks until `run` returns, and `run`
    // stores `done` before returning, so the flag read after the join is the
    // synchronizing read the poll loop only approximated with sleeps — a load
    // under load could spin past the old 5s bound on a merely slow installer
    // and fail a correct run, and a 25ms poll quantum could also read `done`
    // before `run` had finished publishing anything after the store.
    _ = future.await(io);
    try std.testing.expect(done.load(.acquire));

    try expectFile(tmp.dir, "other_bin", "new-bytes");
    try expectFile(tmp.dir, "other_bin.prev", "old-other");
    try expectFile(tmp.dir, "real_bin", "old-real");
}

// The install lock serializes installers, but a writer that never takes it
// can still swap the symlink (or replace the target) between this installer's
// resolve and its rename: the re-validation before the rename must refuse
// rather than land the verified bytes on a file the executable no longer
// names. Deterministic form: repoint the link and mutate the old target after
// the resolve the install would make, then drive the same check the rename
// is guarded by -- a second resolve that names a different target refuses,
// and the bytes on disk are untouched.
test "update: a destination swapped after resolve is refused before the rename" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "real_bin", .data = "old-real" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other_bin", .data = "old-other" });
    try tmp.dir.symLink(io, "real_bin", "microagent", .{});

    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cur_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    const resolved = try net.resolveSymlinkTarget(io, tmp.dir, "microagent", &link_buf, &cur_buf, &next_buf);
    try std.testing.expectEqualStrings("real_bin", resolved);
    // Copy the resolved name out: the second resolve below writes the same
    // two buffers the first returned a slice into.
    var resolved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved_copy = try std.mem.print(&resolved_buf, "{s}", .{resolved});

    // The swap a non-installer writer makes while this installer writes.
    try tmp.dir.deleteFile(io, "microagent");
    try tmp.dir.symLink(io, "other_bin", "microagent", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "real_bin", .data = "changed-under-install" });

    var link2_buf: [std.fs.max_path_bytes]u8 = undefined;
    var cur2_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    var next2_buf: [2 * std.fs.max_path_bytes]u8 = undefined;
    const again = try net.resolveSymlinkTarget(io, tmp.dir, "microagent", &link2_buf, &cur2_buf, &next2_buf);
    // The guard's first half: the name changed, so the rename is refused and
    // neither file carries the install's bytes nor a `.prev` for it.
    try std.testing.expect(!std.mem.eql(u8, again, resolved_copy));
    try expectFile(tmp.dir, "real_bin", "changed-under-install");
    try expectFile(tmp.dir, "other_bin", "old-other");
}

const asset_fixture = "{\"name\":\"" ++ asset_base ++
    "\",\"browser_download_url\":\"https://github.com/maci0/microagent/releases/download/v0.1.0/" ++ asset_base ++ "\"}";

const release_corpus = [_][]const u8{
    "",
    "null",
    "[]",
    "{}",
    "{",
    "{\"tag_name\":\"v0.1.0\"}",
    "{\"tag_name\":7,\"html_url\":\"https://github.com/o/r\",\"assets\":[]}",
    "{\"tag_name\":\"v0.1.0\",\"html_url\":null,\"assets\":[]}",
    "{\"tag_name\":\"v0.1.0\",\"html_url\":\"https://github.com/o/r\",\"assets\":{}}",
    "{\"tag_name\":\"v0.1.0\",\"html_url\":\"https://github.com/o/r\",\"assets\":[null,1,\"x\",[],{}]}",
    "{\"tag_name\":\"v0.1.0\",\"html_url\":\"https://github.com/o/r\",\"assets\":[{\"name\":\"a\"},{\"name\":1,\"browser_download_url\":\"https://github.com/o/r/a\"}]}",
    "{\"tag_name\":\"v0.1.0\",\"html_url\":\"https://github.com/maci0/microagent/releases/tag/v0.1.0\",\"assets\":[" ++ asset_fixture ++ "]}",
    "{\"tag_name\":\"v0.1.0\",\"html_url\":\"https://github.com/o/r\",\"assets\":[{\"name\":\"a\",\"browser_download_url\":\"https://github.com.evil.com/a\"},{\"name\":\"c\",\"browser_download_url\":\"http://github.com/c\"},{\"name\":\"d\",\"browser_download_url\":\"https://user@github.com/d\"}]}",
    "{\"tag_name\":\"\\u0000\\ud83d\\ude80\",\"html_url\":\"https://github.com/o/r\",\"assets\":[{\"name\":\"\\u0000\",\"browser_download_url\":\"https://github.com/o/r/\\u0000\"}]}",
    "{\"tag_name\":\"v0.1.0\\u001b[2J\\u0007\",\"html_url\":\"https://github.com/o/r\",\"assets\":[{\"name\":\"microagent-v0.1.0\\u001b[2J-x86_64-linux-musl\",\"browser_download_url\":\"https://github.com/o/r/a\"}]}",
};

test "update: fuzz: a release body parses to values that print safely" {
    try std.testing.fuzz({}, fuzzRelease, .{ .corpus = &release_corpus });
}

fn fuzzRelease(_: void, smith: *std.testing.Smith) !void {
    var buf: [16 * 1024]u8 = undefined;
    const body = if (smith.in) |seed| seed else buf[0..smith.slice(&buf)];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rel = parseRelease(arena, body) catch return;
    for (rel.assets) |asset| try std.testing.expect(assetUrl(rel, asset.name) != null);

    // Whatever the tag says, it is the same release as itself with or without
    // the `v`, and as nothing that differs by a byte.
    const bare = bareVersion(rel.tag);
    try std.testing.expect(sameRelease(rel.tag, rel.tag));
    try std.testing.expect(sameRelease(bare, rel.tag));
    try std.testing.expect(!sameRelease(bare, try arena.print("{s}x", .{bare})));

    for ([_][]const u8{ quoteUntrusted(arena, rel.tag), quoteUntrusted(arena, if (rel.assets.len > 0) rel.assets[0].name else rel.page) }) |shown| {
        try std.testing.expect(shown.len <= net.quoted_value_bytes);
        try std.testing.expect(std.unicode.utf8ValidateSlice(shown));
        for (shown) |c| try std.testing.expect(c >= 0x20 and c != 0x7f);
    }
}

const sidecar_corpus = [_][]const u8{
    "",
    "\n",
    "\r\n",
    " ",
    abc_sha,
    abc_sha ++ " ",
    abc_sha ++ "  ",
    abc_sha ++ "  " ++ asset_base,
    abc_sha ++ "  " ++ asset_base ++ "\n",
    abc_sha ++ "  " ++ asset_base ++ "\r\n",
    abc_sha ++ "  " ++ asset_base ++ "\nsecond line\n",
    abc_sha ++ " " ++ asset_base,
    abc_sha ++ " *" ++ asset_base,
    "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD  " ++ asset_base,
    "sha256:" ++ abc_sha ++ "  " ++ asset_base,
    abc_sha ++ "  other",
    abc_sha[0..63],
    abc_sha[0..63] ++ "  " ++ asset_base,
    abc_sha ++ "\t " ++ asset_base,
    chat.repeat(64, "g").* ++ "  " ++ asset_base,
    chat.repeat(64, "0").* ++ "  " ++ asset_base,
    chat.repeat(64, "\x00").* ++ "  " ++ asset_base,
    "  " ++ asset_base,
    "\u{fffd} microagent\n",
};

test "update: fuzz: a sidecar matches only the bytes whose digest it publishes" {
    try std.testing.fuzz({}, fuzzSidecar, .{ .corpus = &sidecar_corpus });

    // Both sides of the harness's assertions are reachable.
    try std.testing.expect(checksumMatches("abc", abc_sha ++ "  " ++ asset_base, asset_base));
    try std.testing.expect(!checksumMatches("abd", abc_sha ++ "  " ++ asset_base, asset_base));
}

fn fuzzSidecar(_: void, smith: *std.testing.Smith) !void {
    var scratch: [16 * 1024]u8 = undefined;
    const sidecar: []const u8 = if (smith.in) |seed| seed else scratch[0..smith.slice(&scratch)];
    const asset: []const u8 = if (smith.in) |_|
        "abc"
    else
        scratch[sidecar.len..][0..smith.slice(scratch[sidecar.len..])];

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    if (checksumMatches(asset, sidecar, asset_base)) {
        // A match is the whole first line: the asset's digest, two spaces, the name.
        const end = std.mem.indexOfScalar(u8, sidecar, '\n') orelse sidecar.len;
        var line = sidecar[0..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(asset, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        for (line[0..64], hex) |got, want| {
            try std.testing.expectEqual(want, std.ascii.toLower(got));
        }
        try std.testing.expectEqualStrings(asset_base, line[66..]);
    }

    // One changed hex digit describes different bytes and must not match.
    const tampered = try arena_state.allocator().dupe(u8, sidecar);
    if (tampered.len > 0 and std.ascii.isHex(tampered[0])) {
        tampered[0] = if (std.ascii.toLower(tampered[0]) == '0') '1' else '0';
        try std.testing.expect(!checksumMatches(asset, tampered, asset_base));
    }
}

test "update: the binary is replaced only when the sidecar vouches for the download" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try tmpFile(tmp, "microagent");
    defer std.testing.allocator.free(exe);
    try tmp.dir.writeFile(io, .{ .sub_path = "microagent", .data = "old-content" });

    const good = abc_sha ++ "  " ++ asset_base ++ "\n";
    const wrong_digest = chat.repeat(64, "0").* ++ "  " ++ asset_base ++ "\n";
    const other_file = abc_sha ++ "  microagent-v0.1.0-aarch64-linux-musl\n";
    for ([_][]const u8{ wrong_digest, other_file, "", "not a sidecar" }) |sidecar| {
        try std.testing.expectError(error.ChecksumMismatch, installIfVerified(io, exe, "abc", sidecar, asset_base));
        try expectFile(tmp.dir, "microagent", "old-content");
    }
    // The digest is over the bytes downloaded, not over the sidecar's say-so about another file.
    try std.testing.expectError(error.ChecksumMismatch, installIfVerified(io, exe, "abd", good, asset_base));
    try expectFile(tmp.dir, "microagent", "old-content");

    try installIfVerified(io, exe, "abc", good, asset_base);
    try expectFile(tmp.dir, "microagent", "abc");
}

test "update: exchange sends a GET and reads the response body" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var url_buf: [128]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/release", .{listener.socket.address.getPort()});
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var capped: Capped = undefined;
    try capped.start(gpa, 1024);
    defer capped.body.deinit();
    var head: [max_head_bytes]u8 = undefined;
    var head_len: usize = 0;

    const Server = struct {
        fn serve(server: *std.Io.net.Server, server_io: std.Io) !void {
            const stream = try server.accept(server_io);
            defer stream.close(server_io);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(server_io, &read_buf);
            try std.testing.expectEqualStrings("GET /release HTTP/1.1\r\n", try reader.interface.takeDelimiterInclusive('\n'));
            while (true) {
                const line = try reader.interface.takeDelimiterInclusive('\n');
                if (std.mem.eql(u8, line, "\r\n")) break;
            }
            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(server_io, &write_buf);
            try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nrelease");
            try writer.interface.flush();
        }
    };
    const Event = union(enum) {
        served: anyerror!void,
        fetched: anyerror!std.http.Client.FetchResult,
        expired: std.Io.Cancelable!void,
    };
    var slots: [3]Event = undefined;
    var select: std.Io.Select(Event) = .init(io, &slots);
    defer while (select.cancel()) |outcome| switch (outcome) {
        .served => |result| {
            _ = result catch {};
        },
        .fetched => |result| {
            _ = result catch {};
        },
        .expired => {},
    };
    try select.concurrent(.served, Server.serve, .{ &listener, io });
    try select.concurrent(.fetched, exchange, .{ &client, &capped, &head, &head_len, url, null, false });
    // A missing send must fail the test instead of blocking both peers forever.
    try select.concurrent(.expired, std.Io.Timeout.sleep, .{ net.durationMs(5000), io });
    for (0..2) |_| {
        switch (try select.await()) {
            .served => |result| try result,
            .fetched => |result| try std.testing.expectEqual(std.http.Status.ok, (try result).status),
            .expired => return error.UpdateExchangeTimedOut,
        }
    }
    try std.testing.expectEqualStrings("release", capped.body.written());
}

test "update: a redirect off the trusted hosts is refused before its body lands" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const first_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var first = try first_addr.listen(io, .{});
    defer first.deinit(io);
    const second_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var second = try second_addr.listen(io, .{});
    defer second.deinit(io);
    var target_buf: [128]u8 = undefined;
    const target = try std.mem.print(&target_buf, "http://127.0.0.1:{d}/evil", .{second.socket.address.getPort()});
    var url_buf: [128]u8 = undefined;
    const url = try std.mem.print(&url_buf, "http://127.0.0.1:{d}/release", .{first.socket.address.getPort()});
    const Redirector = struct {
        fn serve(server: *std.Io.net.Server, server_io: std.Io, location: []const u8) !void {
            const stream = try server.accept(server_io);
            defer stream.close(server_io);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(server_io, &read_buf);
            while (true) {
                const line = try reader.interface.takeDelimiterInclusive('\n');
                if (std.mem.eql(u8, line, "\r\n")) break;
            }
            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(server_io, &write_buf);
            try writer.interface.print("HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{location});
            try writer.interface.flush();
        }
    };
    const Evil = struct {
        fn serve(server: *std.Io.net.Server, server_io: std.Io) !void {
            const stream = try server.accept(server_io);
            defer stream.close(server_io);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(server_io, &read_buf);
            while (true) {
                const line = try reader.interface.takeDelimiterInclusive('\n');
                if (std.mem.eql(u8, line, "\r\n")) break;
            }
            var write_buf: [1024]u8 = undefined;
            var writer = stream.writer(server_io, &write_buf);
            try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nevil");
            try writer.interface.flush();
        }
    };
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var capped: Capped = undefined;
    try capped.start(gpa, 1024);
    defer capped.body.deinit();
    var head: [max_head_bytes]u8 = undefined;
    var head_len: usize = 0;
    const Event = union(enum) {
        served: anyerror!void,
        fetched: anyerror!std.http.Client.FetchResult,
        expired: std.Io.Cancelable!void,
    };
    var slots: [4]Event = undefined;
    var select: std.Io.Select(Event) = .init(io, &slots);
    defer while (select.cancel()) |outcome| switch (outcome) {
        .served => |result| {
            _ = result catch {};
        },
        .fetched => |result| {
            _ = result catch {};
        },
        .expired => {},
    };
    try select.concurrent(.served, Redirector.serve, .{ &first, io, target });
    try select.concurrent(.served, Evil.serve, .{ &second, io });
    try select.concurrent(.fetched, exchange, .{ &client, &capped, &head, &head_len, url, null, true });
    try select.concurrent(.expired, std.Io.Timeout.sleep, .{ net.durationMs(5000), io });
    var refused = false;
    for (0..3) |_| {
        switch (try select.await()) {
            .served => |result| try result,
            .fetched => |result| {
                try std.testing.expectError(error.UntrustedRedirect, result);
                refused = true;
            },
            .expired => return error.UpdateExchangeTimedOut,
        }
    }
    try std.testing.expect(refused);
    try std.testing.expectEqualStrings("", capped.body.written());
}
