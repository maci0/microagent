//! Opt-in, zero-libc, SSRF-safe web fetch module.
//!
//! Fetches `http://` and `https://` URLs through `std.http.Client` with:
//! - SSRF protection (`isBlockedHost`) checked before the initial request and
//!   before every redirect hop (never connecting to a blocked host).
//! - Bounded response body reads up to `max_bytes` (capped at
//!   `max_allowed_bytes`), appending `\n[truncated]` when truncated.
//! - Fast single-pass HTML-to-text extraction (`stripHtmlToText`) for
//!   `text/html` responses.
//! - Overall request timeout (`default_timeout_ms`) via `std.Io.Select`.

const std = @import("std");
const Io = std.Io;

pub const default_max_bytes: usize = 32 * 1024;
pub const max_allowed_bytes: usize = 256 * 1024;
pub const default_timeout_ms: u32 = 15_000;

const max_redirects: usize = 5;
const truncated_suffix = "\n[truncated]";
const user_agent = "microagent/fetch";

/// Returns `true` if `host` is empty, a local/internal hostname, or a
/// loopback, private, link-local, CGNAT, multicast, or reserved IPv4/IPv6
/// literal.
pub fn isBlockedHost(host: []const u8) bool {
    if (host.len == 0) return true;

    // Reject control characters and whitespace in hostnames.
    for (host) |c| {
        if (c <= 0x20 or c == 0x7f) return true;
    }

    // Handle bracketed IPv6 literals such as `[::1]` or `[fe80::1%eth0]`.
    if (host[0] == '[' or host[host.len - 1] == ']') {
        if (host.len < 3 or host[0] != '[' or host[host.len - 1] != ']') return true;
        const inner = stripIpv6Zone(host[1 .. host.len - 1]);
        const ip6 = parseIpv6(inner) orelse return true;
        return isBlockedIpv6(ip6);
    }

    // Unbracketed IPv6 literal (contains ':').
    if (std.mem.indexOfScalar(u8, host, ':') != null) {
        const inner = stripIpv6Zone(host);
        const ip6 = parseIpv6(inner) orelse return true;
        return isBlockedIpv6(ip6);
    }

    // Normalize trailing dots (FQDN form such as `localhost.`).
    var h = host;
    while (h.len > 0 and h[h.len - 1] == '.') {
        h = h[0 .. h.len - 1];
    }
    if (h.len == 0) return true;

    // Blocked special-use domain names (case-insensitive).
    if (std.ascii.eqlIgnoreCase(h, "localhost") or
        std.ascii.endsWithIgnoreCase(h, ".localhost") or
        std.ascii.endsWithIgnoreCase(h, ".local") or
        std.ascii.endsWithIgnoreCase(h, ".internal") or
        std.ascii.eqlIgnoreCase(h, "home.arpa") or
        std.ascii.endsWithIgnoreCase(h, ".home.arpa"))
    {
        return true;
    }

    // Dotted-quad IPv4 literal.
    if (parseIpv4(h)) |ip4| {
        return isBlockedIpv4(ip4);
    }

    // Single-integer decimal IPv4 literal (e.g. `2130706433` == `127.0.0.1`).
    if (parseDecimalIpv4(h)) |ip4| {
        return isBlockedIpv4(ip4);
    }

    return false;
}

fn stripIpv6Zone(s: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, s, '%')) |idx| {
        return s[0..idx];
    }
    return s;
}

fn isBlockedIpv4(ip: [4]u8) bool {
    // 0.0.0.0/8 ("this network")
    if (ip[0] == 0) return true;
    // 10.0.0.0/8 (RFC 1918)
    if (ip[0] == 10) return true;
    // 100.64.0.0/10 (RFC 6598 CGNAT)
    if (ip[0] == 100 and (ip[1] & 0xc0) == 64) return true;
    // 127.0.0.0/8 (loopback)
    if (ip[0] == 127) return true;
    // 169.254.0.0/16 (link-local / cloud metadata)
    if (ip[0] == 169 and ip[1] == 254) return true;
    // 172.16.0.0/12 (RFC 1918)
    if (ip[0] == 172 and (ip[1] & 0xf0) == 16) return true;
    // 192.168.0.0/16 (RFC 1918)
    if (ip[0] == 192 and ip[1] == 168) return true;
    // 224.0.0.0/4 (multicast) and 240.0.0.0/4 (reserved / broadcast)
    if (ip[0] >= 224) return true;
    return false;
}

fn isBlockedIpv6(ip: [16]u8) bool {
    // :: (unspecified) and ::1 (loopback)
    var prefix_zero = true;
    for (ip[0..15]) |b| {
        if (b != 0) {
            prefix_zero = false;
            break;
        }
    }
    if (prefix_zero and (ip[15] == 0 or ip[15] == 1)) return true;

    // fc00::/7 (unique local addresses)
    if ((ip[0] & 0xfe) == 0xfc) return true;
    // fe80::/10 (link-local)
    if (ip[0] == 0xfe and (ip[1] & 0xc0) == 0x80) return true;
    // ff00::/8 (multicast)
    if (ip[0] == 0xff) return true;

    // IPv4-mapped ::ffff:a.b.c.d (::ffff:0:0/96)
    var mapped_zero = true;
    for (ip[0..10]) |b| {
        if (b != 0) {
            mapped_zero = false;
            break;
        }
    }
    if (mapped_zero and ip[10] == 0xff and ip[11] == 0xff) {
        return isBlockedIpv4(ip[12..16].*);
    }

    return false;
}

fn parseIpv4(s: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var octet_idx: usize = 0;
    var i: usize = 0;

    while (octet_idx < 4) : (octet_idx += 1) {
        if (i >= s.len) return null;
        var val: u16 = 0;
        var digits: usize = 0;
        while (i < s.len and s[i] != '.') : (i += 1) {
            const c = s[i];
            if (c < '0' or c > '9') return null;
            digits += 1;
            if (digits > 3) return null;
            val = val * 10 + (c - '0');
            if (val > 255) return null;
        }
        if (digits == 0) return null;
        out[octet_idx] = @intCast(val);
        if (octet_idx < 3) {
            if (i >= s.len or s[i] != '.') return null;
            i += 1;
        }
    }

    if (i != s.len) return null;
    return out;
}

fn parseDecimalIpv4(s: []const u8) ?[4]u8 {
    if (s.len == 0 or s.len > 10) return null;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
    }
    const n = std.fmt.parseInt(u32, s, 10) catch return null;
    return .{
        @intCast((n >> 24) & 0xff),
        @intCast((n >> 16) & 0xff),
        @intCast((n >> 8) & 0xff),
        @intCast(n & 0xff),
    };
}

fn parseIpv6(s: []const u8) ?[16]u8 {
    if (s.len < 2) return null;

    var head: [8]u16 = @splat(0);
    var head_len: usize = 0;
    var tail: [8]u16 = @splat(0);
    var tail_len: usize = 0;
    var seen_compress = false;

    var i: usize = 0;
    if (s[0] == ':') {
        if (s.len < 2 or s[1] != ':') return null;
        seen_compress = true;
        i = 2;
    }

    while (i < s.len) {
        // Check for embedded IPv4 tail (e.g. `::ffff:127.0.0.1`).
        const group_start = i;
        var has_dot = false;
        while (i < s.len and s[i] != ':') : (i += 1) {
            if (s[i] == '.') has_dot = true;
        }
        const group = s[group_start..i];

        if (has_dot) {
            // IPv4 tail must be the final component.
            if (i != s.len) return null;
            const ip4 = parseIpv4(group) orelse return null;
            const hi: u16 = (@as(u16, ip4[0]) << 8) | ip4[1];
            const lo: u16 = (@as(u16, ip4[2]) << 8) | ip4[3];
            if (seen_compress) {
                if (head_len + tail_len + 2 > 8) return null;
                tail[tail_len] = hi;
                tail[tail_len + 1] = lo;
                tail_len += 2;
            } else {
                if (head_len + 2 > 8) return null;
                head[head_len] = hi;
                head[head_len + 1] = lo;
                head_len += 2;
            }
            break;
        }

        if (group.len == 0 or group.len > 4) return null;
        const val = parseHexU16(group) orelse return null;
        if (seen_compress) {
            if (head_len + tail_len + 1 > 8) return null;
            tail[tail_len] = val;
            tail_len += 1;
        } else {
            if (head_len + 1 > 8) return null;
            head[head_len] = val;
            head_len += 1;
        }

        if (i == s.len) break;
        // s[i] == ':'
        i += 1;
        if (i == s.len) return null; // trailing single ':'
        if (s[i] == ':') {
            if (seen_compress) return null; // more than one `::`
            seen_compress = true;
            i += 1;
            if (i == s.len) break; // trailing `::`
        }
    }

    var groups: [8]u16 = @splat(0);
    if (seen_compress) {
        if (head_len + tail_len >= 8) return null;
        @memcpy(groups[0..head_len], head[0..head_len]);
        const tail_start = 8 - tail_len;
        @memcpy(groups[tail_start..8], tail[0..tail_len]);
    } else {
        if (head_len != 8) return null;
        groups = head;
    }

    var out: [16]u8 = undefined;
    for (groups, 0..) |g, idx| {
        out[idx * 2] = @intCast((g >> 8) & 0xff);
        out[idx * 2 + 1] = @intCast(g & 0xff);
    }
    return out;
}

fn parseHexU16(s: []const u8) ?u16 {
    var val: u16 = 0;
    for (s) |c| {
        const digit: u16 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        val = (val << 4) | digit;
    }
    return val;
}

const tag_char_class: [256]u8 = blk: {
    var lut: [256]u8 = @splat(0);
    lut['>'] = 1;
    lut['/'] = 1;
    lut[' '] = 1;
    lut['\t'] = 1;
    lut['\n'] = 1;
    lut['\r'] = 1;
    lut['"'] = 2;
    lut['\''] = 2;
    break :blk lut;
};

const WsState = enum(u8) {
    start = 0, // no content emitted yet
    none = 1, // content emitted, no pending whitespace
    space = 2, // pending single ' '
    nl1_block = 3, // pending '\n' from block tag (absorbs one following literal \n)
    nl1 = 4, // pending '\n'
    nl2 = 5, // pending "\n\n"
};

/// Branchless whitespace state transition table indexed by `[tag_effect][ws]`:
/// - `0`: inline/no-op tag (identity)
/// - `1`: block tag (p, div, h1..h6, li, tr, section, article, pre, blockquote)
/// - `2`: `<br>` tag
const tag_ws_table = [3][6]WsState{
    .{ .start, .none, .space, .nl1_block, .nl1, .nl2 },
    .{ .start, .nl1_block, .nl1_block, .nl1_block, .nl1, .nl2 },
    .{ .start, .nl1, .nl1, .nl2, .nl2, .nl2 },
};

const nl_ws_next = [6]WsState{ .start, .nl1, .nl1, .nl1, .nl2, .nl2 };

const ws_flush_bytes = [6][2]u8{
    .{ 0, 0 }, // start
    .{ 0, 0 }, // none
    .{ ' ', 0 }, // space
    .{ '\n', 0 }, // nl1_block
    .{ '\n', 0 }, // nl1
    .{ '\n', '\n' }, // nl2
};
const ws_flush_len = [6]u8{ 0, 0, 1, 1, 1, 2 };

/// Branchless flush when at least 2 bytes of spare room exist in `out_ptr`
/// (always guaranteed inside the `i + 32 <= html.len` fast loop).
inline fn flushWsFast(out_ptr: [*]u8, out_len: *usize, ws: *WsState) void {
    const s = @backingInt(ws.*);
    out_ptr[out_len.*..][0..2].* = ws_flush_bytes[s];
    out_len.* += ws_flush_len[s];
    ws.* = .none;
}

inline fn flushWs(out_ptr: [*]u8, out_len: *usize, ws: *WsState) void {
    const s = @backingInt(ws.*);
    if (s >= 2) {
        out_ptr[out_len.*] = if (s == 2) ' ' else '\n';
        out_len.* += 1;
        if (s == 5) {
            out_ptr[out_len.*] = '\n';
            out_len.* += 1;
        }
    }
    ws.* = .none;
}

inline fn trimTrailingSpaceIfNone(out_ptr: [*]u8, out_len: *usize, ws: WsState) void {
    // Only `.none` can have a trailing space in `out_ptr`, and `out_ptr[0]` is a 0 sentinel.
    out_len.* -= @as(usize, @intFromBool(ws == .none)) &
        @as(usize, @intFromBool(out_ptr[out_len.* -| 1] == ' '));
}

const is_entity_start: [256]bool = blk: {
    var lut: [256]bool = @splat(false);
    lut['a'] = true;
    lut['l'] = true;
    lut['g'] = true;
    lut['q'] = true;
    lut['n'] = true;
    lut['#'] = true;
    break :blk lut;
};

const CloseTagSpec = struct {
    expected: u64,
    mask: u64,
    case_or: u64,
    len: u8,
};

const close_tag_specs = [4]CloseTagSpec{
    // 0 -> skip_script (kind 3): "</script" (8 bytes)
    .{
        .expected = @bitCast(@as([8]u8, "</script".*)),
        .mask = 0xffff_ffff_ffff_ffff,
        .case_or = 0x2020_2020_2020_0000,
        .len = 6,
    },
    // 1 -> skip_style (kind 4): "</style" (7 bytes)
    .{
        .expected = @bitCast(@as([8]u8, "</style\x00".*)),
        .mask = 0x00ff_ffff_ffff_ffff,
        .case_or = 0x0020_2020_2020_0000,
        .len = 5,
    },
    // 2 -> skip_noscript (kind 5): "</noscri" (8 bytes, + "pt" checked)
    .{
        .expected = @bitCast(@as([8]u8, "</noscri".*)),
        .mask = 0xffff_ffff_ffff_ffff,
        .case_or = 0x2020_2020_2020_0000,
        .len = 8,
    },
    // 3 -> skip_svg (kind 6): "</svg" (5 bytes)
    .{
        .expected = @bitCast(@as([8]u8, "</svg\x00\x00\x00".*)),
        .mask = 0x0000_00ff_ffff_ffff,
        .case_or = 0x0000_0020_2020_0000,
        .len = 3,
    },
};

noinline fn findClosingTagSlow(html: []const u8, from: usize, kind_idx: u8) usize {
    const spec = close_tag_specs[kind_idx - 3];
    const name_len: usize = spec.len;
    const Vec = @Vector(16, u8);
    const v_lt: Vec = @splat('<');
    var pos = from;
    while (pos + 2 + name_len < html.len) {
        var rel: usize = pos;
        while (rel + 64 <= html.len) {
            const c0: Vec = html[rel..][0..16].*;
            const c1: Vec = html[rel + 16 ..][0..16].*;
            const c2: Vec = html[rel + 32 ..][0..16].*;
            const c3: Vec = html[rel + 48 ..][0..16].*;
            const e0 = c0 == v_lt;
            const e1 = c1 == v_lt;
            const e2 = c2 == v_lt;
            const e3 = c3 == v_lt;
            const any: u16 = @bitCast((e0 | e1) | (e2 | e3));
            if (any != 0) {
                const m0: u16 = @bitCast(e0);
                if (m0 != 0) {
                    rel += @ctz(m0);
                    break;
                }
                const m1: u16 = @bitCast(e1);
                if (m1 != 0) {
                    rel += 16 + @ctz(m1);
                    break;
                }
                const m2: u16 = @bitCast(e2);
                if (m2 != 0) {
                    rel += 32 + @as(usize, @ctz(m2));
                    break;
                }
                const m3: u16 = @bitCast(e3);
                rel += 48 + @as(usize, @ctz(m3));
                break;
            }
            rel += 64;
        } else {
            while (rel + 16 <= html.len) {
                const c0: Vec = html[rel..][0..16].*;
                const m0: u16 = @bitCast(c0 == v_lt);
                if (m0 != 0) {
                    rel += @ctz(m0);
                    break;
                }
                rel += 16;
            } else {
                while (rel < html.len and html[rel] != '<') : (rel += 1) {}
                if (rel >= html.len) return html.len;
            }
        }
        const name_end = rel + 2 + name_len;
        if (name_end >= html.len) return html.len;
        if (rel + 8 <= html.len) {
            const w: u64 = @bitCast(html[rel..][0..8].*);
            if (((w | spec.case_or) & spec.mask) == spec.expected) {
                if (name_len != 8 or eqlLowerFixed("pt", html[rel + 8 ..][0..2])) {
                    const after = html[name_end];
                    if (after == '>') return name_end + 1;
                    if (isTagNameEnd(after)) {
                        const gt = findByteSimd(html, name_end, '>') orelse return html.len;
                        return gt + 1;
                    }
                }
            }
        } else if (html[rel + 1] == '/') {
            if (name_len == 3 and eqlLowerFixed("svg", html[rel + 2 ..][0..3])) {
                const after = html[name_end];
                if (after == '>') return name_end + 1;
                if (isTagNameEnd(after)) {
                    const gt = findByteSimd(html, name_end, '>') orelse return html.len;
                    return gt + 1;
                }
            }
        }
        pos = rel + 1;
    }
    return html.len;
}

inline fn findClosingTagInline(html: []const u8, from: usize, kind_idx: u8) usize {
    const spec = close_tag_specs[kind_idx - 3];
    const name_len: usize = spec.len;
    const Vec = @Vector(16, u8);
    const v_lt: Vec = @splat('<');
    var pos = from;
    while (pos + 2 + name_len < html.len) {
        if (pos + 16 > html.len) return findClosingTagSlow(html, pos, kind_idx);
        const c_peel: Vec = html[pos..][0..16].*;
        const m_peel: u16 = @bitCast(c_peel == v_lt);
        if (m_peel == 0) return findClosingTagSlow(html, pos + 16, kind_idx);
        const rel = pos + @ctz(m_peel);
        const name_end = rel + 2 + name_len;
        if (name_end >= html.len) return html.len;
        if (rel + 8 <= html.len) {
            const w: u64 = @bitCast(html[rel..][0..8].*);
            if (((w | spec.case_or) & spec.mask) == spec.expected) {
                if (name_len != 8 or eqlLowerFixed("pt", html[rel + 8 ..][0..2])) {
                    const after = html[name_end];
                    if (after == '>') return name_end + 1;
                    if (isTagNameEnd(after)) {
                        const gt = findByteSimd(html, name_end, '>') orelse return html.len;
                        return gt + 1;
                    }
                }
            }
        } else {
            return findClosingTagSlow(html, rel, kind_idx);
        }
        pos = rel + 1;
    }
    return html.len;
}

const LoopState = struct {
    i: usize,
    out_len: usize,
    ws: WsState,
};

/// Fast single-pass HTML-to-text extractor.
///
/// - Skips `<script>`, `<style>`, `<noscript>`, `<svg>` blocks
///   (case-insensitive) and `<!-- ... -->` comments.
/// - Strips `<...>` tags; inserts a newline for block tags (`p`, `div`, `br`,
///   `li`, `tr`, `h1`..`h6`, `section`, `article`, `pre`, `blockquote`) when
///   needed.
/// - Decodes common HTML entities (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&#39;`,
///   `&apos;`, `&nbsp;`, `&#xNN;`, `&#NN;`).
/// - Collapses runs of spaces/tabs to a single space and >2 consecutive
///   newlines to 2 newlines; trims leading/trailing whitespace.
pub fn stripHtmlToText(allocator: std.mem.Allocator, html: []const u8) ![]u8 {
    if (html.len == 0) return allocator.alloc(u8, 0);

    // Extracted text never exceeds the input HTML byte length.
    // Invariant: `out_len + pending_ws_bytes <= i` holds at all times, so
    // `out_len + 32 <= html.len` whenever `i + 32 <= html.len`.
    const buf = try allocator.alloc(u8, html.len);
    errdefer allocator.free(buf);
    const out_ptr = buf.ptr;
    out_ptr[0] = 0; // sentinel so `out_ptr[out_len -| 1] == ' '` is safe even when out_len == 0
    var out_len: usize = 0;
    var ws: WsState = .start;

    const Vec = @Vector(16, u8);
    const v_sp: Vec = @splat(' ');
    const v_lt: Vec = @splat('<');
    const v_amp: Vec = @splat('&');

    var i: usize = 0;

    // Hot loop: while >= 32 bytes remain, all 16/32-byte SIMD loads/stores,
    // branchless 2-byte whitespace flushes, and SWAR u64 tag/entity checks are
    // guaranteed in-bounds. Cold paths take/return state by value so hot vars
    // stay in registers.
    while (i + 32 <= html.len) {
        const c = html[i];
        if (c == '<') {
            var pos = i + 1;
            const first = html[pos];
            if (first == '!') {
                @branchHint(.unlikely);
                i = skipCommentOrBang(html, i);
                continue;
            }

            const is_closing = first == '/';
            pos += @intFromBool(is_closing);

            // Pure-GPR SWAR tag scanner (zero XMM->GPR domain crossing):
            // Load 8 bytes starting at `pos` and locate `>` (0x3e) in 4 GPR ops.
            const w: u64 = @bitCast(html[pos..][0..8].*);
            // Ultra-fast branchless 1-char tag path (`<p>`, `</p>`, `<b>`, `</b>`, `<a>`, `<i>`):
            if (html[pos + 1] == '>') {
                const b0: u8 = html[pos];
                if (b0 >= '0') {
                    i = pos + 2;
                    const is_p: u8 = @intFromBool((b0 | 0x20) == 'p');
                    out_len -= @as(usize, @intFromBool(ws == .none)) &
                        @as(usize, is_p) &
                        @as(usize, @intFromBool(out_ptr[out_len -| 1] == ' '));
                    ws = tag_ws_table[is_p][@backingInt(ws)];
                    continue;
                }
            }

            const gt_xor: u64 = w ^ 0x3e3e_3e3e_3e3e_3e3e;
            const gt_has: u64 = (gt_xor -% 0x0101_0101_0101_0101) & ~gt_xor & 0x8080_8080_8080_8080;

            if (gt_has != 0) {
                const gt_lsb: u64 = gt_has & (0 -% gt_has);
                const mask: u64 = (gt_lsb >> 7) -% 1;
                const name_w: u64 = (w | 0x2020_2020_2020_2020) & mask;
                const slot: usize = @truncate((name_w *% tag_hash_magic) >> 58);
                const gt_off: usize = @as(usize, @ctz(gt_has)) >> 3;

                if (tag_expected64[slot] == name_w) {
                    const kind = tag_kind64[slot];
                    i = pos + gt_off + 1;
                    if (kind < 3) {
                        trimTrailingSpaceIfNone(out_ptr, &out_len, ws);
                        ws = tag_ws_table[kind][@backingInt(ws)];
                    } else if (!is_closing) {
                        i = findClosingTagInline(html, i, kind);
                    }
                    continue;
                }

                // Pure inline tag fast path (`<span>`, `<td>`, `<ul>`, etc.):
                const filled: u64 = (w & mask) | (~mask & 0x6161_6161_6161_6161);
                const has_low: u64 = (filled -% 0x3030_3030_3030_3030) & ~filled & 0x8080_8080_8080_8080;
                if (has_low == 0) {
                    i = pos + gt_off + 1;
                    continue;
                }
            }

            // Attribute or >=8-byte tag fallback (`<div class="...">`, `<noscript>`, `<blockquote>`, `<br/>`).
            const res = scanTagSlow(html, i, pos, w);
            if (res.tag_end == html.len) {
                i = html.len;
                break;
            }
            const name_len = res.name_len;
            const tag_end = res.tag_end;
            i = tag_end + 1;
            if (name_len > 0 and name_len <= 7) {
                const shift: u6 = @intCast(name_len * 8);
                const mask: u64 = (@as(u64, 1) << shift) -% 1;
                const name_w: u64 = (w | 0x2020_2020_2020_2020) & mask;
                const slot: usize = @truncate((name_w *% tag_hash_magic) >> 58);
                if (tag_expected64[slot] == name_w) {
                    const kind = tag_kind64[slot];
                    if (kind < 3) {
                        trimTrailingSpaceIfNone(out_ptr, &out_len, ws);
                        ws = tag_ws_table[kind][@backingInt(ws)];
                    } else if (!is_closing and !(tag_end > pos + name_len and html[tag_end - 1] == '/')) {
                        i = findClosingTagInline(html, i, kind);
                    }
                }
            } else if (name_len == 8 and !is_closing and eqlLowerFixed("noscript", html[pos..][0..8])) {
                if (!(tag_end > pos + 8 and html[tag_end - 1] == '/')) {
                    i = findClosingTagInline(html, i, @backingInt(TagKind.skip_noscript));
                }
            } else if (name_len == 10 and eqlLowerFixed("blockquote", html[pos..][0..10])) {
                trimTrailingSpaceIfNone(out_ptr, &out_len, ws);
                ws = tag_ws_table[1][@backingInt(ws)];
            }
            continue;
        }

        if (c > ' ' and c != '&') {
            flushWsFast(out_ptr, &out_len, &ws);

            // Peeled first 16-byte chunk: `i + 32 <= html.len` is already known and
            // `c > ' '` guarantees no leading space. Short runs (<16B) finish in one
            // vector without entering the 32-byte streaming loop.
            const first_c: Vec = html[i..][0..16].*;
            out_ptr[out_len..][0..16].* = first_c;
            const fsp: u16 = @bitCast((first_c < v_sp) | (first_c == v_lt) | (first_c == v_amp));
            const fws: u16 = @bitCast(first_c == v_sp);
            const fm: u16 = fsp | (fws & (fws >> 1));
            if (fm != 0) {
                const step: usize = @ctz(fm);
                i += step;
                out_len += step;
                continue;
            }
            i += 16;
            out_len += 16;

            // Zero-false-break 2x16-byte SIMD plain-text streamer for longer prose runs:
            var prev_sp: u16 = fws >> 15;
            while (i + 32 <= html.len) {
                const c0: Vec = html[i..][0..16].*;
                out_ptr[out_len..][0..16].* = c0;
                const sp0: u16 = @bitCast((c0 < v_sp) | (c0 == v_lt) | (c0 == v_amp));
                const ws0: u16 = @bitCast(c0 == v_sp);
                const m0: u16 = sp0 | (ws0 & ((ws0 >> 1) | prev_sp));
                if (m0 != 0) {
                    const step: usize = @ctz(m0);
                    i += step;
                    out_len += step;
                    break;
                }

                const c1: Vec = html[i + 16 ..][0..16].*;
                out_ptr[out_len + 16 ..][0..16].* = c1;
                const sp1: u16 = @bitCast((c1 < v_sp) | (c1 == v_lt) | (c1 == v_amp));
                const ws1: u16 = @bitCast(c1 == v_sp);
                const m1: u16 = sp1 | (ws1 & ((ws1 >> 1) | (ws0 >> 15)));
                if (m1 != 0) {
                    const step: usize = 16 + @ctz(m1);
                    i += step;
                    out_len += step;
                    break;
                }

                prev_sp = ws1 >> 15;
                i += 32;
                out_len += 32;
            }
            continue;
        }

        if (c == ' ') {
            if (ws == .none and out_ptr[out_len - 1] != ' ') {
                ws = .space;
            }
            i += 1;
            if (html[i] == ' ' or html[i] == '\t') {
                @branchHint(.unlikely);
                i = skipSpacesSimd(html, i + 1);
            }
            continue;
        }

        if (c == '&') {
            const next = html[i + 1];
            const is_amp = @as(u32, @bitCast(html[i + 1 ..][0..4].*)) == comptime @as(u32, @bitCast(@as([4]u8, "amp;".*)));
            if (is_amp or !is_entity_start[next]) {
                flushWsFast(out_ptr, &out_len, &ws);
                out_ptr[out_len] = '&';
                out_len += 1;
                i += if (is_amp) @as(usize, 5) else 1;
                continue;
            }
            const st = decodeEntitySlow(html, i, out_ptr, out_len, ws);
            i = st.i;
            out_len = st.out_len;
            ws = st.ws;
            continue;
        }

        if (c == '\n') {
            trimTrailingSpaceIfNone(out_ptr, &out_len, ws);
            ws = nl_ws_next[@backingInt(ws)];
            i += 1;
            continue;
        }

        const st = handleRareControl(html, i, c, out_ptr, out_len, ws);
        i = st.i;
        out_len = st.out_len;
        ws = st.ws;
    }

    if (i < html.len) {
        const st = stripHtmlTail(html, i, out_ptr, out_len, ws);
        out_len = st.out_len;
        ws = st.ws;
    }

    trimTrailingSpaceIfNone(out_ptr, &out_len, ws);

    if (out_len == html.len) return buf;
    if (allocator.resize(buf, out_len)) return buf[0..out_len];
    const shrunk = try allocator.alloc(u8, out_len);
    @memcpy(shrunk, buf[0..out_len]);
    allocator.free(buf);
    return shrunk;
}

noinline fn handleRareControl(html: []const u8, i_in: usize, c: u8, out_ptr: [*]u8, out_len_in: usize, ws_in: WsState) LoopState {
    var i = i_in;
    var out_len = out_len_in;
    var ws = ws_in;
    if (c == '\t') {
        if (ws == .none and out_ptr[out_len - 1] != ' ') {
            ws = .space;
        }
        i += 1;
        if (i < html.len and (html[i] == ' ' or html[i] == '\t')) {
            i = skipSpacesSimd(html, i + 1);
        }
    } else if (c == '\r') {
        i += 1 + @as(usize, @intFromBool(i + 1 < html.len and html[i + 1] == '\n'));
        trimTrailingSpaceIfNone(out_ptr, &out_len, ws);
        ws = nl_ws_next[@backingInt(ws)];
    } else {
        flushWsFast(out_ptr, &out_len, &ws);
        out_ptr[out_len] = c;
        out_len += 1;
        i += 1;
    }
    return .{ .i = i, .out_len = out_len, .ws = ws };
}

const TagScanResult = struct {
    name_len: usize,
    tag_end: usize,
};

noinline fn skipCommentOrBang(html: []const u8, lt_pos: usize) usize {
    const pos = lt_pos + 1;
    if (pos + 3 <= html.len and html[pos + 1] == '-' and html[pos + 2] == '-') {
        if (std.mem.indexOfPos(u8, html, pos + 3, "-->")) |end_idx| {
            return end_idx + 3;
        }
        return html.len;
    }
    const end = findTagEnd(html, pos) orelse return html.len;
    return end + 1;
}

noinline fn scanTagSlow(html: []const u8, lt_pos: usize, name_start: usize, w: u64) TagScanResult {
    // SWAR fast path for tags with attributes (e.g. `<div class="...">`, `<a href="...">`):
    // if a space appears within the first 8 bytes and no quote precedes it, skip the scalar loop.
    if (w != 0) {
        const sp_xor: u64 = w ^ 0x2020_2020_2020_2020;
        const sp_has: u64 = (sp_xor -% 0x0101_0101_0101_0101) & ~sp_xor & 0x8080_8080_8080_8080;
        if (sp_has != 0) {
            const sp_lsb: u64 = sp_has & (0 -% sp_has);
            const mask: u64 = (sp_lsb >> 7) -% 1;
            const filled: u64 = (w & mask) | (~mask & 0x6161_6161_6161_6161);
            const has_low: u64 = (filled -% 0x3030_3030_3030_3030) & ~filled & 0x8080_8080_8080_8080;
            if (has_low == 0) {
                const name_len: usize = @as(usize, @ctz(sp_has)) >> 3;
                const tag_end = findTagEnd(html, name_start + name_len) orelse html.len;
                return .{ .name_len = name_len, .tag_end = tag_end };
            }
        }
    }
    var pos = name_start;
    var has_quote = false;
    while (pos < html.len) : (pos += 1) {
        const cls = tag_char_class[html[pos]];
        if (cls != 0) {
            if (cls == 1) break;
            has_quote = true;
        }
    }
    const name_len = pos - name_start;
    const tag_end = if (!has_quote and pos < html.len and html[pos] == '>')
        pos
    else
        findTagEnd(html, if (has_quote) lt_pos + 1 else pos) orelse html.len;
    return .{ .name_len = name_len, .tag_end = tag_end };
}

noinline fn skipSpacesSimd(html: []const u8, start: usize) usize {
    const Vec = @Vector(16, u8);
    const v_sp: Vec = @splat(' ');
    const v_tab: Vec = @splat('\t');
    var i = start;
    while (i + 16 <= html.len) {
        const wchunk: Vec = html[i..][0..16].*;
        const non_ws: u16 = @bitCast((wchunk != v_sp) & (wchunk != v_tab));
        if (non_ws != 0) return i + @ctz(non_ws);
        i += 16;
    }
    while (i < html.len and (html[i] == ' ' or html[i] == '\t')) : (i += 1) {}
    return i;
}

noinline fn decodeEntitySlow(html: []const u8, i: usize, out_ptr: [*]u8, out_len_in: usize, ws_in: WsState) LoopState {
    var out_len = out_len_in;
    var ws = ws_in;
    if (i + 3 < html.len) entity: {
        switch (html[i + 1]) {
            'a' => {
                if (i + 4 < html.len and @as(u32, @bitCast(html[i + 1 ..][0..4].*)) == comptime @as(u32, @bitCast(@as([4]u8, "amp;".*)))) {
                    flushWs(out_ptr, &out_len, &ws);
                    out_ptr[out_len] = '&';
                    out_len += 1;
                    return .{ .i = i + 5, .out_len = out_len, .ws = ws };
                }
                if (i + 5 < html.len and @as(u32, @bitCast(html[i + 2 ..][0..4].*)) == comptime @as(u32, @bitCast(@as([4]u8, "pos;".*)))) {
                    flushWs(out_ptr, &out_len, &ws);
                    out_ptr[out_len] = '\'';
                    out_len += 1;
                    return .{ .i = i + 6, .out_len = out_len, .ws = ws };
                }
            },
            'l' => {
                if (html[i + 2] == 't' and html[i + 3] == ';') {
                    flushWs(out_ptr, &out_len, &ws);
                    out_ptr[out_len] = '<';
                    out_len += 1;
                    return .{ .i = i + 4, .out_len = out_len, .ws = ws };
                }
            },
            'g' => {
                if (html[i + 2] == 't' and html[i + 3] == ';') {
                    flushWs(out_ptr, &out_len, &ws);
                    out_ptr[out_len] = '>';
                    out_len += 1;
                    return .{ .i = i + 4, .out_len = out_len, .ws = ws };
                }
            },
            'q' => {
                if (i + 5 < html.len and @as(u32, @bitCast(html[i + 2 ..][0..4].*)) == comptime @as(u32, @bitCast(@as([4]u8, "uot;".*)))) {
                    flushWs(out_ptr, &out_len, &ws);
                    out_ptr[out_len] = '"';
                    out_len += 1;
                    return .{ .i = i + 6, .out_len = out_len, .ws = ws };
                }
            },
            'n' => {
                if (i + 5 < html.len and @as(u32, @bitCast(html[i + 2 ..][0..4].*)) == comptime @as(u32, @bitCast(@as([4]u8, "bsp;".*)))) {
                    if (ws == .none and out_ptr[out_len - 1] != ' ') {
                        ws = .space;
                    }
                    return .{ .i = i + 6, .out_len = out_len, .ws = ws };
                }
            },
            '#' => {
                if (decodeNumericEntity(html, i)) |decoded| {
                    for (decoded.bytes[0..decoded.len]) |b| {
                        switch (b) {
                            '\n', '\r' => {
                                trimTrailingSpaceIfNone(out_ptr, &out_len, ws);
                                ws = nl_ws_next[@backingInt(ws)];
                            },
                            ' ', '\t' => {
                                if (ws == .none and out_ptr[out_len - 1] != ' ') {
                                    ws = .space;
                                }
                            },
                            else => {
                                flushWs(out_ptr, &out_len, &ws);
                                out_ptr[out_len] = b;
                                out_len += 1;
                            },
                        }
                    }
                    return .{ .i = decoded.next, .out_len = out_len, .ws = ws };
                }
            },
            else => break :entity,
        }
    }
    flushWs(out_ptr, &out_len, &ws);
    out_ptr[out_len] = '&';
    out_len += 1;
    return .{ .i = i + 1, .out_len = out_len, .ws = ws };
}

noinline fn stripHtmlTail(html: []const u8, start: usize, out_ptr: [*]u8, out_len_in: usize, ws_in: WsState) LoopState {
    var i = start;
    var out_len = out_len_in;
    var ws = ws_in;
    while (i < html.len) {
        const c = html[i];
        if (c == '<') {
            var pos = i + 1;
            if (pos >= html.len) break;

            const first = html[pos];
            if (first == '!') {
                i = skipCommentOrBang(html, i);
                continue;
            }

            const is_closing = first == '/';
            if (is_closing) {
                pos += 1;
                if (pos >= html.len) break;
            }
            const name_start = pos;
            const res = scanTagSlow(html, i, name_start, 0);
            if (res.tag_end == html.len) break;

            const name_end = name_start + res.name_len;
            const tag_kind = classifyTag(html[name_start..name_end], is_closing);
            i = res.tag_end + 1;
            const kind = @backingInt(tag_kind);
            if (kind < 3) {
                const trim_bit: usize = @as(usize, @intFromBool(ws == .none)) &
                    @as(usize, @intFromBool(kind != 0)) &
                    @as(usize, @intFromBool(out_ptr[out_len -| 1] == ' '));
                out_len -= trim_bit;
                ws = tag_ws_table[kind][@backingInt(ws)];
            } else if (!(res.tag_end > name_end and html[res.tag_end - 1] == '/')) {
                i = findClosingTagInline(html, i, kind);
            }
            continue;
        }

        if (c > ' ' and c != '&') {
            flushWs(out_ptr, &out_len, &ws);
            while (i < html.len) {
                const ch = html[i];
                if (ch <= ' ' or ch == '<' or ch == '&') break;
                out_ptr[out_len] = ch;
                out_len += 1;
                i += 1;
            }
            continue;
        }

        if (c == ' ' or c == '\t') {
            if (ws == .none and out_ptr[out_len - 1] != ' ') {
                ws = .space;
            }
            i += 1;
            while (i < html.len and (html[i] == ' ' or html[i] == '\t')) : (i += 1) {}
            continue;
        }

        if (c == '&') {
            const st = decodeEntitySlow(html, i, out_ptr, out_len, ws);
            i = st.i;
            out_len = st.out_len;
            ws = st.ws;
            continue;
        }

        if (c == '\n') {
            trimTrailingSpaceIfNone(out_ptr, &out_len, ws);
            ws = nl_ws_next[@backingInt(ws)];
            i += 1;
            continue;
        }
        if (c == '\r') {
            if (i + 1 < html.len and html[i + 1] == '\n') {
                i += 2;
            } else {
                i += 1;
            }
            trimTrailingSpaceIfNone(out_ptr, &out_len, ws);
            ws = nl_ws_next[@backingInt(ws)];
            continue;
        }
        flushWs(out_ptr, &out_len, &ws);
        out_ptr[out_len] = c;
        out_len += 1;
        i += 1;
    }
    return .{ .i = i, .out_len = out_len, .ws = ws };
}

const TagKind = enum(u8) {
    none = 0,
    block = 1,
    br = 2,
    skip_script = 3,
    skip_style = 4,
    skip_noscript = 5,
    skip_svg = 6,
};

const TagHashSpec = struct { name: []const u8, kind: TagKind };
const tag_hash_specs = [_]TagHashSpec{
    .{ .name = "p", .kind = .block },
    .{ .name = "br", .kind = .br },
    .{ .name = "li", .kind = .block },
    .{ .name = "tr", .kind = .block },
    .{ .name = "h1", .kind = .block },
    .{ .name = "h2", .kind = .block },
    .{ .name = "h3", .kind = .block },
    .{ .name = "h4", .kind = .block },
    .{ .name = "h5", .kind = .block },
    .{ .name = "h6", .kind = .block },
    .{ .name = "div", .kind = .block },
    .{ .name = "pre", .kind = .block },
    .{ .name = "svg", .kind = .skip_svg },
    .{ .name = "style", .kind = .skip_style },
    .{ .name = "script", .kind = .skip_script },
    .{ .name = "section", .kind = .block },
    .{ .name = "article", .kind = .block },
};

fn packTagLower(comptime s: []const u8) u64 {
    var bytes: [8]u8 = @splat(0);
    for (s, 0..) |ch, idx| {
        bytes[idx] = ch | 0x20;
    }
    return @bitCast(bytes);
}

const tag_hash_magic: u64 = blk: {
    @setEvalBranchQuota(100_000);
    var seed: u64 = 0x9e37_79b9_7f4a_7c15;
    while (true) : (seed +%= 0x517c_c1b7_2722_0a95) {
        var used: [64]bool = @splat(false);
        var ok = true;
        for (tag_hash_specs) |s| {
            const key = packTagLower(s.name);
            const slot: usize = @truncate((key *% seed) >> 58);
            if (used[slot]) {
                ok = false;
                break;
            }
            used[slot] = true;
        }
        if (ok) break :blk seed;
    }
};

const tag_expected64: [64]u64 = blk: {
    var tbl: [64]u64 = @splat(0xffff_ffff_ffff_ffff);
    for (tag_hash_specs) |s| {
        const key = packTagLower(s.name);
        const slot: usize = @truncate((key *% tag_hash_magic) >> 58);
        tbl[slot] = key;
    }
    break :blk tbl;
};

const tag_kind64: [64]u8 = blk: {
    var tbl: [64]u8 = @splat(@backingInt(TagKind.none));
    for (tag_hash_specs) |s| {
        const key = packTagLower(s.name);
        const slot: usize = @truncate((key *% tag_hash_magic) >> 58);
        tbl[slot] = @backingInt(s.kind);
    }
    break :blk tbl;
};

inline fn isTagNameEnd(c: u8) bool {
    return c == '>' or c == '/' or c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

inline fn eqlLowerFixed(comptime target: []const u8, s: []const u8) bool {
    const n = target.len;
    if (n == 1) {
        return (s[0] | 0x20) == target[0];
    } else if (n == 2) {
        const a: u16 = @bitCast(s[0..2].*);
        const b: u16 = comptime @bitCast(target[0..2].*);
        return (a | 0x2020) == b;
    } else if (n == 3) {
        const a: u16 = @bitCast(s[0..2].*);
        const b: u16 = comptime @bitCast(target[0..2].*);
        return (a | 0x2020) == b and (s[2] | 0x20) == target[2];
    } else if (n == 5) {
        const a: u32 = @bitCast(s[0..4].*);
        const b: u32 = comptime @bitCast(target[0..4].*);
        return (a | 0x20202020) == b and (s[4] | 0x20) == target[4];
    } else if (n == 6) {
        const a: u32 = @bitCast(s[0..4].*);
        const b: u32 = comptime @bitCast(target[0..4].*);
        const c: u16 = @bitCast(s[4..6].*);
        const d: u16 = comptime @bitCast(target[4..6].*);
        return (a | 0x20202020) == b and (c | 0x2020) == d;
    } else if (n == 7) {
        const a: u32 = @bitCast(s[0..4].*);
        const b: u32 = comptime @bitCast(target[0..4].*);
        const c: u16 = @bitCast(s[4..6].*);
        const d: u16 = comptime @bitCast(target[4..6].*);
        return (a | 0x20202020) == b and (c | 0x2020) == d and (s[6] | 0x20) == target[6];
    } else if (n == 8) {
        const a: u64 = @bitCast(s[0..8].*);
        const b: u64 = comptime @bitCast(target[0..8].*);
        return (a | 0x2020202020202020) == b;
    } else if (n == 10) {
        const a: u64 = @bitCast(s[0..8].*);
        const b: u64 = comptime @bitCast(target[0..8].*);
        const c: u16 = @bitCast(s[8..10].*);
        const d: u16 = comptime @bitCast(target[8..10].*);
        return (a | 0x2020202020202020) == b and (c | 0x2020) == d;
    } else {
        @compileError("unsupported length");
    }
}

inline fn classifyTag(name: []const u8, is_closing: bool) TagKind {
    return switch (name.len) {
        1 => if (eqlLowerFixed("p", name)) .block else .none,
        2 => blk: {
            if (eqlLowerFixed("br", name)) break :blk .br;
            if (eqlLowerFixed("li", name) or eqlLowerFixed("tr", name)) break :blk .block;
            if ((name[0] | 0x20) == 'h' and name[1] >= '1' and name[1] <= '6') break :blk .block;
            break :blk .none;
        },
        3 => blk: {
            if (eqlLowerFixed("div", name) or eqlLowerFixed("pre", name)) break :blk .block;
            if (!is_closing and eqlLowerFixed("svg", name)) break :blk .skip_svg;
            break :blk .none;
        },
        5 => if (!is_closing and eqlLowerFixed("style", name)) .skip_style else .none,
        6 => if (!is_closing and eqlLowerFixed("script", name)) .skip_script else .none,
        7 => if (eqlLowerFixed("section", name) or eqlLowerFixed("article", name)) .block else .none,
        8 => if (!is_closing and eqlLowerFixed("noscript", name)) .skip_noscript else .none,
        10 => if (eqlLowerFixed("blockquote", name)) .block else .none,
        else => .none,
    };
}

inline fn findByteSimd(haystack: []const u8, from: usize, needle: u8) ?usize {
    const Vec = @Vector(16, u8);
    const v_n: Vec = @splat(needle);
    var pos = from;
    while (pos + 32 <= haystack.len) {
        const c0: Vec = haystack[pos..][0..16].*;
        const m0: u16 = @bitCast(c0 == v_n);
        if (m0 != 0) return pos + @ctz(m0);
        const c1: Vec = haystack[pos + 16 ..][0..16].*;
        const m1: u16 = @bitCast(c1 == v_n);
        if (m1 != 0) return pos + 16 + @ctz(m1);
        pos += 32;
    }
    while (pos + 16 <= haystack.len) : (pos += 16) {
        const c: Vec = haystack[pos..][0..16].*;
        const m: u16 = @bitCast(c == v_n);
        if (m != 0) return pos + @ctz(m);
    }
    while (pos < haystack.len) : (pos += 1) {
        if (haystack[pos] == needle) return pos;
    }
    return null;
}

fn findTagEnd(html: []const u8, start: usize) ?usize {
    var i = start;
    const Vec = @Vector(16, u8);
    const v_gt: Vec = @splat('>');
    const v_dq: Vec = @splat('"');
    const v_sq: Vec = @splat('\'');

    while (i + 16 <= html.len) {
        const chunk: Vec = html[i..][0..16].*;
        const gt_m: u16 = @bitCast(chunk == v_gt);
        const dq_m: u16 = @bitCast(chunk == v_dq);
        const sq_m: u16 = @bitCast(chunk == v_sq);
        const q_m: u16 = dq_m | sq_m;

        if (gt_m != 0 and (q_m == 0 or (q_m & ((gt_m & (0 -% gt_m)) -% 1)) == 0)) {
            return i + @ctz(gt_m);
        }
        if (q_m == 0) {
            i += 16;
            continue;
        }

        // Resolve quotes within this 16-byte chunk without reloading.
        var pos_in_chunk: u5 = 0;
        while (pos_in_chunk < 16) {
            const active_mask: u16 = @as(u16, 0xffff) << @intCast(pos_in_chunk);
            const g_rem: u16 = gt_m & active_mask;
            const q_rem: u16 = q_m & active_mask;
            if (g_rem != 0 and (q_rem == 0 or (q_rem & ((g_rem & (0 -% g_rem)) -% 1)) == 0)) {
                return i + @ctz(g_rem);
            }
            if (q_rem == 0) {
                i += 16;
                break;
            }
            const q_off: u5 = @intCast(@ctz(q_rem));
            const q_bit: u16 = @as(u16, 1) << @intCast(q_off);
            const is_dq = (dq_m & q_bit) != 0;
            if (q_off < 15) {
                const after_q: u16 = @as(u16, 0xffff) << @intCast(q_off + 1);
                const close_m: u16 = (if (is_dq) dq_m else sq_m) & after_q;
                if (close_m != 0) {
                    pos_in_chunk = @as(u5, @intCast(@ctz(close_m))) + 1;
                    continue;
                }
            }
            const close = findByteSimd(html, i + q_off + 1, if (is_dq) '"' else '\'') orelse return null;
            i = close + 1;
            break;
        } else {
            i += 16;
        }
    }

    while (i < html.len) : (i += 1) {
        const c = html[i];
        if (c == '>') return i;
        if (c == '"' or c == '\'') {
            const close = findByteSimd(html, i + 1, c) orelse return null;
            i = close;
        }
    }
    return null;
}

const DecodedEntity = struct {
    bytes: [4]u8,
    len: u3,
    next: usize,
};

fn decodeNumericEntity(html: []const u8, amp_pos: usize) ?DecodedEntity {
    const start = amp_pos + 2; // after "&#"
    const max_end = @min(html.len, amp_pos + 13);
    if (start >= max_end) return null;

    var pos = start;
    var cp_u32: u32 = 0;
    if (html[pos] == 'x' or html[pos] == 'X') {
        pos += 1;
        const digit_start = pos;
        while (pos < max_end) : (pos += 1) {
            const ch = html[pos];
            if (ch == ';') break;
            const digit: u32 = switch (ch) {
                '0'...'9' => ch - '0',
                'a'...'f' => ch - 'a' + 10,
                'A'...'F' => ch - 'A' + 10,
                else => return null,
            };
            cp_u32 = (cp_u32 << 4) | digit;
            if (cp_u32 > 0x10ffff) return null;
        } else return null;
        if (pos == digit_start) return null;
    } else {
        const digit_start = pos;
        while (pos < max_end) : (pos += 1) {
            const ch = html[pos];
            if (ch == ';') break;
            if (ch < '0' or ch > '9') return null;
            cp_u32 = cp_u32 * 10 + (ch - '0');
            if (cp_u32 > 0x10ffff) return null;
        } else return null;
        if (pos == digit_start) return null;
    }

    const cp: u21 = @intCast(cp_u32);
    if (cp == 0 or !std.unicode.utf8ValidCodepoint(cp)) return null;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return null;
    return .{ .bytes = buf, .len = n, .next = pos + 1 };
}

fn durationMs(ms: u64) Io.Timeout {
    return .{ .duration = .{ .raw = .{ .nanoseconds = ms *| std.time.ns_per_ms }, .clock = .awake } };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn validateUri(uri: std.Uri, allow_private: bool) !void {
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and
        !std.ascii.eqlIgnoreCase(uri.scheme, "https"))
    {
        return error.UnsupportedScheme;
    }
    const host_comp = uri.host orelse return error.InvalidUrl;
    var host_buf: [512]u8 = undefined;
    const host = host_comp.toRaw(&host_buf) catch return error.InvalidUrl;
    if (host.len == 0) return error.InvalidUrl;
    if (!allow_private and isBlockedHost(host)) {
        return error.BlockedHost;
    }
}

/// Fetches `url` over HTTP or HTTPS with SSRF protection, bounded body reads,
/// redirect validation, and automatic HTML-to-text extraction for `text/html`.
pub noinline fn fetchUrl(
    io: std.Io,
    arena: std.mem.Allocator,
    url: []const u8,
    max_bytes: usize,
    allow_private: bool,
) ![]u8 {
    @branchHint(.cold);

    const initial_uri = std.Uri.parse(url) catch return error.InvalidUrl;
    try validateUri(initial_uri, allow_private);

    const limit = @min(if (max_bytes == 0) default_max_bytes else max_bytes, max_allowed_bytes);

    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();

    const Timed = union(enum) {
        fetched: anyerror![]u8,
        expired: Io.Cancelable!void,
    };
    var slots: [2]Timed = undefined;
    var select: Io.Select(Timed) = .init(io, &slots);
    defer while (select.cancel()) |outcome| switch (outcome) {
        .fetched => |res| if (res) |slice| arena.free(slice) else |_| {},
        .expired => {},
    };

    try select.concurrent(.fetched, fetchUrlInner, .{ &client, arena, initial_uri, limit, allow_private });
    try select.concurrent(.expired, Io.Timeout.sleep, .{ durationMs(default_timeout_ms), io });

    return switch (try select.await()) {
        .fetched => |res| res,
        .expired => error.Timeout,
    };
}

fn fetchUrlInner(
    client: *std.http.Client,
    arena: std.mem.Allocator,
    initial_uri: std.Uri,
    limit: usize,
    allow_private: bool,
) ![]u8 {
    var current_uri = initial_uri;
    var redirect_storage: [16 * 1024]u8 = undefined;
    var aux_buf: []u8 = &redirect_storage;

    var hops: usize = 0;
    while (true) {
        var request = try client.request(.GET, current_uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .{ .override = user_agent },
            },
        });
        defer request.deinit();

        try request.sendBodiless();
        var head_buf: [8 * 1024]u8 = undefined;
        var response = try request.receiveHead(&head_buf);

        if (response.head.status.class() == .redirect) {
            if (hops >= max_redirects) return error.TooManyRedirects;
            const loc = response.head.location orelse return error.InvalidRedirect;
            if (loc.len == 0 or loc.len > aux_buf.len) return error.InvalidRedirect;
            @memcpy(aux_buf[0..loc.len], loc);
            const next_uri = current_uri.resolveInPlace(loc.len, &aux_buf) catch return error.InvalidRedirect;
            try validateUri(next_uri, allow_private);
            current_uri = next_uri;
            hops += 1;
            continue;
        }

        if (response.head.status.class() != .success) {
            return error.HttpStatusError;
        }

        const is_html = if (response.head.content_type) |ct|
            containsIgnoreCase(ct, "text/html")
        else
            false;

        var transfer: [16 * 1024]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = if (response.head.content_encoding == .identity)
            response.reader(&transfer)
        else
            try readerDecompressingCold(arena, &response, &transfer, &decompress);

        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(arena);

        var truncated = false;
        var chunk: [8 * 1024]u8 = undefined;
        while (true) {
            const remaining = limit - raw.items.len;
            const want = @min(chunk.len, remaining + 1);
            const n = reader.readSliceShort(chunk[0..want]) catch |err| switch (err) {
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            };
            if (n == 0) break;
            if (n > remaining) {
                try raw.appendSlice(arena, chunk[0..remaining]);
                truncated = true;
                break;
            }
            try raw.appendSlice(arena, chunk[0..n]);
        }

        if (is_html) {
            const text = try stripHtmlToText(arena, raw.items);
            if (!truncated) return text;
            defer arena.free(text);
            const out = try arena.alloc(u8, text.len + truncated_suffix.len);
            @memcpy(out[0..text.len], text);
            @memcpy(out[text.len..], truncated_suffix);
            return out;
        }

        if (truncated) {
            try raw.appendSlice(arena, truncated_suffix);
        }
        return raw.toOwnedSlice(arena);
    }
}

noinline fn readerDecompressingCold(
    arena: std.mem.Allocator,
    response: *std.http.Client.Response,
    transfer: []u8,
    decompress: *std.http.Decompress,
) !*std.Io.Reader {
    @branchHint(.cold);
    const decompress_buffer = try arena.alloc(u8, std.compress.flate.max_window_len);
    return response.readerDecompressing(transfer, decompress, decompress_buffer);
}

// ============================================================================
// Tests
// ============================================================================

test "isBlockedHost: hostnames and special-use domains" {
    try std.testing.expect(isBlockedHost(""));
    try std.testing.expect(isBlockedHost("."));
    try std.testing.expect(isBlockedHost("localhost"));
    try std.testing.expect(isBlockedHost("LOCALHOST"));
    try std.testing.expect(isBlockedHost("localhost."));
    try std.testing.expect(isBlockedHost("sub.localhost"));
    try std.testing.expect(isBlockedHost("a.b.localhost."));
    try std.testing.expect(isBlockedHost("printer.local"));
    try std.testing.expect(isBlockedHost("PRINTER.LOCAL."));
    try std.testing.expect(isBlockedHost("metadata.google.internal"));
    try std.testing.expect(isBlockedHost("router.home.arpa"));
    try std.testing.expect(isBlockedHost("home.arpa"));
    try std.testing.expect(isBlockedHost("bad host"));
    try std.testing.expect(isBlockedHost("bad\nhost"));

    try std.testing.expect(!isBlockedHost("example.com"));
    try std.testing.expect(!isBlockedHost("docs.ziglang.org"));
    try std.testing.expect(!isBlockedHost("notlocalhost.com"));
    try std.testing.expect(!isBlockedHost("mylocal.example.com"));
    try std.testing.expect(!isBlockedHost("internal.example.com"));
}

test "isBlockedHost: IPv4 ranges and public IPv4" {
    // Blocked ranges
    try std.testing.expect(isBlockedHost("0.0.0.0"));
    try std.testing.expect(isBlockedHost("0.255.255.255"));
    try std.testing.expect(isBlockedHost("10.0.0.1"));
    try std.testing.expect(isBlockedHost("10.255.255.255"));
    try std.testing.expect(isBlockedHost("100.64.0.1"));
    try std.testing.expect(isBlockedHost("100.127.255.254"));
    try std.testing.expect(isBlockedHost("127.0.0.1"));
    try std.testing.expect(isBlockedHost("127.255.255.254"));
    try std.testing.expect(isBlockedHost("169.254.169.254"));
    try std.testing.expect(isBlockedHost("172.16.0.1"));
    try std.testing.expect(isBlockedHost("172.31.255.255"));
    try std.testing.expect(isBlockedHost("192.168.0.1"));
    try std.testing.expect(isBlockedHost("192.168.255.255"));
    try std.testing.expect(isBlockedHost("224.0.0.1"));
    try std.testing.expect(isBlockedHost("239.255.255.255"));
    try std.testing.expect(isBlockedHost("240.0.0.1"));
    try std.testing.expect(isBlockedHost("255.255.255.255"));
    // Decimal integer form of 127.0.0.1
    try std.testing.expect(isBlockedHost("2130706433"));

    // Public IPv4 addresses allowed
    try std.testing.expect(!isBlockedHost("1.1.1.1"));
    try std.testing.expect(!isBlockedHost("8.8.8.8"));
    try std.testing.expect(!isBlockedHost("93.184.216.34"));
    try std.testing.expect(!isBlockedHost("100.63.255.255"));
    try std.testing.expect(!isBlockedHost("100.128.0.1"));
    try std.testing.expect(!isBlockedHost("172.15.255.255"));
    try std.testing.expect(!isBlockedHost("172.32.0.1"));
    try std.testing.expect(!isBlockedHost("192.167.1.1"));
    try std.testing.expect(!isBlockedHost("223.255.255.255"));
}

test "isBlockedHost: IPv6 literals with and without brackets" {
    // Unspecified & loopback
    try std.testing.expect(isBlockedHost("::"));
    try std.testing.expect(isBlockedHost("[::]"));
    try std.testing.expect(isBlockedHost("::1"));
    try std.testing.expect(isBlockedHost("[::1]"));
    try std.testing.expect(isBlockedHost("0:0:0:0:0:0:0:1"));

    // Unique local fc00::/7
    try std.testing.expect(isBlockedHost("fc00::1"));
    try std.testing.expect(isBlockedHost("[fd12:3456:789a::1]"));

    // Link-local fe80::/10
    try std.testing.expect(isBlockedHost("fe80::1"));
    try std.testing.expect(isBlockedHost("[fe80::1%eth0]"));
    try std.testing.expect(isBlockedHost("febf::1"));

    // Multicast ff00::/8
    try std.testing.expect(isBlockedHost("ff02::1"));
    try std.testing.expect(isBlockedHost("[ff00::1]"));

    // IPv4-mapped IPv6
    try std.testing.expect(isBlockedHost("::ffff:127.0.0.1"));
    try std.testing.expect(isBlockedHost("[::ffff:127.0.0.1]"));
    try std.testing.expect(isBlockedHost("::ffff:169.254.169.254"));
    try std.testing.expect(isBlockedHost("::ffff:10.0.0.1"));
    try std.testing.expect(isBlockedHost("::ffff:7f00:1"));

    // Malformed bracketed hosts
    try std.testing.expect(isBlockedHost("[]"));
    try std.testing.expect(isBlockedHost("[not-ipv6]"));
    try std.testing.expect(isBlockedHost("[::1"));

    // Public IPv6 allowed
    try std.testing.expect(!isBlockedHost("2606:2800:220:1:248:1893:25c8:1946"));
    try std.testing.expect(!isBlockedHost("[2606:2800:220:1:248:1893:25c8:1946]"));
    try std.testing.expect(!isBlockedHost("2001:4860:4860::8888"));
    try std.testing.expect(!isBlockedHost("::ffff:8.8.8.8"));
    try std.testing.expect(!isBlockedHost("[::ffff:1.1.1.1]"));
}

test "stripHtmlToText: skips script, style, noscript, svg, and comments" {
    const html =
        \\<!DOCTYPE html>
        \\<html>
        \\<head>
        \\  <title>Hello</title>
        \\  <STYLE type="text/css">body { color: red; }</STYLE>
        \\  <script>var x = "<b>nope</b>";</script>
        \\</head>
        \\<body>
        \\  <!-- secret comment -->
        \\  <noscript>Enable JS</noscript>
        \\  <svg viewBox="0 0 10 10"><path d="M0 0"/></svg>
        \\  <p>Visible text</p>
        \\</body>
        \\</html>
    ;
    const text = try stripHtmlToText(std.testing.allocator, html);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("Hello\n\nVisible text", text);
}

test "stripHtmlToText: entities and whitespace normalization" {
    const html =
        \\  <p>  A &amp; B &lt; C &gt; D &quot;E&quot; &#39;F&#39; &apos;G&apos;&nbsp;&nbsp;H  </p>
        \\
        \\
        \\
        \\  <div>&#65; &#x42; &#x2603; &unknown;</div>
        \\  <br><br><br>
        \\  <h1>Title</h1>
        \\  <ul><li>One</li><li>Two</li></ul>
    ;
    const text = try stripHtmlToText(std.testing.allocator, html);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "A & B < C > D \"E\" 'F' 'G' H\n\nA B \u{2603} &unknown;\n\nTitle\nOne\nTwo",
        text,
    );
}

test "stripHtmlToText: quoted > in attributes and self-closing svg" {
    const html =
        \\<div title="a > b">Hello</div><svg width="10" /><p>World</p>
    ;
    const text = try stripHtmlToText(std.testing.allocator, html);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("Hello\nWorld", text);
}

test "stripHtmlToText: SIMD boundaries, multi-word runs, CRLF, and edge cases" {
    const alloc = std.testing.allocator;

    // Empty input
    {
        const text = try stripHtmlToText(alloc, "");
        defer alloc.free(text);
        try std.testing.expectEqualStrings("", text);
    }

    // 16-byte boundary with trailing space at byte 15, single space at byte 16, double space across boundary
    {
        const html = "0123456789abcde " ++ "xyz_____________";
        const text = try stripHtmlToText(alloc, html);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("0123456789abcde xyz_____________", text);
    }
    {
        const html = "0123456789abcdef" ++ "  xyz___________";
        const text = try stripHtmlToText(alloc, html);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("0123456789abcdef xyz___________", text);
    }
    {
        const html = "0123456789abcde ";
        const text = try stripHtmlToText(alloc, html);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("0123456789abcde", text);
    }

    // Benchmark article block + CRLF + unclosed tag
    {
        const html = "<article><h2>Section</h2><p>Hello &amp; welcome to <b>microagent</b> &mdash; zero-libc tool.</p><script>var x=1;</script><style>.a{color:red}</style></article>\r\n<unclosed";
        const text = try stripHtmlToText(alloc, html);
        defer alloc.free(text);
        try std.testing.expectEqualStrings("Section\nHello & welcome to microagent &mdash; zero-libc tool.", text);
    }
}

test "fetchUrl: scheme validation and SSRF host blocking" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    try std.testing.expectError(error.UnsupportedScheme, fetchUrl(io, alloc, "file:///etc/passwd", default_max_bytes, false));
    try std.testing.expectError(error.UnsupportedScheme, fetchUrl(io, alloc, "ftp://example.com/a", default_max_bytes, false));
    try std.testing.expectError(error.InvalidUrl, fetchUrl(io, alloc, "not a url", default_max_bytes, false));
    try std.testing.expectError(error.BlockedHost, fetchUrl(io, alloc, "http://localhost/secret", default_max_bytes, false));
    try std.testing.expectError(error.BlockedHost, fetchUrl(io, alloc, "http://127.0.0.1:8080/secret", default_max_bytes, false));
    try std.testing.expectError(error.BlockedHost, fetchUrl(io, alloc, "http://169.254.169.254/latest/meta-data/", default_max_bytes, false));
    try std.testing.expectError(error.BlockedHost, fetchUrl(io, alloc, "http://[::1]:8080/", default_max_bytes, false));
    try std.testing.expectError(error.BlockedHost, fetchUrl(io, alloc, "https://metadata.google.internal/", default_max_bytes, false));
    try std.testing.expectError(error.BlockedHost, fetchUrl(io, alloc, "http://%6c%6f%63%61%6c%68%6f%73%74/", default_max_bytes, false));

    // Verify redirect target resolution blocks private hosts when allow_private is false.
    const base = try std.Uri.parse("https://example.com/start");
    var buf: [256]u8 = undefined;
    const loc = "http://169.254.169.254/latest/meta-data/";
    @memcpy(buf[0..loc.len], loc);
    var aux: []u8 = &buf;
    const resolved = try base.resolveInPlace(loc.len, &aux);
    try std.testing.expectError(error.BlockedHost, validateUri(resolved, false));
}

test "fetchUrl: local HTTP server HTML extraction, truncation, and redirects" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    const listen_addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const ServerTask = struct {
        fn run(s: *Io.net.Server, server_io: Io) void {
            // Serve 6 requests: /html, /big, /err, /redir -> /html, /badredir.
            var handled: usize = 0;
            while (handled < 6) : (handled += 1) {
                var stream = s.accept(server_io) catch return;
                defer stream.close(server_io);

                var read_buf: [2048]u8 = undefined;
                var reader = stream.reader(server_io, &read_buf);
                const req_line = reader.interface.takeDelimiter('\n') catch return orelse return;

                var write_buf: [2048]u8 = undefined;
                var writer = stream.writer(server_io, &write_buf);

                if (std.mem.indexOf(u8, req_line, "GET /html ") != null) {
                    const body = "<html><body><script>bad()</script><h1>Hi</h1><p>There &amp; all</p></body></html>";
                    writer.interface.print(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ body.len, body },
                    ) catch return;
                } else if (std.mem.indexOf(u8, req_line, "GET /big ") != null) {
                    const body = "0123456789ABCDEF";
                    writer.interface.print(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ body.len, body },
                    ) catch return;
                } else if (std.mem.indexOf(u8, req_line, "GET /err ") != null) {
                    const body = "nope";
                    writer.interface.print(
                        "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ body.len, body },
                    ) catch return;
                } else if (std.mem.indexOf(u8, req_line, "GET /redir ") != null) {
                    writer.interface.print(
                        "HTTP/1.1 302 Found\r\nLocation: /html\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        .{},
                    ) catch return;
                } else if (std.mem.indexOf(u8, req_line, "GET /badredir ") != null) {
                    writer.interface.print(
                        "HTTP/1.1 302 Found\r\nLocation: file:///etc/passwd\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        .{},
                    ) catch return;
                }
                writer.interface.flush() catch return;
            }
        }
    };

    var thread = try std.Thread.spawn(.{}, ServerTask.run, .{ &server, io });
    defer thread.join();

    // 1. HTML response stripped to text (with allow_private = true for loopback test)
    const html_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/html", .{port});
    defer alloc.free(html_url);
    const html_text = try fetchUrl(io, alloc, html_url, default_max_bytes, true);
    defer alloc.free(html_text);
    try std.testing.expectEqualStrings("Hi\nThere & all", html_text);

    // 2. Bounded body read with truncation marker
    const big_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/big", .{port});
    defer alloc.free(big_url);
    const big_text = try fetchUrl(io, alloc, big_url, 10, true);
    defer alloc.free(big_text);
    try std.testing.expectEqualStrings("0123456789\n[truncated]", big_text);

    // 3. Non-2xx status returns error.HttpStatusError
    const err_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/err", .{port});
    defer alloc.free(err_url);
    try std.testing.expectError(error.HttpStatusError, fetchUrl(io, alloc, err_url, default_max_bytes, true));

    // 4. Relative redirect followed cleanly
    const redir_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/redir", .{port});
    defer alloc.free(redir_url);
    const redir_text = try fetchUrl(io, alloc, redir_url, default_max_bytes, true);
    defer alloc.free(redir_text);
    try std.testing.expectEqualStrings("Hi\nThere & all", redir_text);

    // 5. Redirect to unsupported scheme is rejected before connecting
    const badredir_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/badredir", .{port});
    defer alloc.free(badredir_url);
    try std.testing.expectError(error.UnsupportedScheme, fetchUrl(io, alloc, badredir_url, default_max_bytes, true));
}
