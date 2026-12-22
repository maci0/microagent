const std = @import("std");

pub const max_key_len: usize = 64;
pub const max_value_bytes: usize = 16 * 1024;
pub const max_entries: usize = 64;

pub const Op = enum {
    get,
    set,
    delete,
    list,
};

const note_suffix = ".md";
const tmp_suffix = ".tmp";
const note_permissions: std.Io.File.Permissions = .fromMode(0o600);

/// Returns true iff `key` is 1..`max_key_len` bytes of `[a-zA-Z0-9._-]`,
/// with no leading `.`, no `..`, and no path separators.
pub fn isValidKey(key: []const u8) bool {
    if (key.len == 0 or key.len > max_key_len) return false;
    if (key[0] == '.') return false;

    var prev: u8 = 0;
    for (key) |c| {
        const ok = (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or
            c == '.' or c == '_' or c == '-';
        if (!ok) return false;
        if (c == '.' and prev == '.') return false;
        prev = c;
    }
    return true;
}

inline fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or
        (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or
        c == '_';
}

inline fn checkSecretAnchor(text: []const u8, i: usize, c: u8) bool {
    switch (c) {
        '-' => {
            if (i + 11 <= text.len and std.mem.eql(u8, text[i..][0..11], "-----BEGIN ")) {
                return true;
            }
            if (i >= 2 and text[i - 2] == 's' and text[i - 1] == 'k') {
                if (i == 2 or !isIdentChar(text[i - 3])) return true;
            }
            if (i >= 4 and std.mem.eql(u8, text[i - 4 .. i], "xoxb")) {
                if (i == 4 or !isIdentChar(text[i - 5])) return true;
            }
        },
        '_' => {
            if (i >= 3 and std.mem.eql(u8, text[i - 3 .. i], "ghp")) {
                if (i == 3 or !isIdentChar(text[i - 4])) return true;
            }
        },
        'K' => {
            if (i >= 1 and i + 2 < text.len and text[i - 1] == 'A' and text[i + 1] == 'I' and text[i + 2] == 'A') {
                if (i == 1 or !isIdentChar(text[i - 2])) return true;
            }
        },
        else => unreachable,
    }
    return false;
}

/// Fast scanner rejecting obvious API keys and private keys (`-----BEGIN `, `sk-`,
/// `ghp_`, `AKIA`, `xoxb-`) so secrets are not persisted into memory notes.
pub fn looksLikeSecret(text: []const u8) bool {
    if (text.len < 3) return false;

    const Vec = @Vector(16, u8);
    const dash_v: Vec = @splat('-');
    const under_v: Vec = @splat('_');
    const k_v: Vec = @splat('K');

    var i: usize = 0;
    while (i + 64 <= text.len) : (i += 64) {
        const c0: Vec = text[i..][0..16].*;
        const c1: Vec = text[i + 16 ..][0..16].*;
        const c2: Vec = text[i + 32 ..][0..16].*;
        const c3: Vec = text[i + 48 ..][0..16].*;
        const m0 = (c0 == dash_v) | (c0 == under_v) | (c0 == k_v);
        const m1 = (c1 == dash_v) | (c1 == under_v) | (c1 == k_v);
        const m2 = (c2 == dash_v) | (c2 == under_v) | (c2 == k_v);
        const m3 = (c3 == dash_v) | (c3 == under_v) | (c3 == k_v);
        const any: u16 = @bitCast((m0 | m1) | (m2 | m3));
        if (any != 0) {
            inline for (.{ m0, m1, m2, m3 }, 0..) |m, lane| {
                var bits: u16 = @bitCast(m);
                while (bits != 0) {
                    const offset: usize = @ctz(bits);
                    const pos = i + lane * 16 + offset;
                    if (checkSecretAnchor(text, pos, text[pos])) return true;
                    bits &= bits - 1;
                }
            }
        }
    }

    while (i + 16 <= text.len) : (i += 16) {
        const chunk: Vec = text[i..][0..16].*;
        const mask_v = (chunk == dash_v) | (chunk == under_v) | (chunk == k_v);
        var bits: u16 = @bitCast(mask_v);
        while (bits != 0) {
            const offset: usize = @ctz(bits);
            const pos = i + offset;
            if (checkSecretAnchor(text, pos, text[pos])) return true;
            bits &= bits - 1;
        }
    }

    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '-' or c == '_' or c == 'K') {
            if (checkSecretAnchor(text, i, c)) return true;
        }
    }
    return false;
}

fn noteFilename(buf: *[max_key_len + note_suffix.len]u8, key: []const u8) []const u8 {
    @memcpy(buf[0..key.len], key);
    @memcpy(buf[key.len..][0..note_suffix.len], note_suffix);
    return buf[0 .. key.len + note_suffix.len];
}

fn tmpFilename(buf: *[max_key_len + note_suffix.len + tmp_suffix.len]u8, filename: []const u8) []const u8 {
    @memcpy(buf[0..filename.len], filename);
    @memcpy(buf[filename.len..][0..tmp_suffix.len], tmp_suffix);
    return buf[0 .. filename.len + tmp_suffix.len];
}

const ListEntry = struct {
    key: []const u8,
    size: u64,

    fn lessThan(_: void, a: ListEntry, b: ListEntry) bool {
        return std.mem.order(u8, a.key, b.key) == .lt;
    }
};

/// Executes a persistent memory note operation against `store_dir`.
///
/// Notes are stored as `<store_dir>/<key>.md` with `0600` permissions using
/// deterministic `.tmp` + rename atomic replacement.
pub noinline fn runMemoryOp(
    io: std.Io,
    allocator: std.mem.Allocator,
    store_dir: []const u8,
    op: Op,
    key: ?[]const u8,
    value: ?[]const u8,
) ![]u8 {
    @branchHint(.cold);

    switch (op) {
        .list => {
            var dir = std.Io.Dir.cwd().openDir(io, store_dir, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => return allocator.alloc(u8, 0),
                else => return err,
            };
            defer dir.close(io);

            var entries: std.ArrayList(ListEntry) = .empty;
            defer {
                for (entries.items) |e| allocator.free(e.key);
                entries.deinit(allocator);
            }

            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                if (entry.kind != .file) continue;
                if (!std.mem.endsWith(u8, entry.name, note_suffix)) continue;
                const stem = entry.name[0 .. entry.name.len - note_suffix.len];
                if (!isValidKey(stem)) continue;

                const stat = dir.statFile(io, entry.name, .{}) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                const owned_key = try allocator.dupe(u8, stem);
                errdefer allocator.free(owned_key);
                try entries.append(allocator, .{ .key = owned_key, .size = stat.size });
            }

            if (entries.items.len == 0) return allocator.alloc(u8, 0);

            std.mem.sort(ListEntry, entries.items, {}, ListEntry.lessThan);

            var aw: std.Io.Writer.Allocating = .init(allocator);
            errdefer aw.deinit();
            for (entries.items) |e| {
                try aw.writer.print("{s} ({d} bytes)\n", .{ e.key, e.size });
            }
            return aw.toOwnedSlice();
        },
        .get => {
            const k = key orelse return error.InvalidKey;
            if (!isValidKey(k)) return error.InvalidKey;

            var dir = std.Io.Dir.cwd().openDir(io, store_dir, .{}) catch |err| switch (err) {
                error.FileNotFound => return error.NotFound,
                else => return err,
            };
            defer dir.close(io);

            var name_buf: [max_key_len + note_suffix.len]u8 = undefined;
            const filename = noteFilename(&name_buf, k);

            return dir.readFileAlloc(io, filename, allocator, .limited(max_value_bytes)) catch |err| switch (err) {
                error.FileNotFound => return error.NotFound,
                error.StreamTooLong => return error.ValueTooLarge,
                else => return err,
            };
        },
        .set => {
            const k = key orelse return error.InvalidKey;
            if (!isValidKey(k)) return error.InvalidKey;
            const val = value orelse return error.MissingValue;
            if (val.len > max_value_bytes) return error.ValueTooLarge;
            if (looksLikeSecret(val)) return error.SecretDetected;

            try std.Io.Dir.cwd().createDirPath(io, store_dir);
            var dir = try std.Io.Dir.cwd().openDir(io, store_dir, .{ .iterate = true });
            defer dir.close(io);

            var name_buf: [max_key_len + note_suffix.len]u8 = undefined;
            const filename = noteFilename(&name_buf, k);

            const exists = if (dir.statFile(io, filename, .{})) |_|
                true
            else |err| switch (err) {
                error.FileNotFound => false,
                else => return err,
            };

            if (!exists) {
                var count: usize = 0;
                var it = dir.iterate();
                while (try it.next(io)) |entry| {
                    if (entry.kind != .file) continue;
                    if (!std.mem.endsWith(u8, entry.name, note_suffix)) continue;
                    const stem = entry.name[0 .. entry.name.len - note_suffix.len];
                    if (!isValidKey(stem)) continue;
                    count += 1;
                    if (count >= max_entries) return error.TooManyEntries;
                }
            }

            var tmp_buf: [max_key_len + note_suffix.len + tmp_suffix.len]u8 = undefined;
            const tmp_name = tmpFilename(&tmp_buf, filename);

            var file = try dir.createFile(io, tmp_name, .{
                .truncate = true,
                .permissions = note_permissions,
            });
            var closed = false;
            errdefer {
                if (!closed) file.close(io);
                dir.deleteFile(io, tmp_name) catch {};
            }

            try file.writeStreamingAll(io, val);
            file.close(io);
            closed = true;

            try dir.rename(tmp_name, dir, filename, io);

            return std.fmt.allocPrint(allocator, "Saved {s} ({d} bytes)\n", .{ k, val.len });
        },
        .delete => {
            const k = key orelse return error.InvalidKey;
            if (!isValidKey(k)) return error.InvalidKey;

            var dir = std.Io.Dir.cwd().openDir(io, store_dir, .{}) catch |err| switch (err) {
                error.FileNotFound => return error.NotFound,
                else => return err,
            };
            defer dir.close(io);

            var name_buf: [max_key_len + note_suffix.len]u8 = undefined;
            const filename = noteFilename(&name_buf, k);

            dir.deleteFile(io, filename) catch |err| switch (err) {
                error.FileNotFound => return error.NotFound,
                else => return err,
            };

            return std.fmt.allocPrint(allocator, "Deleted {s}\n", .{k});
        },
    }
}

test "isValidKey validates allowed characters and rejects traversal" {
    try std.testing.expect(isValidKey("project_notes"));
    try std.testing.expect(isValidKey("build-tips.v2"));
    try std.testing.expect(isValidKey("A"));
    const max_key: [max_key_len]u8 = @splat('a');
    const over_key: [max_key_len + 1]u8 = @splat('a');
    try std.testing.expect(isValidKey(&max_key));

    try std.testing.expect(!isValidKey(""));
    try std.testing.expect(!isValidKey(&over_key));
    try std.testing.expect(!isValidKey(".hidden"));
    try std.testing.expect(!isValidKey(".."));
    try std.testing.expect(!isValidKey("a..b"));
    try std.testing.expect(!isValidKey("dir/file"));
    try std.testing.expect(!isValidKey("dir\\file"));
    try std.testing.expect(!isValidKey("has space"));
    try std.testing.expect(!isValidKey("bad$key"));
}

test "looksLikeSecret detects credentials without false positives on prose" {
    try std.testing.expect(looksLikeSecret("-----BEGIN RSA PRIVATE KEY-----\nMIIE..."));
    try std.testing.expect(looksLikeSecret("-----BEGIN OPENSSH PRIVATE KEY-----"));
    try std.testing.expect(looksLikeSecret("sk-1234567890abcdef"));
    try std.testing.expect(looksLikeSecret("Authorization: Bearer sk-ant-api03-xyz"));
    try std.testing.expect(looksLikeSecret("token=ghp_1234567890abcdef1234567890abcdef1234"));
    try std.testing.expect(looksLikeSecret("AWS_ACCESS_KEY_ID=AKIAIOSFODNN7EXAMPLE"));
    try std.testing.expect(looksLikeSecret("slack: xoxb-1234567890-abcdef"));

    // Non-secret prose and boundary checks
    try std.testing.expect(!looksLikeSecret(""));
    try std.testing.expect(!looksLikeSecret("ab"));
    try std.testing.expect(!looksLikeSecret("Use zig build test for running the test suite."));
    try std.testing.expect(!looksLikeSecret("Check disk-usage and task-list before release."));
    try std.testing.expect(!looksLikeSecret("desk-lamp ask-user risk-free"));
    try std.testing.expect(!looksLikeSecret("Prefix note: BEGIN without dashes is fine."));
}

test "runMemoryOp full set/get/list/delete round-trip and guards" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const base_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base_dir);
    const store_dir = try std.fs.path.join(alloc, &.{ base_dir, "mem_store" });
    defer alloc.free(store_dir);

    // Empty / non-existent store lists empty
    const empty_list = try runMemoryOp(io, alloc, store_dir, .list, null, null);
    defer alloc.free(empty_list);
    try std.testing.expectEqualStrings("", empty_list);

    // Secret guard rejects credentials
    try std.testing.expectError(
        error.SecretDetected,
        runMemoryOp(io, alloc, store_dir, .set, "creds", "API_KEY=sk-proj-secret123"),
    );

    // Invalid key and oversized value checks
    try std.testing.expectError(
        error.InvalidKey,
        runMemoryOp(io, alloc, store_dir, .set, "../escape", "nope"),
    );
    try std.testing.expectError(
        error.MissingValue,
        runMemoryOp(io, alloc, store_dir, .set, "valid", null),
    );
    const too_big = try alloc.alloc(u8, max_value_bytes + 1);
    defer alloc.free(too_big);
    @memset(too_big, 'a');
    try std.testing.expectError(
        error.ValueTooLarge,
        runMemoryOp(io, alloc, store_dir, .set, "big", too_big),
    );

    // Set two entries out of alphabetical order
    const set_b = try runMemoryOp(io, alloc, store_dir, .set, "zeta", "second note");
    defer alloc.free(set_b);
    try std.testing.expect(std.mem.indexOf(u8, set_b, "zeta") != null);

    const set_a = try runMemoryOp(io, alloc, store_dir, .set, "alpha", "first");
    defer alloc.free(set_a);

    // Get reads back exact bytes
    const got_a = try runMemoryOp(io, alloc, store_dir, .get, "alpha", null);
    defer alloc.free(got_a);
    try std.testing.expectEqualStrings("first", got_a);

    // Overwrite existing key
    const set_a2 = try runMemoryOp(io, alloc, store_dir, .set, "alpha", "updated!");
    defer alloc.free(set_a2);
    const got_a2 = try runMemoryOp(io, alloc, store_dir, .get, "alpha", null);
    defer alloc.free(got_a2);
    try std.testing.expectEqualStrings("updated!", got_a2);

    // List returns sorted keys with byte sizes
    const listed = try runMemoryOp(io, alloc, store_dir, .list, null, null);
    defer alloc.free(listed);
    try std.testing.expectEqualStrings("alpha (8 bytes)\nzeta (11 bytes)\n", listed);

    // Delete removes note and subsequent get/delete returns NotFound
    const del_a = try runMemoryOp(io, alloc, store_dir, .delete, "alpha", null);
    defer alloc.free(del_a);
    try std.testing.expectError(error.NotFound, runMemoryOp(io, alloc, store_dir, .get, "alpha", null));
    try std.testing.expectError(error.NotFound, runMemoryOp(io, alloc, store_dir, .delete, "alpha", null));

    const listed_after = try runMemoryOp(io, alloc, store_dir, .list, null, null);
    defer alloc.free(listed_after);
    try std.testing.expectEqualStrings("zeta (11 bytes)\n", listed_after);
}
