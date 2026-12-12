//! A `memcpy` and `memmove` that move a word at a time, for the `ReleaseSmall` build.
//!
//! Zig's compiler runtime copies a byte per iteration in that mode, about four instructions a byte,
//! and the request path copies its body through several writers: a full run spent 36% of its
//! instructions there. This one is under a fifth of that. It replaces the runtime's weak `memcpy` and `memmove`
//! only where the runtime's is the slow one: `ReleaseSmall` on Linux with no libc.
//!
//! The module is compiled with `-fno-builtin` (build.zig). Without it LLVM recognizes the loop below
//! as a copy and replaces it with a call to `memcpy`, which is this function.

const std = @import("std");
const builtin = @import("builtin");

const word = @sizeOf(u64);
const Vec = @Vector(16, u8);
const vec_size = @sizeOf(Vec);

/// Copies `len` bytes from `src` to `dest`, which must not overlap. Neither pointer needs alignment.
pub fn memcpyWords(noalias dest: ?[*]u8, noalias src: ?[*]const u8, len: usize) callconv(.c) ?[*]u8 {
    return copyWords(dest, src, len, .forward);
}

/// Copies `len` bytes from `src` to `dest`, where the ranges may overlap either way. Neither pointer needs alignment.
pub fn memmoveWords(dest: ?[*]u8, src: ?[*]const u8, len: usize) callconv(.c) ?[*]u8 {
    if (len == 0) return dest;
    const d = dest.?;
    const s = src.?;
    return copyWords(dest, src, len, if (@intFromPtr(d) <= @intFromPtr(s)) .forward else .backward);
}

/// Fills `len` bytes at `dest` with `val` using 16-byte SIMD stores.
pub fn memsetWords(dest: ?[*]u8, val: u8, len: usize) callconv(.c) ?[*]u8 {
    @setRuntimeSafety(false);
    if (len == 0) return dest;
    const d = dest.?;
    const v: Vec = @splat(val);
    var at: usize = 0;
    while (len - at >= 4 * vec_size) : (at += 4 * vec_size) {
        inline for (0..4) |lane| {
            @as(*align(1) Vec, @ptrCast(d + at + lane * vec_size)).* = v;
        }
    }
    while (len - at >= vec_size) : (at += vec_size) {
        @as(*align(1) Vec, @ptrCast(d + at)).* = v;
    }
    if (len - at >= word) {
        const w: u64 = @as(u64, val) *% 0x0101_0101_0101_0101;
        @as(*align(1) u64, @ptrCast(d + at)).* = w;
        at += word;
    }
    while (at < len) : (at += 1) d[at] = val;
    return dest;
}

// Neither pointer is `noalias` here, though `memcpyWords` promises it: this
// helper is also `memmoveWords`'s, whose ranges may overlap, and a `noalias`
// promise on an overlapping call licenses the compiler to move a lane's load
// after an earlier lane's store -- the reordering that corrupts a backward
// overlap. The non-overlapping promise stays on `memcpyWords` alone, where
// the C contract makes it true.
fn copyWords(dest: ?[*]u8, src: ?[*]const u8, len: usize, direction: enum { forward, backward }) ?[*]u8 {
    @setRuntimeSafety(false);
    if (len == 0) return dest;
    const d = dest.?;
    const s = src.?;
    if (direction == .backward) {
        var at: usize = len;
        while (at >= 4 * vec_size) {
            at -= 4 * vec_size;
            inline for (0..4) |lane| {
                const i = 3 - lane;
                @as(*align(1) Vec, @ptrCast(d + at + i * vec_size)).* = @as(*align(1) const Vec, @ptrCast(s + at + i * vec_size)).*;
            }
        }
        while (at >= vec_size) {
            at -= vec_size;
            @as(*align(1) Vec, @ptrCast(d + at)).* = @as(*align(1) const Vec, @ptrCast(s + at)).*;
        }
        while (at >= word) {
            at -= word;
            @as(*align(1) u64, @ptrCast(d + at)).* = @as(*align(1) const u64, @ptrCast(s + at)).*;
        }
        while (at > 0) {
            at -= 1;
            d[at] = s[at];
        }
        return dest;
    }
    var at: usize = 0;
    // `len - at` rather than `at + 4 * vec_size <= len`: `at <= len` is the
    // loop invariant, so the subtraction cannot underflow, where the
    // addition would wrap (in Release) for a `len` within one block of
    // `maxInt(usize)` and admit a block the destination has no room for.
    while (len - at >= 4 * vec_size) : (at += 4 * vec_size) {
        inline for (0..4) |lane| {
            @as(*align(1) Vec, @ptrCast(d + at + lane * vec_size)).* = @as(*align(1) const Vec, @ptrCast(s + at + lane * vec_size)).*;
        }
    }
    while (len - at >= vec_size) : (at += vec_size) {
        @as(*align(1) Vec, @ptrCast(d + at)).* = @as(*align(1) const Vec, @ptrCast(s + at)).*;
    }
    while (len - at >= word) : (at += word) {
        @as(*align(1) u64, @ptrCast(d + at)).* = @as(*align(1) const u64, @ptrCast(s + at)).*;
    }
    while (at < len) : (at += 1) d[at] = s[at];
    return dest;
}

comptime {
    if (builtin.mode == .small and builtin.target.os.tag == .linux and !builtin.link_libc and !builtin.is_test) {
        @export(&memcpyWords, .{ .name = "memcpy", .linkage = .strong });
        @export(&memmoveWords, .{ .name = "memmove", .linkage = .strong });
        @export(&memsetWords, .{ .name = "memset", .linkage = .strong });
    }
}

test "memcpyWords copies every length between every pair of alignments" {
    var src: [128]u8 = undefined;
    for (&src, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% 7);
    for (0..word + 1) |src_offset| {
        for (0..word + 1) |dest_offset| {
            for (0..100) |len| {
                var dest: [128]u8 = @splat(0xaa);
                const got = memcpyWords(dest[dest_offset..].ptr, src[src_offset..].ptr, len);
                try std.testing.expectEqual(@as(?[*]u8, dest[dest_offset..].ptr), got);
                try std.testing.expectEqualSlices(u8, src[src_offset..][0..len], dest[dest_offset..][0..len]);
                // Nothing before or after the destination range is touched.
                for (dest[0..dest_offset]) |byte| try std.testing.expectEqual(@as(u8, 0xaa), byte);
                for (dest[dest_offset + len ..]) |byte| try std.testing.expectEqual(@as(u8, 0xaa), byte);
            }
        }
    }
}

test "memcpyWords with a zero length accepts null pointers, as the C contract does" {
    try std.testing.expectEqual(@as(?[*]u8, null), memcpyWords(null, null, 0));
}

test "memmoveWords copies overlapping ranges in both directions" {
    var src: [128]u8 = undefined;
    for (&src, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% 7);
    for (0..29) |gap| {
        for (0..90) |len| {
            var buf: [128]u8 = src;
            const got = memmoveWords(buf[0..].ptr, buf[gap..].ptr, len);
            try std.testing.expectEqual(@as(?[*]u8, buf[0..].ptr), got);
            try std.testing.expectEqualSlices(u8, src[gap..][0..len], buf[0..len]);
            var buf2: [128]u8 = src;
            const got2 = memmoveWords(buf2[gap..].ptr, buf2[0..].ptr, len);
            try std.testing.expectEqual(@as(?[*]u8, buf2[gap..].ptr), got2);
            try std.testing.expectEqualSlices(u8, src[0..len], buf2[gap..][0..len]);
            // Bytes outside the destination range survive: a backward copy
            // that ran one lane too far would still prefix-match above.
            try std.testing.expectEqualSlices(u8, src[0..gap], buf2[0..gap]);
            try std.testing.expectEqualSlices(u8, src[gap + len ..], buf2[gap + len ..]);
        }
    }
}

test "memmoveWords with a zero length accepts null pointers, as the C contract does" {
    try std.testing.expectEqual(@as(?[*]u8, null), memmoveWords(null, null, 0));
}

test "memmoveWords copies disjoint ranges in both directions" {
    // The overlapping test above never moves a range wholly clear of the
    // other: there a wrong direction choice still copies the right bytes by
    // accident of overlap ordering, while a disjoint move exposes it, and
    // the bytes outside the destination range must survive untouched.
    var src: [128]u8 = undefined;
    for (&src, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% 7);
    for (0..word + 1) |dest_offset| {
        for (0..word + 1) |src_offset| {
            for (0..40) |len| {
                var dest: [128]u8 = @splat(0xaa);
                const got = memmoveWords(dest[dest_offset..].ptr, src[src_offset..].ptr, len);
                try std.testing.expectEqual(@as(?[*]u8, dest[dest_offset..].ptr), got);
                try std.testing.expectEqualSlices(u8, src[src_offset..][0..len], dest[dest_offset..][0..len]);
                for (dest[0..dest_offset]) |byte| try std.testing.expectEqual(@as(u8, 0xaa), byte);
                for (dest[dest_offset + len ..]) |byte| try std.testing.expectEqual(@as(u8, 0xaa), byte);
            }
        }
    }
    // A destination ahead of the source inside one buffer, clear of it.
    for ([_]struct { dest_at: usize, src_at: usize }{
        .{ .dest_at = 64, .src_at = 0 },
        .{ .dest_at = 9, .src_at = 0 },
        .{ .dest_at = 0, .src_at = 9 },
        .{ .dest_at = 100, .src_at = 0 },
    }) |pair| {
        for (0..28) |len| {
            var buf: [128]u8 = @splat(0xaa);
            @memcpy(buf[pair.src_at..][0..len], src[0..len]);
            const got = memmoveWords(buf[pair.dest_at..].ptr, buf[pair.src_at..].ptr, len);
            try std.testing.expectEqual(@as(?[*]u8, buf[pair.dest_at..].ptr), got);
            try std.testing.expectEqualSlices(u8, src[0..len], buf[pair.dest_at..][0..len]);
        }
    }
}

test "copyWords agrees byte for byte with std at lengths past the block loop" {
    // The length sweeps above stop below 100 bytes, so the unrolled
    // four-word block loop (`4 * word`) runs at most three times there:
    // a lane fault that only shows from the third block on, and a
    // forward disjoint move of that length (the disjoint sweeps stop at
    // 28 and 40), are never exercised. These lengths pin the block loop
    // itself -- many blocks, a block plus every tail below one block,
    // and the largest lengths the buffers hold -- against `std.mem`
    // byte for byte, in both directions and with every alignment pair.
    // A lane-order fault in either block loop reads here as a differing
    // byte; the final-output shape offers no reduction to hide one in.
    var src: [1024]u8 = undefined;
    for (&src, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% 7);
    const lengths = [_]usize{ 100, 127, 128, 129, 255, 256, 257, 511, 512, 513, 1000, 1023 };
    for (lengths) |len| {
        for (0..word + 1) |src_offset| {
            for (0..word + 1) |dest_offset| {
                if (src_offset + len > src.len or dest_offset + len > src.len) continue;
                var dest: [1024]u8 = @splat(0xaa);
                const got = memcpyWords(dest[dest_offset..].ptr, src[src_offset..].ptr, len);
                try std.testing.expectEqual(@as(?[*]u8, dest[dest_offset..].ptr), got);
                try std.testing.expectEqualSlices(u8, src[src_offset..][0..len], dest[dest_offset..][0..len]);
                // Nothing before or after the destination range is touched.
                for (dest[0..dest_offset]) |byte| try std.testing.expectEqual(@as(u8, 0xaa), byte);
                for (dest[dest_offset + len ..]) |byte| try std.testing.expectEqual(@as(u8, 0xaa), byte);
                // The same length disjoint through memmove.
                var moved: [1024]u8 = @splat(0xaa);
                const got_moved = memmoveWords(moved[dest_offset..].ptr, src[src_offset..].ptr, len);
                try std.testing.expectEqual(@as(?[*]u8, moved[dest_offset..].ptr), got_moved);
                try std.testing.expectEqualSlices(u8, src[src_offset..][0..len], moved[dest_offset..][0..len]);
                for (moved[0..dest_offset]) |byte| try std.testing.expectEqual(@as(u8, 0xaa), byte);
                for (moved[dest_offset + len ..]) |byte| try std.testing.expectEqual(@as(u8, 0xaa), byte);
            }
        }
    }
    // One buffer both ways at these lengths: an overlapping move past
    // three blocks is the backward block loop's many-iteration case, and
    // a gap smaller than one word makes every lane read bytes an earlier
    // store already wrote, which is the ordering the block unroll must keep.
    for ([_]struct { dest_at: usize, src_at: usize, len: usize }{
        .{ .dest_at = 0, .src_at = 1, .len = 1000 },
        .{ .dest_at = 1, .src_at = 0, .len = 1000 },
        .{ .dest_at = 0, .src_at = 7, .len = 513 },
        .{ .dest_at = 7, .src_at = 0, .len = 513 },
        .{ .dest_at = 24, .src_at = 0, .len = 1000 },
        .{ .dest_at = 0, .src_at = 24, .len = 1000 },
    }) |pair| {
        var buf: [1024]u8 = @splat(0xaa);
        @memcpy(buf[pair.src_at..][0..pair.len], src[0..pair.len]);
        var want: [1024]u8 = @splat(0xaa);
        @memcpy(want[pair.src_at..][0..pair.len], src[0..pair.len]);
        @memmove(want[pair.dest_at..][0..pair.len], want[pair.src_at..][0..pair.len]);
        const got = memmoveWords(buf[pair.dest_at..].ptr, buf[pair.src_at..].ptr, pair.len);
        try std.testing.expectEqual(@as(?[*]u8, buf[pair.dest_at..].ptr), got);
        try std.testing.expectEqualSlices(u8, &want, &buf);
    }
}

test "memmoveWords with a zero length accepts a null source, as the C contract does" {
    var dest: [4]u8 = undefined;
    try std.testing.expectEqual(@as(?[*]u8, dest[0..].ptr), memmoveWords(dest[0..].ptr, null, 0));
}

test "memsetWords fills every length and alignment without touching neighbours" {
    const lengths = [_]usize{ 0, 1, 7, 8, 9, 15, 16, 17, 31, 32, 63, 64, 65, 127, 128, 255, 257 };
    for (lengths) |len| {
        for (0..vec_size + 1) |off| {
            var buf: [300]u8 = @splat(0xaa);
            const got = memsetWords(buf[off..].ptr, 0x5c, len);
            try std.testing.expectEqual(@as(?[*]u8, buf[off..].ptr), got);
            for (buf[0..off]) |b| try std.testing.expectEqual(@as(u8, 0xaa), b);
            for (buf[off..][0..len]) |b| try std.testing.expectEqual(@as(u8, 0x5c), b);
            for (buf[off + len ..]) |b| try std.testing.expectEqual(@as(u8, 0xaa), b);
        }
    }
    try std.testing.expectEqual(@as(?[*]u8, null), memsetWords(null, 0x5c, 0));
}
