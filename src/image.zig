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
    byte_len: usize = 0,
};

/// Metadata probed from an image file header without base64-encoding the body.
pub const ImageProbe = struct {
    mime: []const u8,
    byte_len: usize,
};

/// Where `appendUserMessageJson` wrote the `content` array, `start..end`.
pub const ContentSpan = struct {
    start: usize,
    end: usize,
};

/// Returns true if `path` has a supported raster image file extension
/// (`.png`, `.jpg`, `.jpeg`, `.webp`, `.gif`, ASCII case-insensitive).
pub fn hasImageExtension(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(ext, ".png") or
        std.ascii.eqlIgnoreCase(ext, ".jpg") or
        std.ascii.eqlIgnoreCase(ext, ".jpeg") or
        std.ascii.eqlIgnoreCase(ext, ".webp") or
        std.ascii.eqlIgnoreCase(ext, ".gif");
}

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

const b64_offset_lut16: @Vector(16, u8) = .{
    71, // 0: 'a' - 26 (indices 26..51)
    252, 252, 252, 252, 252, 252, 252, 252, 252, 252, // 1..10: '0' - 52 = -4 (indices 52..61)
    237, // 11: '+' - 62 = -19 (index 62)
    240, // 12: '/' - 63 = -16 (index 63)
    65, // 13: 'A' - 0 (indices 0..25)
    0,
    0,
};

inline fn encode32Avx2(in0: @Vector(16, u8), in1: @Vector(16, u8)) @Vector(32, u8) {
    const Vec32 = @Vector(32, u8);
    const IVec32 = @Vector(32, i8);
    const Vec16u16 = @Vector(16, u16);
    const Vec8u32 = @Vector(8, u32);

    const in32: Vec32 = std.simd.join(in0, in1);
    const shuf = @shuffle(u8, in32, undefined, [32]i32{
        1,  0,  2,  1,  4,  3,  5,  4,  7,  6,  8,  7,  10, 9,  11, 10,
        17, 16, 18, 17, 20, 19, 21, 20, 23, 22, 24, 23, 26, 25, 27, 26,
    });

    const v32: Vec8u32 = @bitCast(shuf);

    const t0: Vec16u16 = @bitCast(v32 & @as(Vec8u32, @splat(0x0fc0_fc00)));
    const mul_hi: Vec16u16 = .{
        0x0040, 0x0400, 0x0040, 0x0400, 0x0040, 0x0400, 0x0040, 0x0400,
        0x0040, 0x0400, 0x0040, 0x0400, 0x0040, 0x0400, 0x0040, 0x0400,
    };
    const t1 = asm ("vpmulhuw %[m], %[a], %[out]"
        : [out] "=x" (-> Vec16u16),
        : [a] "x" (t0),
          [m] "x" (mul_hi),
    );

    const t2: Vec16u16 = @bitCast(v32 & @as(Vec8u32, @splat(0x003f_03f0)));
    const mul_lo: Vec16u16 = .{
        0x0010, 0x0100, 0x0010, 0x0100, 0x0010, 0x0100, 0x0010, 0x0100,
        0x0010, 0x0100, 0x0010, 0x0100, 0x0010, 0x0100, 0x0010, 0x0100,
    };
    const t3 = asm ("vpmullw %[m], %[a], %[out]"
        : [out] "=x" (-> Vec16u16),
        : [a] "x" (t2),
          [m] "x" (mul_lo),
    );

    const indices: Vec32 = @bitCast(t1 | t3);
    const s: IVec32 = @bitCast(indices);

    const sat: Vec32 = indices -| @as(Vec32, @splat(51));
    const lut_idx: Vec32 = sat | @select(u8, s < @as(IVec32, @splat(26)), @as(Vec32, @splat(13)), @as(Vec32, @splat(0)));
    const lut32: Vec32 = std.simd.join(b64_offset_lut16, b64_offset_lut16);
    const offsets = asm ("vpshufb %[idx], %[tbl], %[out]"
        : [out] "=x" (-> Vec32),
        : [tbl] "x" (lut32),
          [idx] "x" (lut_idx),
    );
    return indices +% offsets;
}

inline fn encode16Ssse3(in: @Vector(16, u8)) @Vector(16, u8) {
    const Vec16 = @Vector(16, u8);
    const IVec16 = @Vector(16, i8);
    const Vec8u16 = @Vector(8, u16);
    const Vec4u32 = @Vector(4, u32);

    const shuf = @shuffle(u8, in, undefined, [16]i32{
        1,  0, 2,  1,
        4,  3, 5,  4,
        7,  6, 8,  7,
        10, 9, 11, 10,
    });

    const v32: Vec4u32 = @bitCast(shuf);

    const t0: Vec8u16 = @bitCast(v32 & @as(Vec4u32, @splat(0x0fc0_fc00)));
    const mul_hi: Vec8u16 = .{ 0x0040, 0x0400, 0x0040, 0x0400, 0x0040, 0x0400, 0x0040, 0x0400 };
    const t1 = asm ("pmulhuw %[m], %[a]"
        : [out] "=x" (-> Vec8u16),
        : [a] "0" (t0),
          [m] "x" (mul_hi),
    );

    const t2: Vec8u16 = @bitCast(v32 & @as(Vec4u32, @splat(0x003f_03f0)));
    const mul_lo: Vec8u16 = .{ 0x0010, 0x0100, 0x0010, 0x0100, 0x0010, 0x0100, 0x0010, 0x0100 };
    const t3 = asm ("pmullw %[m], %[a]"
        : [out] "=x" (-> Vec8u16),
        : [a] "0" (t2),
          [m] "x" (mul_lo),
    );

    const indices: Vec16 = @bitCast(t1 | t3);
    const s: IVec16 = @bitCast(indices);

    const sat: Vec16 = indices -| @as(Vec16, @splat(51));
    const lut_idx: Vec16 = sat | @select(u8, s < @as(IVec16, @splat(26)), @as(Vec16, @splat(13)), @as(Vec16, @splat(0)));
    const offsets = asm ("pshufb %[idx], %[tbl]"
        : [out] "=x" (-> Vec16),
        : [tbl] "0" (b64_offset_lut16),
          [idx] "x" (lut_idx),
    );
    return indices +% offsets;
}

inline fn encode16Sse2(src_ptr: [*]const u8) @Vector(16, u8) {
    const Vec16 = @Vector(16, u8);
    const IVec16 = @Vector(16, i8);
    const Vec4u32 = @Vector(4, u32);

    // Load 4 overlapping big-endian 32-bit words covering 12 input bytes (reads 13 bytes).
    // Avoids cross-byte vector shuffle on SSE2 targets without pshufb.
    const w0: u32 = std.mem.readInt(u32, src_ptr[0..4], .big);
    const w1: u32 = std.mem.readInt(u32, src_ptr[3..7], .big);
    const w2: u32 = std.mem.readInt(u32, src_ptr[6..10], .big);
    const w3: u32 = std.mem.readInt(u32, src_ptr[9..13], .big);
    const lo: u64 = @as(u64, w0) | (@as(u64, w1) << 32);
    const hi: u64 = @as(u64, w2) | (@as(u64, w3) << 32);
    const v: Vec4u32 = @bitCast(@Vector(2, u64){ lo, hi });

    const idx0 = v >> @splat(26);
    const idx1 = (v >> @splat(12)) & @as(Vec4u32, @splat(0x0000_3f00));
    const idx2 = (v << @splat(2)) & @as(Vec4u32, @splat(0x003f_0000));
    const idx3 = (v << @splat(16)) & @as(Vec4u32, @splat(0x3f00_0000));

    const indices: Vec16 = @bitCast((idx0 | idx1) | (idx2 | idx3));
    const s: IVec16 = @bitCast(indices);

    // Portable branchless SIMD offset mapping (SSE2 / NEON / WASM):
    // 0..25 -> +65, 26..51 -> +71, 52..61 -> -4, 62 -> -19, 63 -> -16.
    const d_lt26: Vec16 = @select(u8, s < @as(IVec16, @splat(26)), @as(Vec16, @splat(@bitCast(@as(i8, -6)))), @as(Vec16, @splat(0)));
    const d_gt51: Vec16 = @select(u8, s > @as(IVec16, @splat(51)), @as(Vec16, @splat(@bitCast(@as(i8, -75)))), @as(Vec16, @splat(0)));
    const d_eq62: Vec16 = @select(u8, s == @as(IVec16, @splat(62)), @as(Vec16, @splat(@bitCast(@as(i8, -15)))), @as(Vec16, @splat(0)));
    const d_eq63: Vec16 = @select(u8, s == @as(IVec16, @splat(63)), @as(Vec16, @splat(@bitCast(@as(i8, -12)))), @as(Vec16, @splat(0)));
    return (indices +% @as(Vec16, @splat(71))) +% (d_lt26 +% d_gt51) +% (d_eq62 +% d_eq63);
}

/// Fast RFC 4648 standard base64 encoder using SIMD 12-bytes-to-16-bytes
/// (and 24-to-32 AVX2 / 2x unrolled) Muła-Lemire vector encoding with a scalar tail.
noinline fn encodeBase64Fast(dst: []u8, src: []const u8) void {
    const builtin = @import("builtin");
    const is_little = comptime builtin.cpu.arch.endian() == .little;
    const has_avx2 = comptime builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
    const has_ssse3 = comptime builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .ssse3);

    const dst_ptr = dst.ptr;
    const src_ptr = src.ptr;
    var i: usize = 0;
    var out_i: usize = 0;

    if (is_little) {
        const Vec16 = @Vector(16, u8);

        if (has_avx2) {
            // 2x unrolled AVX2: 48 input bytes -> 64 output bytes per iteration.
            while (i + 52 <= src.len) : ({
                i += 48;
                out_i += 64;
            }) {
                const a0: Vec16 = src_ptr[i..][0..16].*;
                const a1: Vec16 = src_ptr[i + 12 ..][0..16].*;
                const b0: Vec16 = src_ptr[i + 24 ..][0..16].*;
                const b1: Vec16 = src_ptr[i + 36 ..][0..16].*;
                dst_ptr[out_i..][0..32].* = encode32Avx2(a0, a1);
                dst_ptr[out_i + 32 ..][0..32].* = encode32Avx2(b0, b1);
            }
            while (i + 28 <= src.len) : ({
                i += 24;
                out_i += 32;
            }) {
                const in0: Vec16 = src_ptr[i..][0..16].*;
                const in1: Vec16 = src_ptr[i + 12 ..][0..16].*;
                dst_ptr[out_i..][0..32].* = encode32Avx2(in0, in1);
            }
            while (i + 16 <= src.len) : ({
                i += 12;
                out_i += 16;
            }) {
                const in: Vec16 = src_ptr[i..][0..16].*;
                dst_ptr[out_i..][0..16].* = encode16Ssse3(in);
            }
        } else if (has_ssse3) {
            while (i + 28 <= src.len) : ({
                i += 24;
                out_i += 32;
            }) {
                const in0: Vec16 = src_ptr[i..][0..16].*;
                const in1: Vec16 = src_ptr[i + 12 ..][0..16].*;
                dst_ptr[out_i..][0..16].* = encode16Ssse3(in0);
                dst_ptr[out_i + 16 ..][0..16].* = encode16Ssse3(in1);
            }
            while (i + 16 <= src.len) : ({
                i += 12;
                out_i += 16;
            }) {
                const in: Vec16 = src_ptr[i..][0..16].*;
                dst_ptr[out_i..][0..16].* = encode16Ssse3(in);
            }
        } else {
            // 2x unrolled SSE2 / portable SIMD: 24 input bytes -> 32 output bytes.
            while (i + 25 <= src.len) : ({
                i += 24;
                out_i += 32;
            }) {
                dst_ptr[out_i..][0..16].* = encode16Sse2(src_ptr + i);
                dst_ptr[out_i + 16 ..][0..16].* = encode16Sse2(src_ptr + i + 12);
            }
            while (i + 13 <= src.len) : ({
                i += 12;
                out_i += 16;
            }) {
                dst_ptr[out_i..][0..16].* = encode16Sse2(src_ptr + i);
            }
        }
    }

    while (i + 3 <= src.len) : ({
        i += 3;
        out_i += 4;
    }) {
        const b0 = src_ptr[i];
        const b1 = src_ptr[i + 1];
        const b2 = src_ptr[i + 2];
        dst_ptr[out_i] = b64_alphabet[b0 >> 2];
        dst_ptr[out_i + 1] = b64_alphabet[((b0 & 0x03) << 4) | (b1 >> 4)];
        dst_ptr[out_i + 2] = b64_alphabet[((b1 & 0x0f) << 2) | (b2 >> 6)];
        dst_ptr[out_i + 3] = b64_alphabet[b2 & 0x3f];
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

    // Read the first chunk (at least 12 bytes for WebP header, or until EOF)
    // and sniff MIME magic bytes before enforcing the size limit or allocating
    // so non-image files return `UnsupportedImageFormat` rather than
    // `ImageTooLarge`.
    var buf: [64 * 1024]u8 = undefined;
    var first_len: usize = 0;
    var eof = false;
    while (first_len < 12) {
        const slice = buf[first_len..];
        const n = file.readStreaming(io, &.{slice}) catch |err| switch (err) {
            error.EndOfStream => {
                eof = true;
                break;
            },
            else => return err,
        };
        if (n == 0) {
            eof = true;
            break;
        }
        first_len += n;
    }

    if (first_len == 0) {
        return error.EmptyImage;
    }

    const mime = sniffMime(buf[0..first_len]) orelse return error.UnsupportedImageFormat;

    var expected_size: usize = 0;
    if (file.stat(io)) |st| {
        if (st.kind == .file) {
            if (st.size > max_image_bytes) {
                return error.ImageTooLarge;
            }
            expected_size = @intCast(st.size);
        }
    } else |_| {}

    if (eof) {
        const data_uri = try encodeDataUri(allocator, mime, buf[0..first_len]);
        return .{
            .path = path,
            .mime = mime,
            .data_uri = data_uri,
            .byte_len = first_len,
        };
    }

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);

    try raw.ensureTotalCapacity(allocator, @max(expected_size, first_len));
    raw.appendSliceAssumeCapacity(buf[0..first_len]);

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

    const data_uri = try encodeDataUri(allocator, mime, raw.items);
    return .{
        .path = path,
        .mime = mime,
        .data_uri = data_uri,
        .byte_len = raw.items.len,
    };
}

/// Validates an image file's magic bytes and reports its MIME type and size
/// without allocating or base64-encoding the payload.
pub noinline fn probeImageFile(io: std.Io, path: []const u8) !ImageProbe {
    @branchHint(.cold);
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var header: [12]u8 = undefined;
    var first_len: usize = 0;
    while (first_len < header.len) {
        const slice = header[first_len..];
        const n = file.readStreaming(io, &.{slice}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        first_len += n;
    }
    if (first_len == 0) return error.EmptyImage;
    const mime = sniffMime(header[0..first_len]) orelse return error.UnsupportedImageFormat;

    if (file.stat(io)) |st| {
        if (st.kind == .file) {
            if (st.size > max_image_bytes) return error.ImageTooLarge;
            return .{ .mime = mime, .byte_len = @intCast(st.size) };
        }
    } else |_| {}
    return .{ .mime = mime, .byte_len = first_len };
}

/// Appends a complete OpenAI-compatible multimodal user message JSON object to
/// `out`:
/// `{"role":"user","content":[{"type":"text","text":"..."},{"type":"image_url","image_url":{"url":"data:..."}}]}`
/// and answers where its `content` array landed.
pub noinline fn appendUserMessageJson(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    prompt: []const u8,
    images: []const ImageAttachment,
) error{OutOfMemory}!ContentSpan {
    @branchHint(.cold);
    var aw = std.Io.Writer.Allocating.fromArrayList(allocator, out);
    defer out.* = aw.toArrayList();

    return writeUserMessage(&aw.writer, prompt, images) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
}

fn writeUserMessage(w: *Io.Writer, prompt: []const u8, images: []const ImageAttachment) Io.Writer.Error!ContentSpan {
    try w.writeAll("{\"role\":\"user\",\"content\":");
    const start = w.end;
    try w.writeAll("[{\"type\":\"text\",\"text\":");
    try chat.writeJsonString(w, prompt);
    try w.writeByte('}');
    for (images) |img| {
        try w.writeAll(",{\"type\":\"image_url\",\"image_url\":{\"url\":");
        try chat.writeJsonString(w, img.data_uri);
        try w.writeAll("}}");
    }
    try w.writeByte(']');
    const end = w.end;
    try w.writeByte('}');
    return .{ .start = start, .end = end };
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
    _ = try appendUserMessageJson(alloc, &out, prompt, &images);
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

test "encodeBase64Fast matches std.base64 across lengths 0..4096 and all byte values" {
    var input: [4096]u8 = undefined;
    for (&input, 0..) |*b, idx| {
        b.* = @truncate((idx *% 131 +% 17) ^ (idx >> 2));
    }

    var actual: [std.base64.standard.Encoder.calcSize(4096)]u8 = undefined;
    var expected: [std.base64.standard.Encoder.calcSize(4096)]u8 = undefined;

    for (0..input.len + 1) |len| {
        const src = input[0..len];
        const out_len = std.base64.standard.Encoder.calcSize(len);
        encodeBase64Fast(actual[0..out_len], src);
        const std_out = std.base64.standard.Encoder.encode(expected[0..out_len], src);
        try std.testing.expectEqualStrings(std_out, actual[0..out_len]);
    }

    // Also test all 256 byte values in every lane alignment (0, 1, 2).
    var all_bytes: [256 + 2]u8 = undefined;
    for (0..256) |b| all_bytes[b] = @intCast(b);
    all_bytes[256] = 0x55;
    all_bytes[257] = 0xaa;
    for (0..3) |offset| {
        const src = all_bytes[offset .. offset + 256];
        const out_len = std.base64.standard.Encoder.calcSize(src.len);
        encodeBase64Fast(actual[0..out_len], src);
        const std_out = std.base64.standard.Encoder.encode(expected[0..out_len], src);
        try std.testing.expectEqualStrings(std_out, actual[0..out_len]);
    }
}

test "hasImageExtension, probeImageFile, and appendUserMessageJson handle supported formats" {
    try std.testing.expect(hasImageExtension("shot.png"));
    try std.testing.expect(hasImageExtension("/tmp/PHOTO.JPG"));
    try std.testing.expect(hasImageExtension("img.JpEg"));
    try std.testing.expect(hasImageExtension("anim.gif"));
    try std.testing.expect(hasImageExtension("frame.webp"));
    try std.testing.expect(!hasImageExtension("notes.txt"));
    try std.testing.expect(!hasImageExtension("icon.svg"));
    try std.testing.expect(!hasImageExtension("Makefile"));

    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const webp = "RIFF\x24\x00\x00\x00WEBPVP8 ";
    try tmp.dir.writeFile(io, .{ .sub_path = "frame.webp", .data = webp });
    const base = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);
    const webp_path = try std.fs.path.join(alloc, &.{ base, "frame.webp" });
    defer alloc.free(webp_path);

    const probe = try probeImageFile(io, webp_path);
    try std.testing.expectEqualStrings("image/webp", probe.mime);
    try std.testing.expectEqual(webp.len, probe.byte_len);

    const loaded = try loadImage(io, alloc, webp_path);
    defer alloc.free(loaded.data_uri);
    try std.testing.expectEqual(webp.len, loaded.byte_len);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.append(alloc, '[');
    const content = try appendUserMessageJson(alloc, &out, "hi", &.{loaded});
    try out.append(alloc, ']');
    try std.testing.expectEqual(@as(u8, '['), out.items[content.start]);
    try std.testing.expectEqual(@as(u8, ']'), out.items[content.end - 1]);
    const parsed_content = try std.json.parseFromSlice(std.json.Value, alloc, out.items[content.start..content.end], .{});
    defer parsed_content.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed_content.value.array.items.len);
}
