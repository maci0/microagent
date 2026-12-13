//! Multimodal `--image <path>` attachment loading, MIME sniffing, base64
//! data-URI encoding, and OpenAI-compatible user message JSON serialization.
//!
//! All heavy paths are marked `noinline` with `@branchHint(.cold)` so runs
//! without `--image` pay zero hot-path overhead.

const std = @import("std");
const chat = @import("chat.zig");
const Io = std.Io;

/// Maximum size of a single attached image file (10 MiB).
pub const max_image_bytes: usize = 10 * 1024 * 1024;

/// Maximum number of images that may be attached to a single prompt.
pub const max_images: usize = 8;

/// A validated image attachment ready to be embedded in a user message.
pub const ImageAttachment = struct {
    path: []const u8,
    mime: []const u8,
    data_uri: []u8,
};

/// Identifies a supported image format from its magic bytes, or returns `null`
/// if the header does not match PNG, JPEG, GIF, or WebP.
pub fn sniffMime(bytes: []const u8) ?[]const u8 {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) {
        return "image/png";
    }
    if (bytes.len >= 3 and bytes[0] == 0xff and bytes[1] == 0xd8 and bytes[2] == 0xff) {
        return "image/jpeg";
    }
    if (bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"))) {
        return "image/gif";
    }
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) {
        return "image/webp";
    }
    return null;
}

const b64_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

const b64_pair_lut: [4096]u16 = blk: {
    @setEvalBranchQuota(10000);
    var table: [4096]u16 = undefined;
    for (0..64) |hi| {
        for (0..64) |lo| {
            table[(hi << 6) | lo] = @bitCast([2]u8{ b64_alphabet[hi], b64_alphabet[lo] });
        }
    }
    break :blk table;
};

/// Fast RFC 4648 standard base64 encoder using a 4096-entry 2-char LUT and
/// 12-bytes-to-16-bytes unrolled 64-bit loads/stores.
noinline fn encodeBase64Fast(dst: []u8, src: []const u8) void {
    const is_little = comptime @import("builtin").cpu.arch.endian() == .little;
    const dst_ptr = dst.ptr;
    const src_ptr = src.ptr;
    var i: usize = 0;
    var out_i: usize = 0;

    if (is_little) {
        while (i + 14 <= src.len) : ({
            i += 12;
            out_i += 16;
        }) {
            const w0 = std.mem.readInt(u64, src_ptr[i..][0..8], .big);
            const w1 = std.mem.readInt(u64, src_ptr[i + 6 ..][0..8], .big);

            const o0: u64 = @as(u64, b64_pair_lut[w0 >> 52]) |
                (@as(u64, b64_pair_lut[(w0 >> 40) & 0xfff]) << 16) |
                (@as(u64, b64_pair_lut[(w0 >> 28) & 0xfff]) << 32) |
                (@as(u64, b64_pair_lut[(w0 >> 16) & 0xfff]) << 48);

            const o1: u64 = @as(u64, b64_pair_lut[w1 >> 52]) |
                (@as(u64, b64_pair_lut[(w1 >> 40) & 0xfff]) << 16) |
                (@as(u64, b64_pair_lut[(w1 >> 28) & 0xfff]) << 32) |
                (@as(u64, b64_pair_lut[(w1 >> 16) & 0xfff]) << 48);

            dst_ptr[out_i..][0..8].* = @bitCast(o0);
            dst_ptr[out_i + 8 ..][0..8].* = @bitCast(o1);
        }

        while (i + 8 <= src.len) : ({
            i += 6;
            out_i += 8;
        }) {
            const w = std.mem.readInt(u64, src_ptr[i..][0..8], .big);
            const o: u64 = @as(u64, b64_pair_lut[w >> 52]) |
                (@as(u64, b64_pair_lut[(w >> 40) & 0xfff]) << 16) |
                (@as(u64, b64_pair_lut[(w >> 28) & 0xfff]) << 32) |
                (@as(u64, b64_pair_lut[(w >> 16) & 0xfff]) << 48);
            dst_ptr[out_i..][0..8].* = @bitCast(o);
        }
    }

    while (i + 3 <= src.len) : ({
        i += 3;
        out_i += 4;
    }) {
        const v: u32 = (@as(u32, src_ptr[i]) << 16) | (@as(u32, src_ptr[i + 1]) << 8) | src_ptr[i + 2];
        dst_ptr[out_i..][0..2].* = @bitCast(b64_pair_lut[v >> 12]);
        dst_ptr[out_i + 2 ..][0..2].* = @bitCast(b64_pair_lut[v & 0xfff]);
    }

    const rem = src.len - i;
    if (rem == 1) {
        const b0 = src_ptr[i];
        dst_ptr[out_i] = b64_alphabet[b0 >> 2];
        dst_ptr[out_i + 1] = b64_alphabet[(b0 & 0x03) << 4];
        dst_ptr[out_i + 2] = '=';
        dst_ptr[out_i + 3] = '=';
    } else if (rem == 2) {
        const b0 = src_ptr[i];
        const b1 = src_ptr[i + 1];
        dst_ptr[out_i] = b64_alphabet[b0 >> 2];
        dst_ptr[out_i + 1] = b64_alphabet[((b0 & 0x03) << 4) | (b1 >> 4)];
        dst_ptr[out_i + 2] = b64_alphabet[(b1 & 0x0f) << 2];
        dst_ptr[out_i + 3] = '=';
    }
}

/// Encodes `bytes` as a `data:<mime>;base64,<base64>` URI in a single
/// allocation.
pub noinline fn encodeDataUri(allocator: std.mem.Allocator, mime: []const u8, bytes: []const u8) ![]u8 {
    @branchHint(.cold);
    const prefix = "data:";
    const mid = ";base64,";
    const b64_len = std.base64.standard.Encoder.calcSize(bytes.len);
    const total_len = prefix.len + mime.len + mid.len + b64_len;

    const buf = try allocator.alloc(u8, total_len);
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len .. prefix.len + mime.len], mime);
    const mid_start = prefix.len + mime.len;
    @memcpy(buf[mid_start .. mid_start + mid.len], mid);
    const b64_start = mid_start + mid.len;
    encodeBase64Fast(buf[b64_start..], bytes);
    return buf;
}

/// Reads an image file at `path` (capped at `max_image_bytes`), validates its
/// magic bytes, and returns an `ImageAttachment` whose `data_uri` is allocated
/// from `allocator`.
pub noinline fn loadImage(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !ImageAttachment {
    @branchHint(.cold);
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    if (file.stat(io)) |st| {
        if (st.kind == .file and st.size > max_image_bytes) {
            return error.ImageTooLarge;
        }
    } else |_| {}

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);

    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const remaining = (max_image_bytes + 1) - raw.items.len;
        const slice = buf[0..@min(buf.len, remaining)];
        const n = file.readStreaming(io, &.{slice}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        if (raw.items.len + n > max_image_bytes) {
            return error.ImageTooLarge;
        }
        try raw.appendSlice(allocator, slice[0..n]);
    }

    if (raw.items.len == 0) {
        return error.EmptyImage;
    }

    const mime = sniffMime(raw.items) orelse return error.UnsupportedImageFormat;
    const data_uri = try encodeDataUri(allocator, mime, raw.items);
    return .{
        .path = path,
        .mime = mime,
        .data_uri = data_uri,
    };
}

/// Appends a complete OpenAI-compatible multimodal user message JSON object to
/// `out`:
/// `{"role":"user","content":[{"type":"text","text":"..."},{"type":"image_url","image_url":{"url":"data:..."}}]}`
pub noinline fn appendUserMessageJson(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    prompt: []const u8,
    images: []const ImageAttachment,
) !void {
    @branchHint(.cold);
    var aw = std.Io.Writer.Allocating.fromArrayList(allocator, out);
    defer out.* = aw.toArrayList();

    writeUserMessage(&aw.writer, prompt, images) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
}

fn writeUserMessage(w: *Io.Writer, prompt: []const u8, images: []const ImageAttachment) Io.Writer.Error!void {
    try w.writeAll("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":");
    try chat.writeJsonString(w, prompt);
    try w.writeByte('}');
    for (images) |img| {
        try w.writeAll(",{\"type\":\"image_url\",\"image_url\":{\"url\":");
        try chat.writeJsonString(w, img.data_uri);
        try w.writeAll("}}");
    }
    try w.writeAll("]}");
}

test "sniffMime recognizes PNG, JPEG, GIF, and WebP and rejects invalid inputs" {
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";
    const jpeg = "\xff\xd8\xff\xe0\x00\x10JFIF";
    const gif87 = "GIF87a\x01\x00\x01\x00";
    const gif89 = "GIF89a\x01\x00\x01\x00";
    const webp = "RIFF\x24\x00\x00\x00WEBPVP8 ";

    try std.testing.expectEqualStrings("image/png", sniffMime(png).?);
    try std.testing.expectEqualStrings("image/jpeg", sniffMime(jpeg).?);
    try std.testing.expectEqualStrings("image/gif", sniffMime(gif87).?);
    try std.testing.expectEqualStrings("image/gif", sniffMime(gif89).?);
    try std.testing.expectEqualStrings("image/webp", sniffMime(webp).?);

    // Invalid, short, and near-miss inputs
    try std.testing.expectEqual(@as(?[]const u8, null), sniffMime(""));
    try std.testing.expectEqual(@as(?[]const u8, null), sniffMime("\x89PNG\r\n\x1a"));
    try std.testing.expectEqual(@as(?[]const u8, null), sniffMime("\xff\xd8"));
    try std.testing.expectEqual(@as(?[]const u8, null), sniffMime("GIF88a"));
    try std.testing.expectEqual(@as(?[]const u8, null), sniffMime("RIFF\x00\x00\x00\x00WAVE"));
    try std.testing.expectEqual(@as(?[]const u8, null), sniffMime("RIFF\x00\x00\x00\x00WEB"));
    try std.testing.expectEqual(@as(?[]const u8, null), sniffMime("plain text"));
}

test "encodeDataUri builds exact data URI" {
    const alloc = std.testing.allocator;

    const uri = try encodeDataUri(alloc, "image/png", "hello");
    defer alloc.free(uri);
    try std.testing.expectEqualStrings("data:image/png;base64,aGVsbG8=", uri);

    const png_hdr = "\x89PNG\r\n\x1a\n";
    const uri_png = try encodeDataUri(alloc, "image/png", png_hdr);
    defer alloc.free(uri_png);
    try std.testing.expectEqualStrings("data:image/png;base64,iVBORw0KGgo=", uri_png);

    const uri_empty = try encodeDataUri(alloc, "image/gif", "");
    defer alloc.free(uri_empty);
    try std.testing.expectEqualStrings("data:image/gif;base64,", uri_empty);
}

test "loadImage loads valid PNG and rejects empty and unsupported files" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const png_bytes = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.png", .data = png_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "not an image" });
    try tmp.dir.writeFile(io, .{ .sub_path = "empty.png", .data = "" });

    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);

    const png_path = try std.fs.path.join(alloc, &.{ base, "sample.png" });
    defer alloc.free(png_path);
    const txt_path = try std.fs.path.join(alloc, &.{ base, "notes.txt" });
    defer alloc.free(txt_path);
    const empty_path = try std.fs.path.join(alloc, &.{ base, "empty.png" });
    defer alloc.free(empty_path);

    const img = try loadImage(io, alloc, png_path);
    defer alloc.free(img.data_uri);
    try std.testing.expectEqualStrings(png_path, img.path);
    try std.testing.expectEqualStrings("image/png", img.mime);
    try std.testing.expect(std.mem.startsWith(u8, img.data_uri, "data:image/png;base64,"));

    const expected_uri = try encodeDataUri(alloc, "image/png", png_bytes);
    defer alloc.free(expected_uri);
    try std.testing.expectEqualStrings(expected_uri, img.data_uri);

    try std.testing.expectError(error.UnsupportedImageFormat, loadImage(io, alloc, txt_path));
    try std.testing.expectError(error.EmptyImage, loadImage(io, alloc, empty_path));
}

test "appendUserMessageJson emits valid OpenAI-compatible JSON with escaping" {
    const alloc = std.testing.allocator;

    const uri1 = try encodeDataUri(alloc, "image/png", "\x89PNG\r\n\x1a\n");
    defer alloc.free(uri1);
    const uri2 = try encodeDataUri(alloc, "image/jpeg", "\xff\xd8\xff\xe0");
    defer alloc.free(uri2);

    const images = [_]ImageAttachment{
        .{ .path = "a.png", .mime = "image/png", .data_uri = uri1 },
        .{ .path = "b.jpg", .mime = "image/jpeg", .data_uri = uri2 },
    };

    const prompt = "Describe \"this\" \\ line1\nline2\t\x01";

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "[");
    try appendUserMessageJson(alloc, &out, prompt, &images);
    try out.appendSlice(alloc, "]");

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.items, .{});
    defer parsed.deinit();

    const arr = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 1), arr.len);

    const msg = arr[0].object;
    try std.testing.expectEqualStrings("user", msg.get("role").?.string);

    const content = msg.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), content.len);

    try std.testing.expectEqualStrings("text", content[0].object.get("type").?.string);
    try std.testing.expectEqualStrings(prompt, content[0].object.get("text").?.string);

    try std.testing.expectEqualStrings("image_url", content[1].object.get("type").?.string);
    try std.testing.expectEqualStrings(uri1, content[1].object.get("image_url").?.object.get("url").?.string);

    try std.testing.expectEqualStrings("image_url", content[2].object.get("type").?.string);
    try std.testing.expectEqualStrings(uri2, content[2].object.get("image_url").?.object.get("url").?.string);
}
